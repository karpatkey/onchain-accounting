// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MerklProof} from "src/balances/AttestedBalanceAdapters/MerklProof.sol";
import {IMerklDistributor} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";

/// @notice Ownerless record of each (user, token)'s cumulative Merkl allocation and the root it was proven under. The
///         settlement read counts an entry only while that root is the Distributor's live root (spec §3.1).
/// @dev Why this shape and not the attested cache:
///      - Nothing to freeze. There is no delete and no staleness gate on writes, so no third party can remove or block
///        an entry; the read turns a stale entry into 0 instead of reverting.
///      - Nothing to fabricate. A write needs a proof against `getMerkleRoot()` at that block. During a new tree's
///        dispute window `getMerkleRoot()` returns the previous root, so unactivated trees cannot be written
///        (interface notes in `MerklRewardsAttestedBalanceAdapter.sol`; not checked against the deployed proxy).
///        Under a well-formed root one value per (user, token) verifies; a malformed tree with two leaves for one
///        pair would let a submitter pick either, which Merkl's own `claim` would also pay.
///      - No monotonicity assumed. A cumulative can legitimately fall across an activation or leave the tree
///        (revoked or clawed-back campaigns), so the latest proof under the live root wins and older entries are not
///        read (ADR 0007 rejected extrapolating cached values across rotations).
///      Trust is Merkl governance's, which can already set any leaf (ADR 0007).
contract MerklCumulativeStore {
    struct Entry {
        uint256 cumulative;
        bytes32 root;
    }

    error ZeroRoot();
    error InvalidProof();
    error CumulativeTooLarge(uint256 cumulative);

    event CumulativeProven(address indexed user, address indexed token, uint256 cumulative, bytes32 root);

    IMerklDistributor public immutable DISTRIBUTOR;

    mapping(address user => mapping(address token => Entry)) public entries;

    constructor(IMerklDistributor distributor) {
        DISTRIBUTOR = distributor;
    }

    /// @notice Records `cumulative` for (user, token) once it verifies against the live root. Callable by anyone.
    /// @dev Merkl's `Claim.amount` is a uint208, so a larger leaf could never be claimed.
    function submit(address user, address token, uint256 cumulative, bytes32[] calldata proof) external {
        if (cumulative > type(uint208).max) revert CumulativeTooLarge(cumulative);
        bytes32 root = DISTRIBUTOR.getMerkleRoot();
        if (root == bytes32(0)) revert ZeroRoot();
        if (!MerklProof.verify(MerklProof.leaf(user, token, cumulative), proof, root)) revert InvalidProof();
        entries[user][token] = Entry(cumulative, root);
        emit CumulativeProven(user, token, cumulative, root);
    }
}
