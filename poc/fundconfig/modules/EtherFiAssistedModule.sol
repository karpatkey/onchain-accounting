// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";

/// @notice The assistant's pinned eETH token (`public immutable` on `EtherFiWithdrawalQueueAssistant`).
interface IAssistantEethMin {
    function EETH() external view returns (address);
}

/// @notice The EtherFi withdrawal-request NFT, exposed by the paired assisted adapter; a Safe holding one is
///         mid-withdrawal, which is exactly what `hasHolding` must see.
interface IWithdrawRequestNftMin {
    function balanceOf(address account) external view returns (uint256);
}

interface IAdapterWithdrawNftMin {
    function WITHDRAW_REQUEST_NFT() external view returns (address);
}

/// @notice Position module for EtherFi withdrawal requests via the assistant (`EtherFiWithdrawalQueueAssistedBalanceAdapter`).
/// @dev Single instance: the assistant contract widened to bytes32. Permissions allow the assistant's two entrypoints
///      through DELEGATECALL only, because the assistant must run in the Safe's context. Valuation is a plain adapter
///      read (`getAdapterPositions`), since the assisted adapter's cache covers the whole Safe.
contract EtherFiAssistedModule is IPositionModule {
    error InvalidInstance(bytes32 instance);
    error AssistantEethUnreadable(address assistant);

    bytes32 public constant MODULE_ID = keccak256("etherfi-withdrawal-queue");

    /// @dev Native ETH pseudo-address used by the repo's NAV and adapters.
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    bytes4 private constant SEL_REQUEST_WITHDRAW = bytes4(keccak256("requestWithdraw(uint256)"));
    bytes4 private constant SEL_CLAIM_WITHDRAW = bytes4(keccak256("claimWithdraw(uint256)"));

    /// @notice `BalanceAdapterAssistant` the Safe delegatecalls into.
    address public immutable ASSISTANT;

    /// @notice Plain adapter that values this module's positions.
    address public immutable ADAPTER;

    constructor(address assistant_, address adapter_) {
        ASSISTANT = assistant_;
        ADAPTER = adapter_;
    }

    /// @inheritdoc IPositionModule
    function moduleId() external pure returns (bytes32) {
        return MODULE_ID;
    }

    /// @inheritdoc IPositionModule
    function validate(bytes32 instance) external view {
        if (instance != bytes32(uint256(uint160(ASSISTANT)))) revert InvalidInstance(instance);
    }

    /// @inheritdoc IPositionModule
    function permissions(bytes32) external view returns (PermissionLeaf[] memory leaves) {
        ConditionFlat[] memory none = new ConditionFlat[](0);
        leaves = new PermissionLeaf[](2);
        leaves[0] = PermissionLeaf({
            target: ASSISTANT, selector: SEL_REQUEST_WITHDRAW, conditions: none, options: ExecutionOptions.DelegateCall
        });
        leaves[1] = PermissionLeaf({
            target: ASSISTANT, selector: SEL_CLAIM_WITHDRAW, conditions: none, options: ExecutionOptions.DelegateCall
        });
    }

    /// @inheritdoc IPositionModule
    function accounting(bytes32) external view returns (Accounting memory) {
        return Accounting({
            adapter: ADAPTER, isMeta: false, coordinate: bytes32(0), assetFilter: address(0), legFilter: LegFilter.Both
        });
    }

    /// @inheritdoc IPositionModule
    /// @dev Strict: a Safe holding withdrawal-request NFTs is mid-exit, whatever the adapter's cache says. The
    ///      NFT read either answers or reverts — it cannot read as empty.
    function hasHolding(bytes32, address account) external view returns (bool) {
        address nft = IAdapterWithdrawNftMin(ADAPTER).WITHDRAW_REQUEST_NFT();
        return IWithdrawRequestNftMin(nft).balanceOf(account) != 0;
    }

    /// @inheritdoc IPositionModule
    /// @dev eETH is listed beside native ETH because the authorized `requestWithdraw` consumes the Safe's eETH:
    ///      without it, wallet eETH vanished from NAV the moment the position was declared. The assistant pins
    ///      the token at construction, so the module reads it there instead of carrying its own constant.
    function assets(bytes32) external view returns (address[] memory out) {
        (bool ok, bytes memory ret) = ASSISTANT.staticcall(abi.encodeWithSelector(IAssistantEethMin.EETH.selector));
        if (!ok || ret.length < 32) revert AssistantEethUnreadable(ASSISTANT);
        address eeth = abi.decode(ret, (address));
        if (eeth == address(0)) revert AssistantEethUnreadable(ASSISTANT);
        out = new address[](2);
        out[0] = NATIVE_ETH;
        out[1] = eeth;
    }

    /// @inheritdoc IPositionModule
    /// @dev The withdrawal-request NFT the paired adapter exposes.
    function receipts(bytes32) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = IAdapterWithdrawNftMin(ADAPTER).WITHDRAW_REQUEST_NFT();
    }
    function leanKind() external pure returns (uint8) {
        return 0;
    }
}
