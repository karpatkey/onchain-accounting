// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MerklProof} from "src/balances/AttestedBalanceAdapters/MerklProof.sol";
import {IMerklDistributor} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";

/// @notice Keeper-submitted unclaimed Merkl rewards per (account, token), each capped by a proof against the live root.
/// @dev Why a keeper value and not the proven leaf: a leaf is cumulative per token across every campaign paying the
///      account, and a campaign creator can reallocate unclaimed rewards after the campaign ends
///      (`DistributionCreator.reallocateCampaignRewards`). Anyone can fund a campaign paying a fund Safe, so counting the
///      leaf lets an attacker inflate NAV, redeem, then reallocate. The keeper counts only campaigns it trusts (an
///      off-chain creator allowlist); the proof bounds what it can claim, and only keepers the account itself approved
///      can write. Trust boundary: a compromised keeper can overstate up to the proven unclaimed amount.
contract MerklRewardStore {
    /// @dev Two slots. Amounts fit in uint208 because Merkl's `Claim.amount` is a uint208. The read subtracts whatever
    ///      the Distributor paid since `claimedAtSubmit` (`claimed` only grows: a claim below it underflows in
    ///      `Distributor._claim`), so it needs neither the cumulative nor the root; both are emitted.
    struct Entry {
        uint208 unclaimed;
        uint48 submittedAt;
        uint208 claimedAtSubmit;
    }

    error NotKeeper(address account, address keeper);
    error CumulativeTooLarge(uint256 cumulative);
    error ZeroRoot();
    error InvalidProof();
    error ClaimedExceedsCumulative(uint256 claimed, uint256 cumulative);
    error UnclaimedExceedsAvailable(uint256 unclaimed, uint256 available);

    event KeeperSet(address indexed account, address indexed keeper, bool allowed);
    event RewardSubmitted(
        address indexed account, address indexed token, uint256 unclaimed, uint256 cumulative, bytes32 root, uint256 submittedAt
    );

    IMerklDistributor public immutable DISTRIBUTOR;
    mapping(address account => mapping(address keeper => bool allowed)) public isKeeper;
    mapping(address account => mapping(address token => Entry)) public entries;

    constructor(IMerklDistributor distributor) {
        DISTRIBUTOR = distributor;
    }

    /// @notice Approves or revokes a keeper for `msg.sender` (the fund Safe, through a Safe transaction).
    function setKeeper(address keeper, bool allowed) external {
        isKeeper[msg.sender][keeper] = allowed;
        emit KeeperSet(msg.sender, keeper, allowed);
    }

    /// @notice Records the trusted unclaimed amount for (account, token); the latest submission replaces the previous one.
    /// @dev A zero amount needs no proof, so a token whose leaf left the tree (or never existed) stays fresh.
    function submit(address account, address token, uint256 unclaimed, uint256 cumulative, bytes32[] calldata proof)
        external
    {
        if (!isKeeper[account][msg.sender]) revert NotKeeper(account, msg.sender);
        bytes32 root;
        uint208 claimedAmount;
        if (unclaimed == 0) {
            cumulative = 0;
        } else {
            if (cumulative > type(uint208).max) revert CumulativeTooLarge(cumulative);
            root = DISTRIBUTOR.getMerkleRoot();
            if (root == bytes32(0)) revert ZeroRoot();
            if (!MerklProof.verify(MerklProof.leaf(account, token, cumulative), proof, root)) revert InvalidProof();
            (claimedAmount,,) = DISTRIBUTOR.claimed(account, token);
            if (claimedAmount > cumulative) revert ClaimedExceedsCumulative(claimedAmount, cumulative);
            uint256 available = cumulative - claimedAmount;
            if (unclaimed > available) revert UnclaimedExceedsAvailable(unclaimed, available);
        }
        // Lossless: unclaimed <= cumulative <= type(uint208).max, and timestamps fit in uint48.
        entries[account][token] = Entry(uint208(unclaimed), uint48(block.timestamp), claimedAmount);
        emit RewardSubmitted(account, token, unclaimed, cumulative, root, block.timestamp);
    }
}
