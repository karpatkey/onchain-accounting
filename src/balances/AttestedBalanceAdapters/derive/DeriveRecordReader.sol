// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";
import {DeriveRecord} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecord.sol";
import {IDeriveRecordProofs} from "src/balances/AttestedBalanceAdapters/derive/IDeriveRecordProofs.sol";

/// @title DeriveRecordReader
/// @author KPK
/// @notice External library for `DeriveCelestiaAttestedBalanceAdapter`: proves a blob's share 0 and a subaccount
///         record's shares against the Celestia commitment, joins their payloads, decodes the record and checks its
///         framing. Extracted to keep the adapter under EIP-170 (the PriceFeedLib / NAVRegistryLib pattern, ADR 0010).
/// @dev Functions are `external`, so the library is its own artifact and the adapter reaches it by DELEGATECALL; it
///      is `pure` and touches no storage. Pre-linked at a deterministic CREATE2 address (`foundry.toml` `libraries`,
///      `script/utils/LibraryPins.sol`); it must be deployed there before the adapter. The proof structs and the
///      errors it raises live in {IDeriveRecordProofs}, which the adapter inherits, so they stay in the adapter's ABI
///      and revert data. The library imports no adapter code, so editing the adapter does not move its pin.
library DeriveRecordReader {
    /// @dev Derive's Celestia namespace (share version 0); the adapter exposes it as `NAMESPACE`.
    bytes29 internal constant NAMESPACE = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdc");

    /// @dev Upper bound on the shares that hold the record itself, from the one it starts in to the one holding its
    ///      last byte; the adapter exposes it as `MAX_SHARES_PER_SUBACCOUNT`. A proof may carry one share past them,
    ///      for the next record's head when the record ends on a share boundary.
    uint256 internal constant MAX_SHARES_PER_SUBACCOUNT = 32;

    /// @dev Upper bound on the shares a framing previous record (`usePrevious`) spans, the one the record starts in
    ///      included; the adapter exposes it as `MAX_PREVIOUS_SHARES`.
    uint256 internal constant MAX_PREVIOUS_SHARES = 96;

    /// @notice Verifies the blob's first share at index 0 and returns the share count it records.
    function provenShareCount(bytes32 commitment, IDeriveRecordProofs.ShareProof memory first)
        external
        pure
        returns (uint256 numShares)
    {
        if (first.index != 0) revert CelestiaShareProof.NotFirstShare();
        numShares = CelestiaShareProof.numSharesOf(first.share);
        bytes32 root =
            CelestiaShareProof.commitmentOf(first.share, NAMESPACE, 0, numShares, first.nmtSiblings, first.rfcSiblings);
        if (root != commitment) revert IDeriveRecordProofs.InvalidShareProof();
    }

    /// @notice Verifies `p`'s shares against `commitment` at their blob indices, joins their payloads, decodes the
    ///         record and checks its framing.
    /// @return rec   The decoded record.
    /// @return start The record's first byte, in blob data offsets (share headers stripped).
    /// @return end   One past the record's last byte, in blob data offsets.
    function readRecord(bytes32 commitment, uint256 numShares, IDeriveRecordProofs.SubaccountProof memory p)
        external
        pure
        returns (DeriveRecord.Record memory rec, uint256 start, uint256 end)
    {
        uint256 k = p.shares.length;
        if (k == 0) revert IDeriveRecordProofs.NoShares(p.subaccountId);
        // Shares before the one the record starts in hold only the previous record, when that record starts in the
        // proof's first share; they count against MAX_PREVIOUS_SHARES, the record's own against
        // MAX_SHARES_PER_SUBACCOUNT, and one share past the record may carry the next record's head. Payload sizes
        // follow from the indices (only blob share 0 has the longer header), so this runs before any share is verified.
        // Payload bytes in the proof's first share, and in every share after it:
        uint256 first = p.shares[0].index == 0 ? CelestiaShareProof.FIRST_DATA : CelestiaShareProof.CONT_DATA;
        uint256 cont = CelestiaShareProof.CONT_DATA;
        uint256 before; // shares wholly before the one the record starts in
        if (p.usePrevious) {
            if (p.prevOffset >= first) revert IDeriveRecordProofs.BadBoundary(p.subaccountId);
            if (p.recordOffset >= first) before = 1 + (p.recordOffset - first) / cont;
            // The previous record's last byte is at `recordOffset - 1`; it spans the shares up to that byte's.
            uint256 last = p.recordOffset <= first ? 0 : 1 + (p.recordOffset - 1 - first) / cont;
            if (last >= MAX_PREVIOUS_SHARES) {
                revert IDeriveRecordProofs.PreviousRecordTooLarge(p.subaccountId, last + 1);
            }
        }
        // A record starting past the given shares (before >= k) is refused by the decode (Truncated). The record's
        // own span is checked after the decode, which fixes its end.
        if (k > before + MAX_SHARES_PER_SUBACCOUNT + 1) revert IDeriveRecordProofs.TooManyShares(p.subaccountId, k);

        bytes memory data = new bytes(k * CelestiaShareProof.CONT_DATA);
        uint256 len;
        for (uint256 j; j < k; ++j) {
            IDeriveRecordProofs.ShareProof memory s = p.shares[j];
            // The index is bound by the proof below (the tree shape comes from the proven share count), so
            // consecutive indices mean the joined payload is the blob's bytes in order.
            if (s.index != p.shares[0].index + j) revert IDeriveRecordProofs.SharesNotContiguous(p.subaccountId);
            bytes32 root =
                CelestiaShareProof.commitmentOf(s.share, NAMESPACE, s.index, numShares, s.nmtSiblings, s.rfcSiblings);
            if (root != commitment) revert IDeriveRecordProofs.InvalidShareProof();
            // Share 0 carries the blob's length after the info byte; the others only the info byte.
            uint256 size = s.index == 0 ? CelestiaShareProof.FIRST_DATA : CelestiaShareProof.CONT_DATA;
            uint256 header = CelestiaShareProof.SHARE_SIZE - size; // share length checked = 512 by commitmentOf
            bytes memory share = s.share;
            assembly ("memory-safe") {
                mcopy(add(add(data, 32), len), add(add(share, 32), header), size)
            }
            len += size;
        }
        assembly ("memory-safe") {
            mstore(data, len)
        }

        rec = DeriveRecord.decode(data, p.recordOffset);
        if (rec.subaccountId != p.subaccountId) {
            revert IDeriveRecordProofs.WrongSubaccount(p.subaccountId, rec.subaccountId);
        }
        // Index, within the proof, of the share holding the record's last byte (a record is not empty: `rec.end >= 1`).
        uint256 ownLast = rec.end - 1 < first ? 0 : 1 + (rec.end - 1 - first) / cont;
        if (ownLast >= before + MAX_SHARES_PER_SUBACCOUNT) {
            revert IDeriveRecordProofs.TooManyShares(p.subaccountId, ownLast + 1 - before);
        }
        if (k > ownLast + 2) revert IDeriveRecordProofs.TooManyShares(p.subaccountId, k);
        if (p.usePrevious) {
            // Only the previous record's id and end are needed, so it is walked, not decoded: it may be anyone's and
            // span up to MAX_PREVIOUS_SHARES shares.
            (uint256 prevId, uint256 prevEnd) = DeriveRecord.skip(data, p.prevOffset);
            if (prevEnd != p.recordOffset || prevId >= p.subaccountId) {
                revert IDeriveRecordProofs.BadBoundary(p.subaccountId);
            }
        } else if (!DeriveRecord.isHeadAfter(data, rec.end, p.subaccountId)) {
            revert IDeriveRecordProofs.BadBoundary(p.subaccountId);
        }
        uint256 base = CelestiaShareProof.dataOffsetOf(p.shares[0].index);
        (start, end) = (base + p.recordOffset, base + rec.end);
    }
}
