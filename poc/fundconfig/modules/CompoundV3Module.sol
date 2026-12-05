// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions, ParameterType} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {Cond} from "poc/fundconfig/PermissionMerge.sol";

interface ICompoundComet {
    function baseToken() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
    function borrowBalanceOf(address account) external view returns (uint256);
}

interface ICompoundNav {
    function getMetaInstances(address adapter) external view returns (bytes32[] memory);
}

interface IRolesAvatarCompound {
    function avatar() external view returns (address);
}

/// @notice Compound III position whose instance is its registered Comet market.
contract CompoundV3Module is IPositionModule {
    error InvalidComet(bytes32 instance);
    error NonSupplyPosition(address account);

    bytes4 private constant SEL_APPROVE = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant SEL_SUPPLY = bytes4(keccak256("supply(address,uint256)"));
    bytes4 private constant SEL_WITHDRAW = bytes4(keccak256("withdraw(address,uint256)"));
    /// @dev Roles v2 `Operator.Custom` (CoreTypes.sol, index 22); not exported by vendor/RolesV2.sol.
    uint8 private constant OP_CUSTOM = 22;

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
        address comet = _comet(instance);
        bytes32[] memory instances = ICompoundNav(NAV).getMetaInstances(ADAPTER);
        bool registered;
        for (uint256 i; i < instances.length; ++i) {
            if (instances[i] == instance) {
                registered = true;
                break;
            }
        }
        if (!registered) revert InvalidComet(instance);
        try ICompoundComet(comet).baseToken() returns (address token) {
            if (token == address(0)) revert InvalidComet(instance);
        } catch { revert InvalidComet(instance); }
    }

    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory leaves) {
        address comet = _comet(instance);
        address base = ICompoundComet(comet).baseToken();
        leaves = new PermissionLeaf[](3);
        leaves[0] = PermissionLeaf(base, SEL_APPROVE, Cond.t2(Cond.equalTo(comet), Cond.pass()), ExecutionOptions.None);
        leaves[1] = PermissionLeaf(comet, SEL_SUPPLY, Cond.t2(Cond.equalTo(base), Cond.pass()), ExecutionOptions.None);
        // Comet's withdraw(asset, amount) pays msg.sender (the Safe). Beyond the supplied base it opens a borrow
        // against any collateral, which an outsider can gift; `check` caps `amount` to the live supplied balance.
        ConditionFlat[] memory withdrawArgs = Cond.t2(Cond.equalTo(base), Cond.pass());
        withdrawArgs[2] = ConditionFlat(0, ParameterType.Static, OP_CUSTOM, abi.encodePacked(address(this), bytes12(uint96(uint160(comet)))));
        leaves[2] = PermissionLeaf(comet, SEL_WITHDRAW, withdrawArgs, ExecutionOptions.None);
    }

    /// @notice Roles `Custom` condition on `withdraw`'s amount, in the 7-argument form the deployed Roles mastercopy
    ///         calls (as in `UniswapV3LpModule.check`). Passes iff the call targets the bound Comet and the amount is
    ///         `type(uint256).max` (Comet withdraws the whole balance) or at most the avatar's supplied base, so the
    ///         fund's withdraw can never open a base borrow.
    function check(address to, uint256, bytes calldata data, uint8, uint256 location, uint256 size, bytes12 extra)
        external
        view
        returns (bool, bytes32)
    {
        if (size != 32 || bytes12(uint96(uint160(to))) != extra) return (false, bytes32(0));
        uint256 amount = abi.decode(data[location:location + 32], (uint256));
        if (amount == type(uint256).max) return (true, bytes32(0));
        return (amount <= ICompoundComet(to).balanceOf(IRolesAvatarCompound(msg.sender).avatar()), bytes32(0));
    }

    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting(
            ADAPTER, true, instance, ICompoundComet(_comet(instance)).baseToken(), LegFilter.Both
        );
    }

    /// @dev Collateral is ignored here and in `leanAmount`: the leaves only admit supplying the base token, so any
    ///      collateral on the Safe's account was credited by a third party (`supplyTo`). Counting it as a holding or
    ///      reverting on it would let anyone block removal or the settlement read for 1 wei; leaving it out can only
    ///      understate NAV. A base borrow cannot be created for the Safe by an outsider, so it still counts.
    function hasHolding(bytes32 instance, address account) external view returns (bool) {
        ICompoundComet comet = ICompoundComet(_comet(instance));
        return comet.balanceOf(account) != 0 || comet.borrowBalanceOf(account) != 0;
    }

    function leanAmount(bytes32 instance, address account) external view returns (uint256) {
        ICompoundComet comet = ICompoundComet(_comet(instance));
        if (comet.borrowBalanceOf(account) != 0) revert NonSupplyPosition(account);
        return comet.balanceOf(account);
    }

    function assets(bytes32 instance) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = ICompoundComet(_comet(instance)).baseToken();
    }

    function receipts(bytes32 instance) external pure returns (address[] memory out) {
        _comet(instance);
        out = new address[](1);
        out[0] = address(uint160(uint256(instance)));
    }

    function leanKind() external pure returns (uint8) { return 7; }

    /// @notice Exposure identity shared by every version of this module (instance = Comet market).
    function canonicalNamespace() external pure returns (bytes32) {
        return keccak256("compound-v3-supply");
    }

    function _comet(bytes32 instance) internal pure returns (address comet) {
        if (uint256(instance) >> 160 != 0 || uint160(uint256(instance)) == 0) revert InvalidComet(instance);
        comet = address(uint160(uint256(instance)));
    }
}
