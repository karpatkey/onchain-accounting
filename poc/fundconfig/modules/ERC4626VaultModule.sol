// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";

interface IERC4626Position {
    function asset() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
}

interface INavMetaInstances {
    function getMetaInstances(address adapter) external view returns (bytes32[] memory);
}

/// @notice ERC-4626 shares valued in their underlying, limited to instances NAV already configures for the adapter.
contract ERC4626VaultModule is IPositionModule {
    error InvalidVault(bytes32 instance);

    bytes32 public immutable MODULE_ID;
    address public immutable ADAPTER;
    address public immutable NAV;

    constructor(bytes32 moduleId_, address adapter_, address nav_) {
        MODULE_ID = moduleId_;
        ADAPTER = adapter_;
        NAV = nav_;
    }

    function moduleId() external view returns (bytes32) { return MODULE_ID; }

    function validate(bytes32 instance) external view {
        address vault = _vault(instance);
        bytes32[] memory instances = INavMetaInstances(NAV).getMetaInstances(ADAPTER);
        bool configured;
        for (uint256 i; i < instances.length; ++i) {
            if (instances[i] == instance) {
                configured = true;
                break;
            }
        }
        if (!configured) revert InvalidVault(instance);
        if (IERC4626Position(vault).asset() == address(0)) revert InvalidVault(instance);
    }

    function permissions(bytes32) external pure returns (PermissionLeaf[] memory leaves) {
        leaves = new PermissionLeaf[](0);
    }

    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting(ADAPTER, true, instance, address(0), LegFilter.CreditOnly);
    }

    function hasHolding(bytes32 instance, address account) external view returns (bool) {
        return IERC4626Position(_vault(instance)).balanceOf(account) != 0;
    }

    function assets(bytes32 instance) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = IERC4626Position(_vault(instance)).asset();
    }

    function receipts(bytes32 instance) external pure returns (address[] memory out) {
        out = new address[](1);
        out[0] = _vault(instance);
    }

    function leanKind() external pure returns (uint8) { return 3; }

    /// @notice Same namespace as `MorphoVaultModule`: the exposure is the vault share, whichever module reads it.
    function canonicalNamespace() external pure returns (bytes32) {
        return keccak256("erc4626-vault-shares");
    }

    function _vault(bytes32 instance) internal pure returns (address vault) {
        if (uint256(instance) >> 160 != 0 || uint160(uint256(instance)) == 0) revert InvalidVault(instance);
        vault = address(uint160(uint256(instance)));
    }
}
