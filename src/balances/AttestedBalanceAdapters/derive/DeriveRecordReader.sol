// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";
import {DeriveRecord} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecord.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter as Adapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";

/// @title DeriveRecordReader
/// @author KPK
/// @notice External library for `DeriveCelestiaAttestedBalanceAdapter`: proves a blob's share 0 and a subaccount
///         record's shares against the Celestia commitment, joins their payloads, decodes the record and checks its
///         framing. Extracted to keep the adapter under EIP-170 (the PriceFeedLib / NAVRegistryLib pattern, ADR 0010).
/// @dev Functions are `external`, so the library is its own artifact and the adapter reaches it by DELEGATECALL; it
///      is `pure` and touches no storage. Pre-linked at a deterministic CREATE2 address (`foundry.toml` `libraries`,
///      `script/utils/LibraryPins.sol`); it must be deployed there before the adapter. The structs, constants and
///      errors stay the adapter's, so its ABI and revert data are unchanged.
library DeriveRecordReader {
    /// @dev Derive's Celestia namespace (share version 0); the adapter exposes it as `NAMESPACE`.
    bytes29 internal constant NAMESPACE = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdc");

    /// @dev Upper bound on the shares that hold the record itself, from the one it starts in; the adapter exposes it
    ///      as `MAX_SHARES_PER_SUBACCOUNT`.
    uint256 internal constant MAX_SHARES_PER_SUBACCOUNT = 32;

    /// @dev Upper bound on the shares a framing previous record (`usePrevious`) spans, the one the record starts in
    ///      included; the adapter exposes it as `MAX_PREVIOUS_SHARES`.
    uint256 internal constant MAX_PREVIOUS_SHARES = 96;

    /// @dev Share header: namespace (29) + info byte (1), plus the sequence length (4) on a blob's first share.
    uint256 private constant _FIRST_HEADER = 34;
    uint256 private constant _CONT_HEADER = 30;

    /// @notice Verifies the blob's first share at index 0 and returns the share count it records.
    function provenShareCount(bytes32 epoch, Adapter.ShareProof memory first)
        external
        pure
        returns (uint256 numShares)
    {
        if (first.index != 0) revert CelestiaShareProof.NotFirstShare();
        numShares = CelestiaShareProof.numSharesOf(first.share);
        bytes32 root =
            CelestiaShareProof.commitmentOf(first.share, NAMESPACE, 0, numShares, first.nmtSiblings, first.rfcSiblings);
        if (root != epoch) revert Adapter.InvalidShareProof();
    }

    /// @notice Verifies `p`'s shares against `epoch` at their blob indices, joins their payloads, decodes the record
    ///         and checks its framing.
    function readRecord(bytes32 epoch, uint256 numShares, Adapter.SubaccountProof memory p)
        external
        pure
        returns (DeriveRecord.Record memory rec)
    {
        uint256 k = p.shares.length;
        if (k == 0) revert Adapter.TooManyShares(p.subaccountId, 0);
        // Shares before the one the record starts in hold only the previous record, when that record starts in the
        // proof's first share; they count against MAX_PREVIOUS_SHARES, the rest against MAX_SHARES_PER_SUBACCOUNT.
        // Payload sizes follow from the indices (only blob share 0 has the longer header), so this runs before any
        // share is verified.
        uint256 before; // shares wholly before the one the record starts in
        if (p.usePrevious) {
            uint256 head = CelestiaShareProof.SHARE_SIZE - (p.shares[0].index == 0 ? _FIRST_HEADER : _CONT_HEADER);
            uint256 cont = CelestiaShareProof.SHARE_SIZE - _CONT_HEADER;
            if (p.prevOffset >= head) revert Adapter.BadBoundary(p.subaccountId);
            if (p.recordOffset >= head) before = 1 + (p.recordOffset - head) / cont;
            // The previous record's last byte is at `recordOffset - 1`; it spans the shares up to that byte's.
            uint256 last = p.recordOffset <= head ? 0 : 1 + (p.recordOffset - 1 - head) / cont;
            if (last >= MAX_PREVIOUS_SHARES) revert Adapter.TooManyShares(p.subaccountId, k);
        }
        // A record starting past the given shares (before >= k) is refused by the decode (Truncated).
        if (k > before + MAX_SHARES_PER_SUBACCOUNT) revert Adapter.TooManyShares(p.subaccountId, k);

        bytes memory data = new bytes(k * (CelestiaShareProof.SHARE_SIZE - _CONT_HEADER));
        uint256 len;
        for (uint256 j; j < k; ++j) {
            Adapter.ShareProof memory s = p.shares[j];
            // The index is bound by the proof below (the tree shape comes from the proven share count), so
            // consecutive indices mean the joined payload is the blob's bytes in order.
            if (s.index != p.shares[0].index + j) revert Adapter.SharesNotContiguous(p.subaccountId);
            bytes32 root =
                CelestiaShareProof.commitmentOf(s.share, NAMESPACE, s.index, numShares, s.nmtSiblings, s.rfcSiblings);
            if (root != epoch) revert Adapter.InvalidShareProof();
            // Share 0 carries the blob's length after the info byte; the others only the info byte.
            uint256 header = s.index == 0 ? _FIRST_HEADER : _CONT_HEADER;
            uint256 size = CelestiaShareProof.SHARE_SIZE - header; // share length checked = 512 by commitmentOf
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
        if (rec.subaccountId != p.subaccountId) revert Adapter.WrongSubaccount(p.subaccountId, rec.subaccountId);
        if (p.usePrevious) {
            DeriveRecord.Record memory prev = DeriveRecord.decode(data, p.prevOffset);
            if (prev.end != p.recordOffset || prev.subaccountId >= p.subaccountId) {
                revert Adapter.BadBoundary(p.subaccountId);
            }
        } else if (!DeriveRecord.isHeadAfter(data, rec.end, p.subaccountId)) {
            revert Adapter.BadBoundary(p.subaccountId);
        }
    }
}
