// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";

interface IWalletToken {
    function balanceOf(address account) external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// @notice Declares a Safe-held ERC-20 or native ETH for wallet valuation without protocol-position accounting.
contract WalletTokenModule is IPositionModule {
    error InvalidToken(bytes32 instance);
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;


    bytes32 public immutable MODULE_ID;

    constructor(bytes32 moduleId_) {
        MODULE_ID = moduleId_;
    }
    function moduleId() external view returns (bytes32) { return MODULE_ID; }

    function validate(bytes32 instance) external view {
        address token = _token(instance);
        if (token == NATIVE_ETH) return;
        try IWalletToken(token).decimals() returns (uint8) {} catch { revert InvalidToken(instance); }
    }

    function permissions(bytes32) external pure returns (PermissionLeaf[] memory leaves) {
        leaves = new PermissionLeaf[](0);
    }

    function accounting(bytes32) external pure returns (Accounting memory) {
        return Accounting(address(0), false, bytes32(0), address(0), LegFilter.WalletOnly);
    }

    function hasHolding(bytes32, address) external pure returns (bool) { return false; }

    function assets(bytes32 instance) external pure returns (address[] memory out) {
        out = new address[](1);
        out[0] = _token(instance);
    }

    function receipts(bytes32 instance) external pure returns (address[] memory out) {
        _token(instance);
        out = new address[](0);
    }

    function leanKind() external pure returns (uint8) { return 5; }

    /// @notice Exposure identity shared by every version of this module (instance = token).
    function canonicalNamespace() external pure returns (bytes32) {
        return keccak256("wallet-token");
    }

    function _token(bytes32 instance) internal pure returns (address token) {
        if (uint256(instance) >> 160 != 0) revert InvalidToken(instance);
        token = address(uint160(uint256(instance)));
        if (token == address(0)) revert InvalidToken(instance);
    }
}
