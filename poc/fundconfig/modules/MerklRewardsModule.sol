// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IModuleLeanRead, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {Cond} from "poc/fundconfig/PermissionMerge.sol";
import {MerklRewardStore} from "poc/fundconfig/MerklRewardStore.sol";
import {IMerklDistributor} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";

interface IMerklClaim {
    function claim(address[] calldata users, address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata proofs)
        external;
}

/// @notice One declared Merkl reward token. Settlement NAV counts the claimed balance (FundConfig's wallet pass) plus
///         the keeper-submitted unclaimed amount in {MerklRewardStore}, bounded by the live `claimed` (lean kind 7).
/// @dev A fund picks its maximum submission age by choosing a module deployment; the canonical namespace ignores
///      `MAX_AGE`, so two age variants of one token collide as duplicates instead of counting twice.
contract MerklRewardsModule is IPositionModule, IModuleLeanRead {
    error InvalidRewardAsset(address asset);
    error InvalidMaxAge(uint256 maxAge);
    error MerklRewardStale(address token, uint256 submittedAt);

    bytes32 public immutable MODULE_ID;
    address public immutable ADAPTER;
    MerklRewardStore public immutable STORE;
    IMerklDistributor public immutable DISTRIBUTOR;
    uint256 public immutable MAX_AGE;

    uint256 internal constant DISTRIBUTOR_CALL_GAS = 50_000;

    constructor(bytes32 moduleId_, address adapter_, MerklRewardStore store_, uint256 maxAge_) {
        if (maxAge_ == 0 || maxAge_ > 7 days) revert InvalidMaxAge(maxAge_);
        MODULE_ID = moduleId_;
        ADAPTER = adapter_;
        STORE = store_;
        DISTRIBUTOR = store_.DISTRIBUTOR();
        MAX_AGE = maxAge_;
    }

    function moduleId() external view returns (bytes32) { return MODULE_ID; }

    function validate(bytes32 instance) external pure { _asset(instance); }

    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory leaves) {
        address token = _asset(instance);
        leaves = new PermissionLeaf[](1);
        leaves[0] = PermissionLeaf(
            address(DISTRIBUTOR), IMerklClaim.claim.selector,
            Cond.claimEveryUserAndToken(Cond.equalToAvatar(), Cond.equalTo(token)), ExecutionOptions.None
        );
    }

    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting(ADAPTER, false, bytes32(0), _asset(instance), LegFilter.Both);
    }

    function hasHolding(bytes32, address) external pure returns (bool) { return false; }

    /// @notice Unclaimed rewards counted in settlement: the submitted amount minus everything the Distributor paid the
    ///         account since the submission. Reverts when no submission exists or the latest is older than `MAX_AGE`.
    /// @dev Reverting, not reading 0: a missing value prices shares below NAV, and a stale one can also overstate after
    ///      a reallocation lowered the cumulative. The keeper can always refresh; a zero amount needs no proof.
    ///      Subtracting payouts, not capping by the stored cumulative: when a later root lowers the leaf (a campaign the
    ///      keeper excluded was reallocated) a claim pays less than the old cumulative, and a cumulative cap would keep
    ///      counting tokens already in the wallet pass. A failed or malformed Distributor read counts 0, which can only
    ///      understate.
    function leanAmount(bytes32 instance, address account) external view returns (uint256) {
        address token = _asset(instance);
        (uint208 unclaimed, uint48 submittedAt, uint208 claimedAtSubmit) = STORE.entries(account, token);
        if (submittedAt == 0 || block.timestamp - submittedAt > MAX_AGE) {
            revert MerklRewardStale(token, submittedAt);
        }
        if (unclaimed == 0) return 0;
        (bool ok, uint256 claimedAmount, uint256 claimedAt) =
            _distributorRead(abi.encodeCall(IMerklDistributor.claimed, (account, token)), 96);
        if (!ok || claimedAt > block.timestamp || claimedAmount < claimedAtSubmit) return 0;
        uint256 paid = claimedAmount - claimedAtSubmit;
        return paid >= unclaimed ? 0 : unclaimed - paid;
    }

    function _distributorRead(bytes memory data, uint256 minReturn)
        internal view returns (bool ok, uint256 word0, uint256 word1)
    {
        address target = address(DISTRIBUTOR);
        assembly ("memory-safe") {
            ok := staticcall(DISTRIBUTOR_CALL_GAS, target, add(data, 0x20), mload(data), 0x00, 0x40)
            if lt(returndatasize(), minReturn) { ok := 0 }
            word0 := mload(0x00)
            word1 := mload(0x20)
        }
    }

    function assets(bytes32 instance) external pure returns (address[] memory out) {
        out = new address[](1);
        out[0] = _asset(instance);
    }

    function receipts(bytes32 instance) external pure returns (address[] memory out) {
        _asset(instance);
        out = new address[](0);
    }

    function leanKind() external pure returns (uint8) { return 7; }

    function canonicalNamespace() external view returns (bytes32) {
        return keccak256(abi.encode("merkl-reward", address(DISTRIBUTOR)));
    }

    function _asset(bytes32 instance) internal pure returns (address asset) {
        if (uint256(instance) >> 160 != 0 || uint160(uint256(instance)) == 0) revert InvalidRewardAsset(address(0));
        asset = address(uint160(uint256(instance)));
    }
}
