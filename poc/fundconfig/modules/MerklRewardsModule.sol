// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";
import {Cond} from "poc/fundconfig/PermissionMerge.sol";

interface IMerklClaim {
    function claim(address[] calldata users, address[] calldata tokens, uint256[] calldata amounts, bytes32[][] calldata proofs)
        external;
}

/// @notice One declared Merkl reward token. Only tokens already claimed into the Safe count in settlement NAV.
/// @dev Unclaimed rewards are excluded because campaign creators can reallocate them after a campaign ends; the
///      resulting claimed tokens are irrevocable. Reporting NAV (`fundNav`) still uses the attested adapter.
contract MerklRewardsModule is IPositionModule {
    error InvalidRewardAsset(address asset);

    bytes32 public immutable MODULE_ID;
    address public immutable ADAPTER;
    address public immutable DISTRIBUTOR;

    constructor(bytes32 moduleId_, address adapter_, address distributor_) {
        MODULE_ID = moduleId_;
        ADAPTER = adapter_;
        DISTRIBUTOR = distributor_;
    }

    function moduleId() external view returns (bytes32) { return MODULE_ID; }

    function validate(bytes32 instance) external pure {
        _asset(instance);
    }

    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory leaves) {
        address token = _asset(instance);
        leaves = new PermissionLeaf[](1);
        leaves[0] = PermissionLeaf(
            DISTRIBUTOR,
            IMerklClaim.claim.selector,
            Cond.claimEveryUserAndToken(Cond.equalToAvatar(), Cond.equalTo(token)),
            ExecutionOptions.None
        );
    }

    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting(ADAPTER, false, bytes32(0), _asset(instance), LegFilter.Both);
    }

    /// @dev A campaign can be created for the Safe by anyone, so unclaimed rewards must not pin this declaration.
    ///      Claimed balances remain protected by FundConfig's wallet-coverage removal check.
    function hasHolding(bytes32, address) external pure returns (bool) { return false; }

    function assets(bytes32 instance) external pure returns (address[] memory out) {
        out = new address[](1);
        out[0] = _asset(instance);
    }

    function receipts(bytes32 instance) external pure returns (address[] memory out) {
        _asset(instance);
        out = new address[](0);
    }

    function leanKind() external pure returns (uint8) { return 5; }

    function canonicalNamespace() external view returns (bytes32) {
        return keccak256(abi.encode("merkl-reward", DISTRIBUTOR));
    }

    function _asset(bytes32 instance) internal pure returns (address asset) {
        if (uint256(instance) >> 160 != 0 || uint160(uint256(instance)) == 0) revert InvalidRewardAsset(address(0));
        asset = address(uint160(uint256(instance)));
    }
}
