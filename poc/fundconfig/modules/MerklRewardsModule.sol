// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Accounting, IModuleLeanRead, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {MerklCumulativeStore} from "poc/fundconfig/MerklCumulativeStore.sol";
import {IMerklDistributor} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";

/// @notice One declared Merkl reward token. The settlement read counts the token's Safe balance (claimed rewards, in
///         FundConfig's wallet pass) plus unclaimed rewards: the cumulative proven in {MerklCumulativeStore} minus the
///         Distributor's `claimed`, counted only while the root it was proven under is the live root (lean kind 7,
///         spec §3.1).
/// @dev Never overstates against the live root and never reverts on a Distributor read. A cumulative can fall across a
///      root activation (the proof-submitter guide treats such a decrease as legitimate) and a leaf can drop out of the
///      tree, which cannot be written to the store at all, so an entry proven under an earlier root reads 0 until
///      someone submits under the live one. Reporting NAV (`fundNav`) still values unclaimed rewards through the
///      attested adapter named in `accounting`.
contract MerklRewardsModule is IPositionModule, IModuleLeanRead {
    error InvalidRewardAsset(address asset);

    bytes32 public immutable MODULE_ID;
    address public immutable ADAPTER;
    MerklCumulativeStore public immutable STORE;
    IMerklDistributor public immutable DISTRIBUTOR;

    /// @dev Gas for each Distributor read; an honest proxied read uses a few cold slots. An upgraded implementation
    ///      that burns gas or returns a large blob costs the settlement read at most this much per call.
    uint256 internal constant DISTRIBUTOR_CALL_GAS = 50_000;

    constructor(bytes32 moduleId_, address adapter_, MerklCumulativeStore store_) {
        MODULE_ID = moduleId_;
        ADAPTER = adapter_;
        STORE = store_;
        DISTRIBUTOR = store_.DISTRIBUTOR();
    }

    function moduleId() external view returns (bytes32) { return MODULE_ID; }

    function validate(bytes32 instance) external pure {
        _asset(instance);
    }

    function permissions(bytes32) external pure returns (PermissionLeaf[] memory leaves) {
        leaves = new PermissionLeaf[](0);
    }

    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting(ADAPTER, false, bytes32(0), _asset(instance), LegFilter.Both);
    }

    /// @dev Never blocks removal: anyone can create a Merkl campaign paying the Safe, so a holding check here would let
    ///      an outsider pin the declaration. The claimed balance in the Safe stays protected by FundConfig's
    ///      wallet-coverage check.
    function hasHolding(bytes32, address) external pure returns (bool) { return false; }

    /// @notice Unclaimed rewards: stored cumulative minus the Distributor's cumulative claimed, floored at 0, or 0 when
    ///         the entry was proven under a root that is no longer live.
    /// @dev Reads 0 when a Distributor call fails, runs out of its gas, or returns less than the deployed layout.
    ///      Reading `claimed` as 0 instead would value every reward ever claimed a second time. The timestamp check
    ///      rejects a reordered `Claim` struct only when the word decoded as the timestamp exceeds `block.timestamp`
    ///      (`MerklRewardsAttestedBalanceAdapter._liveValue` notes); a reorder with a smaller claimed amount decodes.
    function leanAmount(bytes32 instance, address account) external view returns (uint256) {
        address token = _asset(instance);
        (uint256 cumulative, bytes32 provenRoot) = STORE.entries(account, token);
        if (cumulative == 0) return 0;
        (bool ok, uint256 liveRoot,) = _distributorRead(abi.encodeCall(IMerklDistributor.getMerkleRoot, ()), 32);
        if (!ok || bytes32(liveRoot) != provenRoot) return 0;
        (bool claimedOk, uint256 claimedAmount, uint256 claimedAt) =
            _distributorRead(abi.encodeCall(IMerklDistributor.claimed, (account, token)), 96);
        if (!claimedOk || claimedAt > block.timestamp) return 0;
        return cumulative > claimedAmount ? cumulative - claimedAmount : 0;
    }

    /// @dev Gas-capped staticcall copying at most two return words into scratch space, so neither gas burnt nor
    ///      returndata size in the callee can exhaust the caller.
    function _distributorRead(bytes memory data, uint256 minReturn)
        internal
        view
        returns (bool ok, uint256 word0, uint256 word1)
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

    /// @notice Exposure identity: one Distributor's rewards. Shared by every module version and store over it, so a
    ///         store can be replaced through FundConfig `replacePosition`.
    function canonicalNamespace() external view returns (bytes32) {
        return keccak256(abi.encode("merkl-reward", address(DISTRIBUTOR)));
    }

    function _asset(bytes32 instance) internal pure returns (address asset) {
        if (uint256(instance) >> 160 != 0 || uint160(uint256(instance)) == 0) revert InvalidRewardAsset(address(0));
        asset = address(uint160(uint256(instance)));
    }
}
