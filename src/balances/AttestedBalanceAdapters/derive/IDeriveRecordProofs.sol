// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

/// @title IDeriveRecordProofs
/// @author KPK
/// @notice The proof types `DeriveRecordReader` reads and the errors it raises. `DeriveCelestiaAttestedBalanceAdapter`
///         inherits them, so they are part of its ABI.
interface IDeriveRecordProofs {
    /// @notice One 512-byte share and its path to the blob commitment. The share's place in the tree (subtree,
    ///         position, depth) is derived from `index` and the proven share count, never supplied.
    struct ShareProof {
        uint256 index; // the share's index in the blob
        bytes share;
        bytes[] nmtSiblings;
        bytes32[] rfcSiblings;
    }

    /// @notice The consecutive shares that hold one subaccount record, plus where the record starts in their payload.
    /// @param recordOffset Offset of the record in the concatenated share payloads (share headers stripped).
    /// @param usePrevious  Frame the record by the previous record ending at `recordOffset` (walked from `prevOffset`
    ///                     for its id and end, not decoded) instead of by the next record's head. Needed when the
    ///                     record is the last in its section.
    struct SubaccountProof {
        uint256 subaccountId;
        uint256 recordOffset;
        bool usePrevious;
        uint256 prevOffset;
        ShareProof[] shares;
    }

    /// @notice A share does not hash to the live commitment: a forged or altered share, a wrong path, or a proof
    ///         built against an older batch.
    error InvalidShareProof();
    /// @notice A subaccount proof carries no shares.
    error NoShares(uint256 subaccountId);
    error BadBoundary(uint256 subaccountId);
    /// @notice The framing previous record spans more than `MAX_PREVIOUS_SHARES` shares.
    error PreviousRecordTooLarge(uint256 subaccountId, uint256 shares);
    error TooManyShares(uint256 subaccountId, uint256 count);
    error SharesNotContiguous(uint256 subaccountId);
    error WrongSubaccount(uint256 expected, uint256 found);
}
