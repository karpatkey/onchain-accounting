// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {SingleAssetBalanceAdapterBase} from "../SingleAssetBalanceAdapterBase.sol";
import {IBalanceAdapter} from "../IBalanceAdapter.sol";
import {IPositionDescribable} from "../IPositionDescribable.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {RegisteredAssetLib} from "src/balances/RegisteredAssetLib.sol";
import {InvalidArguments} from "src/errors.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

/// @title Stader Withdrawal Queue Balance Adapter
/// @author KPK
/// @notice Reports the in-flight ETH owed to an account from open requests in Stader's `UserWithdrawalManager`.
/// @dev Requesting an unstake burns ETHx and records a `requestId` owned by the account; until claimed the value lives
///      as ETH owed by the manager and is invisible to a wallet/receipt-token scan. The claim pays **native ETH** whose
///      amount is fixed at finalization, so the position is denominated in `UNDERLYING_TOKEN` (native-ETH sentinel /
///      WETH), not ETHx. This adapter enumerates the account's LIVE requests **on-chain** via
///      `getRequestIdsByUser(account)` — Stader removes an id from that array on claim (swap-and-pop in
///      `deleteRequestId`), so it holds only un-claimed requests, and the protocol caps it at
///      `maxNonRedeemedUserRequestCount` (1000 on mainnet). It emits **one `Supplied` leg per open request**, all under
///      a single static `positionId = abi.encode(address(USER_WITHDRAWAL_MANAGER))`, with each request's `isLocked`
///      reflecting its own state (finalized → `false`, pending → `true`) and its request id in the typed
///      `positionInstanceId` (ephemeral — the entry is deleted on claim). The balance getters
///      (`getAdapterBalances`) report the summed total.
///
///      **On-chain enumeration vs. third-party injection — no adapter-level cap.** `requestWithdraw(ethXAmount, _owner)`
///      pulls the *caller's* ETHx but records the request under an arbitrary `_owner` (claimable only by `_owner`). So
///      anyone can plant a request owned by this account by burning their own ETHx — but they donate that ETH to the
///      account and cannot recover it, so the injected value is **real, claimable, and self-funded** (equivalent to an
///      airdrop, which the wallet ERC20 adapter likewise reports). The read therefore loops *every* live request (one
///      external `userWithdrawRequests` read each), with no adapter-imposed skip guard — the only bound is Stader's own
///      `maxNonRedeemedUserRequestCount` (1000 on mainnet). This is deliberate: skipping (reporting 0) above some cap
///      would silently zero a *real, claimable* balance, whereas reporting it fully is always the honest, over-report-safe
///      answer. The residual is gas: an account griefed toward the 1000 ceiling makes its own NAV read expensive
///      (measured ~17-20k gas/request; ~20M at 1000), which under a constrained gas budget can OOG the aggregate
///      `getAccountNav` for **that account only**. That failure is liveness-only and safe: NAV reads are async/off-chain
///      (ADR 0017), a reverting read means the consumer (the shares layer) simply does not process that account's
///      request rather than acting on a wrong value — never a mis-valuation, never an over-report, and never affecting
///      any other account. The griefer permanently loses the donated ETH, and the account can restore its own read by
///      claiming/pruning its queue. See `docs/operations/stader-withdrawal-queue-griefing.md`.
contract StaderWithdrawalQueueBalanceAdapter is SingleAssetBalanceAdapterBase {
    //
    // Constants
    //

    bytes32 private constant PROTOCOL_BRAND = ProtocolIds.STADER;
    bytes32 private constant PROTOCOL_ID = ProtocolIds.STADER;
    bytes32 private constant PROTOCOL_SUB_ID = ProtocolIds.STADER_WITHDRAWAL;

    //
    // Errors
    //

    /// @notice Thrown when the live `previewWithdraw` read ran out of the gas it was given rather than answering.
    /// @dev Valuing a starved read at 0 would return successfully with a pending request missing, and a read that
    ///      succeeds is invisible to `PriceFeedLib._getAdapterPositions`'s per-adapter gas guard, which only
    ///      classifies calls that fail. The read must fail instead. It is raised inline in this adapter's frame
    ///      and classified against that frame by `StaticCallLib.probeWordMetered`, so the per-adapter guard
    ///      always re-scores it as `INAVCalculator.AdapterGasExhausted` rather than as a benign revert that drops
    ///      every leg of the adapter.
    error PreviewWithdrawGasExhausted(address stakePoolManager, uint256 budget, uint256 consumed);

    //
    // State
    //

    /// @notice Stader UserWithdrawalManager contract (source of the per-account request list + per-request data).
    IUserWithdrawalManager public immutable USER_WITHDRAWAL_MANAGER;

    /// @notice Stader StaderStakePoolsManager — its `previewWithdraw` gives the LIVE ETH value of a request's burned
    ///         ETHx, used to cap a not-yet-finalized request's stale request-time estimate (see {_owedForRequest}).
    ///         Derived at construction from `USER_WITHDRAWAL_MANAGER.staderConfig().getStakePoolManager()`.
    IStaderStakePoolsManager public immutable STAKE_POOL_MANAGER;

    /// @notice Reference to NAVCalculator for asset registry access.
    INAVCalculator public immutable NAV_CALCULATOR;

    //
    // Constructor
    //

    /// @param userWithdrawalManager_ Address of Stader's UserWithdrawalManager contract. Must be a contract.
    /// @param underlyingToken_       Address of the asset positions are denominated in — what Stader pays on claim
    ///        (native ETH; the ERC-7528 sentinel / WETH on mainnet). Must be non-zero.
    /// @param navCalculator_         The NAVCalculator address used for asset-registry filtering. Must be a contract.
    constructor(address userWithdrawalManager_, address underlyingToken_, address navCalculator_)
        SingleAssetBalanceAdapterBase(underlyingToken_)
    {
        if (userWithdrawalManager_ == address(0)) revert InvalidArguments();
        AddressCheckLib.requireContract(userWithdrawalManager_, "UserWithdrawalManager");
        AddressCheckLib.requireContract(navCalculator_, "NAVCalculator");

        USER_WITHDRAWAL_MANAGER = IUserWithdrawalManager(userWithdrawalManager_);
        NAV_CALCULATOR = INAVCalculator(navCalculator_);

        // Derive the StakePoolManager (for the live pending-request cap) from Stader's own config graph. Immutable —
        // no extra constructor arg. requireContract fails loud if the graph doesn't resolve to a contract at deploy.
        address stakePoolManager =
            IStaderConfig(IUserWithdrawalManager(userWithdrawalManager_).staderConfig()).getStakePoolManager();
        AddressCheckLib.requireContract(stakePoolManager, "StakePoolManager");
        STAKE_POOL_MANAGER = IStaderStakePoolsManager(stakePoolManager);
    }

    //
    // Balance computation
    //

    /// @inheritdoc SingleAssetBalanceAdapterBase
    /// @dev Sums the ETH owed across `account`'s open (un-claimed) requests. Enumerates `getRequestIdsByUser` (live-only,
    ///      protocol-bounded to 1000) and values each via {_owedForRequest}. No adapter-level cap — see contract NatSpec.
    function _owedAmount(address account) internal view override returns (uint256 total) {
        uint256[] memory ids = _liveRequestIds(account);
        for (uint256 i = 0; i < ids.length; i++) {
            (uint256 amount,) = _owedForRequest(account, ids[i]);
            total += amount;
        }
    }

    //
    // IBalanceAdapter
    //

    /// @inheritdoc IBalanceAdapter
    /// @notice Returns ONE ETH-denominated `Supplied` leg per open (un-claimed) request, all sharing the static
    ///         `positionId = abi.encode(address(USER_WITHDRAWAL_MANAGER))`. Each leg's `isLocked` reflects that
    ///         request's state (finalized → `false`, pending → `true`) and its request id is the typed
    ///         `positionInstanceId`.
    /// @dev Dropped entirely if the underlying asset is not registered in NAVCalculator. Zero-amount legs are skipped.
    ///      The legs sum to {_owedAmount}'s total.
    function getAdapterPositions(address account, address assetFilter)
        external
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        // Asset-filter mismatch → no positions for this adapter.
        if (assetFilter != address(0) && assetFilter != UNDERLYING_TOKEN) {
            return new INAVCalculator.PositionBalance[](0);
        }

        uint256[] memory ids = _liveRequestIds(account);
        if (ids.length == 0) {
            return new INAVCalculator.PositionBalance[](0);
        }

        // Underlying must be registered in NAVCalculator for the position to count in NAV.
        INAVCalculator.Asset[] memory reg = NAV_CALCULATOR.getRegisteredAssets();
        (INAVCalculator.Asset memory underlying, bool registered) = RegisteredAssetLib.find(reg, UNDERLYING_TOKEN);
        if (!registered) {
            return new INAVCalculator.PositionBalance[](0);
        }

        bytes memory positionId = abi.encode(address(USER_WITHDRAWAL_MANAGER));
        INAVCalculator.PositionBalance[] memory temp = new INAVCalculator.PositionBalance[](ids.length);
        uint256 n;
        for (uint256 i = 0; i < ids.length; i++) {
            (uint256 amount, bool finalized) = _owedForRequest(account, ids[i]);
            if (amount == 0) {
                continue;
            }
            temp[n++] = INAVCalculator.PositionBalance({
                balanceAsset: underlying,
                balanceAdapter: address(this),
                amount: amount,
                isDebt: false,
                protocolBrand: PROTOCOL_BRAND,
                protocolId: PROTOCOL_ID,
                protocolSubId: PROTOCOL_SUB_ID,
                positionId: positionId,
                positionKind: PositionKind.Supplied,
                isLocked: !finalized,
                positionInstanceId: bytes32(ids[i])
            });
        }

        positions = new INAVCalculator.PositionBalance[](n);
        for (uint256 i = 0; i < n; i++) {
            positions[i] = temp[i];
        }
    }

    /// @inheritdoc IPositionDescribable
    function protocolName() external pure returns (string memory) {
        return "Stader";
    }

    /// @inheritdoc IPositionDescribable
    /// @dev `["Withdrawal Queue", "ETHx"]` — category + the receipt-token symbol (matching the sibling queues). All
    ///      requests share the queue `positionId`; the per-request id is the typed `positionInstanceId`, NOT a label.
    function positionLabels(bytes calldata) external pure override returns (string[] memory out) {
        out = new string[](2);
        out[0] = "Withdrawal Queue";
        out[1] = "ETHx";
    }

    //
    // Internal
    //

    /// @dev The account's LIVE (un-claimed) request ids, or an empty array if none / `account == 0`.
    ///      `getRequestIdsByUser` returns `requestIdsByUserAddress[account]`, which Stader keeps pruned to only
    ///      un-claimed requests (swap-and-pop on claim) and caps at 1000. No adapter-level cap is applied on top — see
    ///      the contract NatSpec for why the full list is always read.
    function _liveRequestIds(address account) internal view returns (uint256[] memory ids) {
        if (account == address(0)) {
            return new uint256[](0);
        }
        ids = USER_WITHDRAWAL_MANAGER.getRequestIdsByUser(account);
    }

    /// @dev ETH owed for a single request and whether it is finalized. `amount` is 0 if not owned by `account` (a
    ///      claimed/unknown id reads back with `owner == address(0)`). Finalized (`ethFinalized > 0`) → exact
    ///      `ethFinalized`. Pending → the CONSERVATIVE min of the request-time estimate `ethExpected` and the LIVE
    ///      re-conversion of the burned ETHx (`previewWithdraw(ethXAmount)`): `ethExpected` is frozen at request time,
    ///      so a subsequent ETHx/ETH rate drop (slashing / exit penalty) would leave it overstating the true owed
    ///      amount until finalization — the cap tracks the live rate down (mirrors the Lido adapter's `_cappedOwed`).
    ///      A pending request whose live read failed is 0 (see {_cappedPending}) and its leg is skipped.
    function _owedForRequest(address account, uint256 requestId)
        internal
        view
        returns (uint256 amount, bool finalized)
    {
        (address owner, uint256 ethXAmount, uint256 ethExpected, uint256 ethFinalized,) =
            USER_WITHDRAWAL_MANAGER.userWithdrawRequests(requestId);
        if (owner != account) return (0, false);
        if (ethFinalized > 0) return (ethFinalized, true);
        return (_cappedPending(ethXAmount, ethExpected), false);
    }

    /// @dev Conservative value for a not-yet-finalized request: `min(ethExpected, previewWithdraw(ethXAmount))`.
    ///
    ///      **A failed live read is 0, not `ethExpected`.** The request-time estimate is an upper bound that a rate
    ///      drop can push above what Stader will pay, so it cannot stand in for a missing live value; reporting
    ///      nothing errs in the only safe direction (as the EtherFi queue sibling and
    ///      `ERC4626RedeemLib.redeemValue` do).
    ///
    ///      **A starved live read reverts.** Valued at 0 it would vanish from a read that still succeeds, which no
    ///      outer gas guard can see. `StaticCallLib.probeWordMetered` runs inline in this adapter's frame and
    ///      classifies starvation against that frame, so the raise always reaches `PriceFeedLib`'s per-adapter
    ///      guard as an out-of-gas (`AdapterGasExhausted`), never as a benign revert that drops every leg.
    function _cappedPending(uint256 ethXAmount, uint256 ethExpected) internal view returns (uint256) {
        (, bool hasWord, uint256 live, bool starved, uint256 budget, uint256 consumed) = StaticCallLib.probeWordMetered(
            address(STAKE_POOL_MANAGER), abi.encodeCall(IStaderStakePoolsManager.previewWithdraw, (ethXAmount))
        );
        if (starved) revert PreviewWithdrawGasExhausted(address(STAKE_POOL_MANAGER), budget, consumed);
        if (!hasWord) return 0;
        return live < ethExpected ? live : ethExpected;
    }
}

/// @notice Minimal interface for Stader's UserWithdrawalManager.
interface IUserWithdrawalManager {
    /// @notice The list of ongoing (un-claimed) withdraw request ids for `owner`. Pruned on claim (swap-and-pop) and
    ///         capped by the protocol at `maxNonRedeemedUserRequestCount`.
    function getRequestIdsByUser(address owner) external view returns (uint256[] memory requestIds);

    /// @notice The StaderConfig contract (the protocol's address registry).
    function staderConfig() external view returns (address);

    /// @return owner Owner of the request (zero after a successful claim).
    /// @return ethXAmount Amount of ETHx originally burned to create the request.
    /// @return ethExpected Estimated ETH owed at request time (rate-converted).
    /// @return ethFinalized Exact ETH owed once the batch is finalized; zero before finalization.
    /// @return requestBlock Block at which the request was created.
    function userWithdrawRequests(uint256 requestId)
        external
        view
        returns (address owner, uint256 ethXAmount, uint256 ethExpected, uint256 ethFinalized, uint256 requestBlock);
}

/// @notice Minimal interface for Stader's StaderConfig (address registry) — only the getter this adapter needs.
interface IStaderConfig {
    function getStakePoolManager() external view returns (address);
}

/// @notice Minimal interface for Stader's StaderStakePoolsManager — the live ETHx→ETH re-conversion used to cap a
///         pending request's stale request-time estimate.
interface IStaderStakePoolsManager {
    /// @notice Current ETH value of `ethXAmount` ETHx at the live exchange rate (Stader's shares→assets preview).
    function previewWithdraw(uint256 ethXAmount) external view returns (uint256);
}
