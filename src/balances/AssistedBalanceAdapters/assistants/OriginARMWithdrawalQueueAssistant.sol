// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {BalanceAdapterAssistant} from "src/balances/AssistedBalanceAdapters/assistants/BalanceAdapterAssistant.sol";

/// @title OriginARMWithdrawalQueueAssistant
/// @author KPK
/// @notice Delegatecall-only logic the owning Safe runs to request and claim Origin ARM redeems while keeping the
///         {OriginARMWithdrawalQueueAssistedBalanceAdapter} id cache current onchain, atomically. Both entrypoints are
///         DELEGATECALLed by the Safe, so `address(this)` is the Safe: the ARM records `withdrawer = Safe` and the
///         adapter's owner path (`msg.sender`-keyed) records against that same Safe. No roles, no custody.
/// @dev The ARM is read from the adapter at construction, so the two cannot disagree. `claimRedeem` claims FIRST
///      (marks the request claimed, pays the Safe), then removes: the adapter only lets a claimed request go.
///      See [ADR 0018](../../../../docs/decisions/0018-assistant-fed-assisted-balance-adapters.md).
contract OriginARMWithdrawalQueueAssistant is BalanceAdapterAssistant {
    /// @notice The Origin ARM, taken from the adapter.
    address public immutable ARM;

    /// @param adapter_ The {OriginARMWithdrawalQueueAssistedBalanceAdapter}. Must be a contract.
    constructor(address adapter_) BalanceAdapterAssistant(adapter_) {
        ARM = IOriginARMWithdrawalQueueAssistedBalanceAdapter(adapter_).ARM();
    }

    /// @notice Request a redeem of `shares` ARM shares and track the request for the Safe. Must be DELEGATECALLed.
    function requestRedeem(uint256 shares) external onlyDelegateCall returns (uint256 requestId, uint256 assets) {
        (requestId, assets) = IOriginARMRedeem(ARM).requestRedeem(shares);
        IOriginARMWithdrawalQueueAssistedBalanceAdapter(ADAPTER).submit(requestId);
    }

    /// @notice Claim request `requestId` and stop tracking it. Must be DELEGATECALLed by the withdrawer Safe.
    function claimRedeem(uint256 requestId) external onlyDelegateCall returns (uint256 assets) {
        assets = IOriginARMRedeem(ARM).claimRedeem(requestId);
        // Best-effort untrack, never blocks the claim: an untracked id reverts with a cache-state error, swallowed here.
        try IOriginARMWithdrawalQueueAssistedBalanceAdapter(ADAPTER).remove(requestId) {}
        catch (bytes memory reason) {
            _bubbleUnlessCacheRevert(reason);
        }
    }
}

/// @notice The ARM redeem entrypoints the assistant forwards.
interface IOriginARMRedeem {
    function requestRedeem(uint256 shares) external returns (uint256 requestId, uint256 assets);
    function claimRedeem(uint256 requestId) external returns (uint256 assets);
}

/// @notice The adapter's owner-path feed surface (keyed on `msg.sender`).
interface IOriginARMWithdrawalQueueAssistedBalanceAdapter {
    function ARM() external view returns (address);
    function submit(uint256 requestId) external;
    function remove(uint256 requestId) external;
}
