// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {BalanceAdapterBase} from "../BalanceAdapterBase.sol";
import {IBalanceAdapter} from "../IBalanceAdapter.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {IPositionDescribable} from "../IPositionDescribable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {RegisteredAssetLib} from "src/balances/RegisteredAssetLib.sol";
import {InvalidArguments, NotAuthorized} from "src/errors.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

/// @title Kelp DAO rsETH Withdrawal Queue Balance Adapter
/// @author KPK
/// @notice Reports assets owed to an account from open requests in Kelp DAO's rsETH exit queue
///         (the `LRTWithdrawalManager`).
/// @dev When a user unstakes rsETH, the rsETH is transferred to the manager (it is burned later, when the
///      request is unlocked) and a per-(asset, user) withdrawal request is recorded denominated in the asset the
///      user chose to receive (stETH, ETHx or native ETH). Until claimed, that value is invisible to
///      wallet/receipt-token adapters — it only lives as a pending claim on the manager. This adapter surfaces it:
///      for every asset Kelp supports it emits **one position per open request** under a single static positionId
///      (`abi.encode(withdrawalManager)`), valued at what Kelp will pay (see below). The payout asset lives in
///      `balanceAsset.asset` (so it is not duplicated in the positionId); each request's `isLocked` reflects its own
///      state — `false` for a claimable request, `true` for a locked/pending one — and its stable `userNonce` rides
///      in the typed
///      `positionInstanceId`, never in `positionId` (multiple requests share the static positionId and are
///      distinguished by their `positionInstanceId`; the verbose-only `positionLabels` carry just
///      `["Withdrawal Queue", "rsETH"]`). A request
///      counts as claimable only once the asset's lock cursor has passed the nonce AND the block delay has
///      elapsed (both gates, matching `completeWithdrawal`). The balance methods report the per-asset summed
///      total. The supported-asset set is discovered at runtime from
///      `lrtConfig().getSupportedAssetList()` rather than hardcoded, mirroring the dynamic-discovery
///      pattern in `AaveUmbrellaBalanceAdapter.sol`.
///
///      **Valuation — min at unlock.** `initiateWithdrawal` fixes `expectedAssetAmount =
///      getExpectedAssetAmount(asset, rsETHUnstaked)` at request time; when `unlockQueue` later passes the request it
///      pays `min(expectedAssetAmount, rsETHUnstaked * rsETHPrice / assetPrice)` at the then-current prices and
///      rewrites `expectedAssetAmount` to that payout. So a request the lock cursor has passed
///      (`userNonce < nextLockedNonce(asset)`) holds its exact payout and is reported as is, while a request still
///      behind the cursor holds only an upper bound that an rsETH price drop pushes above what Kelp will pay — it is
///      reported at `min(expectedAssetAmount, getExpectedAssetAmount(asset, rsETHUnstaked))`, the live
///      re-conversion (see {_cappedPending}).
///
///      **Oracle pause → pending reads 0.** On a drop beyond its price-change limit Kelp's LRTOracle pauses itself
///      (and the manager) WITHOUT storing the new price, so `rsETHPrice()` stays frozen at the pre-drop value and the
///      live cap would overstate. Kelp may still unlock at that frozen price if an admin unpauses the manager alone
///      (observed on mainnet 2026-05-14/15: requests unlocked at block 25_095_115 while the oracle stayed paused until
///      block 25_101_232), or may push a lower price first. So while the oracle reports `paused()` — or its pause state
///      cannot be read — every pending request reads 0 (leg omitted; under-report). Unlocked requests are exact and
///      never read the oracle (see {_oracleUnpaused}).
///
///      **Accepted window — unpaused but not yet repriced.** The gate keys on the `paused` flag, not on price
///      freshness: `LRTOracle.unpause()` only clears the flag, and `rsETHPrice()` stays frozen until
///      `updateRSETHPrice()` runs. In between, pending requests are capped at the frozen price — what Kelp would pay
///      if it unlocked then, but above the eventual payout after a real drop (mainnet: unpaused at block 25_101_232,
///      first update at 25_101_236). The oracle stores no update timestamp, so no view can tell a frozen price from a
///      fresh one; the window is accepted.
contract KelpWithdrawalQueueBalanceAdapter is BalanceAdapterBase {
    //
    // Constants
    //

    bytes32 private constant PROTOCOL_BRAND = ProtocolIds.KELP;
    bytes32 private constant PROTOCOL_ID = ProtocolIds.KELP;
    bytes32 private constant PROTOCOL_SUB_ID = ProtocolIds.KELP_WITHDRAWAL;

    //
    // Errors
    //

    /// @notice Thrown when the live `getExpectedAssetAmount` read ran out of the gas it was given rather than
    ///         answering.
    /// @dev Valuing a starved read at 0 would return successfully with a pending request missing, and a read that
    ///      succeeds is invisible to `PriceFeedLib._getAdapterPositions`'s per-adapter gas guard, which only
    ///      classifies calls that fail. The read must fail instead. It is raised in this adapter's top-level frame
    ///      (never inside the `buildPositionsSelf` self-call, whose 63/64 slice would score it at ~0.861 of the
    ///      guard's stipend, below the guard's 7/8) and classified against that frame by
    ///      `StaticCallLib.probeWordMetered`, so the per-adapter guard always re-scores it as
    ///      `INAVCalculator.AdapterGasExhausted` rather than as a benign revert that drops every leg of the adapter.
    error ExpectedAssetAmountGasExhausted(address manager, uint256 budget, uint256 consumed);

    /// @notice Thrown when a read on the oracle pause path (`lrtConfig`, `getContract(LRT_ORACLE)`, `paused`) ran out
    ///         of the gas it was given rather than answering.
    /// @dev Same reasoning and frame discipline as {ExpectedAssetAmountGasExhausted}: an unread pause state would zero
    ///      every pending request of a read that still succeeds. `target` is the contract whose read starved.
    error OracleReadGasExhausted(address target, uint256 budget, uint256 consumed);

    /// @dev `buildPositionsSelf`'s per-leg marker for a request the lock cursor has passed: its amount is exact and
    ///      takes no live cap. Any other value is the pending request's `rsETHUnstaked`, to be re-converted.
    uint256 private constant NOT_PENDING = type(uint256).max;

    /// @dev Kelp's LRTConfig registry key for its oracle (`LRTConstants.LRT_ORACLE`), as the manager resolves it.
    bytes32 private constant LRT_ORACLE = keccak256("LRT_ORACLE");

    /// @dev Lazy per-call oracle pause gate: not read yet / oracle readable and unpaused / paused or unreadable.
    uint256 private constant GATE_UNREAD = 0;
    uint256 private constant GATE_OPEN = 1;
    uint256 private constant GATE_CLOSED = 2;

    //
    // State
    //

    /// @notice Kelp DAO LRTWithdrawalManager contract (the rsETH exit queue).
    ILRTWithdrawalManager public immutable WITHDRAWAL_MANAGER;

    /// @notice Reference to NAVCalculator for asset registry access.
    INAVCalculator public immutable NAV_CALCULATOR;

    //
    // Constructor
    //

    /// @param withdrawalManager_ Address of Kelp's LRTWithdrawalManager contract.
    /// @param navCalculator_ The NAVCalculator address used for asset-registry filtering.
    constructor(address withdrawalManager_, address navCalculator_) {
        if (withdrawalManager_ == address(0)) {
            revert InvalidArguments();
        }
        AddressCheckLib.requireContract(withdrawalManager_, "WithdrawalManager");
        AddressCheckLib.requireContract(navCalculator_, "NAVCalculator");

        WITHDRAWAL_MANAGER = ILRTWithdrawalManager(withdrawalManager_);
        NAV_CALCULATOR = INAVCalculator(navCalculator_);
    }

    //
    // Balance computation
    //

    /// @notice Sums what Kelp will pay across all of `account`'s open requests for `asset`: `expectedAssetAmount`
    ///         for a request the lock cursor has passed, the live-capped {_cappedPending} for one still behind it —
    ///         or 0 for it while the oracle pause gate is closed.
    /// @dev `gate` is the caller's lazy pause-gate state ({GATE_UNREAD} until the first pending request resolves it via
    ///      {_resolveGate}); the resolved state is returned so a multi-asset caller reads the oracle at most once.
    ///      `userAssociatedNonces` is the public getter of an OZ `DoubleEndedQueue.Uint256Deque`; the
    ///      number of open requests is `end - begin`. `getUserWithdrawalRequest(asset, account, i)`
    ///      resolves to the deque's `.at(i)` for `i ∈ [0, end-begin)` — claimed requests are popped
    ///      off the front, so this only ever counts live claims. No out-of-bounds probing is needed.
    ///      **No adapter-level cap**: the full open-request set is summed. Kelp requests are keyed to the
    ///      unstaking `msg.sender` (no arbitrary-owner param), so a third party cannot inflate another
    ///      account's queue — a large count is self-inflicted, and reading it fully is always the honest
    ///      answer (a cap would silently truncate a real balance). See the Stader sibling's
    ///      `docs/operations/stader-withdrawal-queue-griefing.md` for the fail-open-NAV reasoning.
    function _owedForAsset(address asset, address account, uint256 gate)
        internal
        view
        returns (uint256 total, uint256)
    {
        if (account == address(0)) {
            return (0, gate);
        }

        (uint128 begin, uint128 end) = WITHDRAWAL_MANAGER.userAssociatedNonces(asset, account);
        uint256 count = end - begin;
        if (count == 0) {
            return (0, gate);
        }
        uint256 cursor = WITHDRAWAL_MANAGER.nextLockedNonce(asset);
        for (uint256 i = 0; i < count; i++) {
            (uint256 rsETHAmount, uint256 expectedAssetAmount,, uint256 userNonce) =
                WITHDRAWAL_MANAGER.getUserWithdrawalRequest(asset, account, i);
            if (expectedAssetAmount == 0) {
                continue;
            }
            if (userNonce < cursor) {
                total += expectedAssetAmount;
                continue;
            }
            gate = _resolveGate(gate);
            if (gate == GATE_OPEN) {
                total += _cappedPending(asset, rsETHAmount, expectedAssetAmount);
            }
        }
        return (total, gate);
    }

    /// @dev Resolves the lazy pause gate on first use: reads the oracle only while `gate` is still {GATE_UNREAD}.
    function _resolveGate(uint256 gate) private view returns (uint256) {
        if (gate != GATE_UNREAD) return gate;
        return _oracleUnpaused() ? GATE_OPEN : GATE_CLOSED;
    }

    /// @notice Whether Kelp's LRTOracle is readable and NOT paused — the precondition for valuing pending requests.
    /// @dev Resolves the oracle live, as the manager does: `WITHDRAWAL_MANAGER.lrtConfig()` →
    ///      `getContract(LRT_ORACLE)` → `paused()`. Anything short of a clean `false` — a failed read, a short reply,
    ///      an address word with bits above 160, a zero address, or a non-zero `paused` word — reads as paused, so
    ///      pending requests fall to 0 (under-report). A starved read reverts {OracleReadGasExhausted}; like the cap,
    ///      every caller runs in this adapter's top-level frame.
    ///
    ///      Checks the pause flag only, not price freshness: right after `unpause()` and before `updateRSETHPrice()`
    ///      the stored price is still the frozen one, and this returns true (the accepted window in the contract
    ///      NatSpec).
    function _oracleUnpaused() private view returns (bool) {
        address config = _probeAddress(address(WITHDRAWAL_MANAGER), abi.encodeCall(ILRTWithdrawalManager.lrtConfig, ()));
        if (config == address(0)) return false;
        address lrtOracle = _probeAddress(config, abi.encodeCall(ILRTConfig.getContract, (LRT_ORACLE)));
        if (lrtOracle == address(0)) return false;
        (bool hasWord, uint256 word) = _probeOracleRead(lrtOracle, abi.encodeCall(ILRTOracle.paused, ()));
        return hasWord && word == 0;
    }

    /// @dev One metered oracle-path read; reverts {OracleReadGasExhausted} when starved.
    function _probeOracleRead(address target, bytes memory data) private view returns (bool hasWord, uint256 word) {
        bool starved;
        uint256 budget;
        uint256 consumed;
        (, hasWord, word, starved, budget, consumed) = StaticCallLib.probeWordMetered(target, data);
        if (starved) revert OracleReadGasExhausted(target, budget, consumed);
    }

    /// @dev {_probeOracleRead} decoded as an address; `address(0)` when there is no word or it has bits above 160.
    function _probeAddress(address target, bytes memory data) private view returns (address) {
        (bool hasWord, uint256 word) = _probeOracleRead(target, data);
        if (!hasWord || word >> 160 != 0) return address(0);
        return address(uint160(word));
    }

    /// @notice Conservative amount owed for a request still behind the lock cursor:
    ///         `min(expectedAssetAmount, getExpectedAssetAmount(asset, rsETHAmount))`.
    /// @dev The request-time `expectedAssetAmount` caps the payout from above; `getExpectedAssetAmount` is the same
    ///      expression Kelp's unlock evaluates (`rsETHUnstaked * rsETHPrice / assetPrice`) at current prices. While
    ///      rsETH accrues, the min picks `expectedAssetAmount` (no value change); after a drop it tracks the live
    ///      re-conversion down.
    ///
    ///      **A failed live read is 0, not `expectedAssetAmount`.** The request-time amount is an upper bound that an
    ///      rsETH price drop can push above what Kelp will pay, so it cannot stand in for a missing live value;
    ///      reporting nothing errs in the only safe direction (as the Lido/Stader queue siblings and
    ///      `ERC4626RedeemLib.redeemValue` do) and the leg is omitted.
    ///
    ///      **A starved live read reverts.** Valued at 0 it would vanish from a read that still succeeds, which no
    ///      outer gas guard can see. `StaticCallLib.probeWordMetered` runs inline in the calling frame and classifies
    ///      starvation against it; every caller runs in this adapter's top-level frame (the positions path applies
    ///      the cap after the `buildPositionsSelf` self-call returns, see {_capPendingLegs}), so the raise always
    ///      reaches `PriceFeedLib`'s per-adapter guard as an out-of-gas (`AdapterGasExhausted`), never as a benign
    ///      revert that drops every leg.
    function _cappedPending(address asset, uint256 rsETHAmount, uint256 expectedAssetAmount)
        private
        view
        returns (uint256)
    {
        (, bool hasWord, uint256 live, bool starved, uint256 budget, uint256 consumed) = StaticCallLib.probeWordMetered(
            address(WITHDRAWAL_MANAGER),
            abi.encodeCall(ILRTWithdrawalManager.getExpectedAssetAmount, (asset, rsETHAmount))
        );
        if (starved) revert ExpectedAssetAmountGasExhausted(address(WITHDRAWAL_MANAGER), budget, consumed);
        if (!hasWord) return 0;
        return live < expectedAssetAmount ? live : expectedAssetAmount;
    }

    /// @notice Returns the set of assets Kelp's exit queue can pay out, discovered from LRTConfig.
    function _supportedAssets() internal view returns (address[] memory) {
        return ILRTConfig(WITHDRAWAL_MANAGER.lrtConfig()).getSupportedAssetList();
    }

    //
    // IBalanceAdapter
    //

    /// @inheritdoc IBalanceAdapter
    function underlyingAssetsSupported() external view override returns (address[] memory) {
        return _supportedAssets();
    }

    function protocolName() external pure returns (string memory) {
        return "Kelp DAO";
    }

    /// @inheritdoc IPositionDescribable
    /// @dev `["Withdrawal Queue", "rsETH"]` — category + the receipt-token symbol (matching the sibling queues). All
    ///      requests share the withdrawal-manager `positionId`; the per-request absolute `userNonce` is the typed
    ///      `positionInstanceId` on each leg, NOT a label.
    function positionLabels(bytes calldata) external pure override returns (string[] memory out) {
        out = new string[](2);
        out[0] = "Withdrawal Queue";
        out[1] = "rsETH";
    }

    /// @inheritdoc IBalanceAdapter
    function getAdapterBalanceForAsset(address account, address asset)
        external
        view
        override
        returns (uint256 amount, bool isDebt)
    {
        // No explicit supported-asset guard needed: for any asset this queue does not track, the
        // `userAssociatedNonces` deque is empty, so `_owedForAsset` returns 0.
        if (asset == address(0)) {
            return (0, false);
        }
        (amount,) = _owedForAsset(asset, account, GATE_UNREAD);
    }

    /// @inheritdoc IBalanceAdapter
    function getAdapterBalances(address account)
        external
        view
        override
        returns (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt)
    {
        if (account == address(0)) {
            return (new address[](0), new uint256[](0), new bool[](0));
        }

        address[] memory supported = _supportedAssets();
        address[] memory tmpAssets = new address[](supported.length);
        uint256[] memory tmpAmounts = new uint256[](supported.length);
        uint256 count;
        uint256 gate = GATE_UNREAD;

        for (uint256 i = 0; i < supported.length; i++) {
            uint256 owed;
            (owed, gate) = _owedForAsset(supported[i], account, gate);
            if (owed > 0) {
                tmpAssets[count] = supported[i];
                tmpAmounts[count] = owed;
                count++;
            }
        }

        assets = new address[](count);
        amounts = new uint256[](count);
        isDebt = new bool[](count);
        for (uint256 i = 0; i < count; i++) {
            assets[i] = tmpAssets[i];
            amounts[i] = tmpAmounts[i];
        }
    }

    /// @inheritdoc IBalanceAdapter
    /// @notice Returns ONE position PER open withdrawal request under the static
    ///         `positionId = abi.encode(withdrawalManager)`. Each leg's `isLocked` reflects that request's state
    ///         (claimable → `false`, pending → `true`) and its `userNonce` is the leg's typed `positionInstanceId`.
    /// @dev All legs share `positionId = abi.encode(withdrawalManager)`; the payout asset is in `balanceAsset.asset`,
    ///      so it is not duplicated in the positionId. For each supported+registered asset, the account's open
    ///      requests are each emitted as a separate `Supplied` leg: `expectedAssetAmount` once the lock cursor has
    ///      passed the request, else live-capped by {_cappedPending}, or 0 while the oracle is paused (a pending leg
    ///      valued at 0 is dropped, and a starved read reverts — see {_capPendingLegs}). A request is claimable
    ///      (`isLocked = false`) only when BOTH gates pass: the asset's lock cursor has advanced past its nonce
    ///      (`userNonce < nextLockedNonce(asset)`) AND the per-request block delay has elapsed
    ///      (`block.number >= withdrawalStartBlock + withdrawalDelayBlocks()`) — matching `LRTWithdrawalManager`'s own
    ///      `completeWithdrawal` checks. Either gate failing → pending (`isLocked = true`). The per-asset legs sum to
    ///      `_owedForAsset`'s total for that asset; across assets they sum to `getAdapterBalances`. The request id
    ///      (`userNonce`) rides in the typed `positionInstanceId`, NOT in `positionId`. A zero-amount leg is omitted.
    ///      Only assets registered in NAVCalculator (and matching `assetFilter`, if set) are emitted.
    function getAdapterPositions(address account, address assetFilter)
        external
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        if (account == address(0)) {
            return new INAVCalculator.PositionBalance[](0);
        }

        // Resolve `assetFilter` into a concrete asset list HERE, so the heavy build loop (delegated to
        // `buildPositionsSelf` via an external self-call) no longer carries `assetFilter` at the bottom of its stack
        // frame — that one extra slot was tipping the build over the via_ir stack limit.
        address[] memory supported = _supportedAssets();
        address[] memory assetsToProcess;
        if (assetFilter == address(0)) {
            assetsToProcess = supported;
        } else {
            bool isSupported;
            for (uint256 a = 0; a < supported.length; a++) {
                if (supported[a] == assetFilter) {
                    isSupported = true;
                    break;
                }
            }
            if (!isSupported) {
                return new INAVCalculator.PositionBalance[](0);
            }
            assetsToProcess = new address[](1);
            assetsToProcess[0] = assetFilter;
        }

        uint256[] memory pendingRsETH;
        (positions, pendingRsETH) = this.buildPositionsSelf(account, assetsToProcess);
        _capPendingLegs(positions, pendingRsETH);
    }

    /// @dev Values every leg `buildPositionsSelf` marked pending — 0 while the oracle pause gate is closed (read once,
    ///      on the first pending leg), else {_cappedPending} — and drops the legs valued at 0, compacting `positions`
    ///      in place. Runs HERE, in the adapter's top-level frame, not in the self-call: a starved read raised inside
    ///      the self-call would reach `PriceFeedLib`'s guard having consumed only ~0.861 of its stipend — below its
    ///      7/8 — and be scored a benign revert that drops every leg.
    function _capPendingLegs(INAVCalculator.PositionBalance[] memory positions, uint256[] memory pendingRsETH)
        private
        view
    {
        uint256 n;
        uint256 gate = GATE_UNREAD;
        for (uint256 i = 0; i < positions.length; i++) {
            uint256 rsETHAmount = pendingRsETH[i];
            if (rsETHAmount != NOT_PENDING) {
                gate = _resolveGate(gate);
                if (gate != GATE_OPEN) {
                    continue;
                }
                INAVCalculator.PositionBalance memory leg = positions[i];
                uint256 amount = _cappedPending(leg.balanceAsset.asset, rsETHAmount, leg.amount);
                if (amount == 0) {
                    continue;
                }
                leg.amount = amount;
            }
            if (n != i) {
                positions[n] = positions[i];
            }
            n++;
        }
        assembly ("memory-safe") {
            mstore(positions, n)
        }
    }

    /// @notice Builds the per-request legs for `account` across the pre-filtered `assets`. Split out of
    ///         `getAdapterPositions` and reached via an external self-call so that `assetFilter` is NOT in this
    ///         frame's stack — without that, the build (sizing pre-pass + emission loop + per-leg struct) exceeds the
    ///         via_ir stack limit.
    /// @dev External (not internal) ON PURPOSE: an internal call inlines, re-merging the frames and re-introducing the
    ///      overflow. Guarded so only this contract can invoke it — it is an implementation detail, not a public API.
    ///      Pending legs carry the request-time `expectedAssetAmount`; `pendingRsETH[i]` is their `rsETHUnstaked` (or
    ///      {NOT_PENDING}) and the caller applies the live cap in its own frame (see {_capPendingLegs}).
    function buildPositionsSelf(address account, address[] calldata assets)
        external
        view
        returns (INAVCalculator.PositionBalance[] memory positions, uint256[] memory pendingRsETH)
    {
        if (msg.sender != address(this)) revert NotAuthorized();

        INAVCalculator.Asset[] memory reg = NAV_CALCULATOR.getRegisteredAssets();
        uint256 delayBlocks = WITHDRAWAL_MANAGER.withdrawalDelayBlocks();

        uint256 nAssets = assets.length;

        // Size the scratch array to the sum of per-asset open-request counts, an upper bound on the number of legs
        // (zero-amount requests drop below it). Cache each count so the emission loop below does NOT re-read
        // `userAssociatedNonces` per asset. No cap — the full set is emitted (see `_owedForAsset`).
        uint256 cap;
        uint256[] memory counts = new uint256[](nAssets);
        for (uint256 a = 0; a < nAssets; a++) {
            (uint128 begin, uint128 end) = WITHDRAWAL_MANAGER.userAssociatedNonces(assets[a], account);
            uint256 c = end - begin;
            counts[a] = c;
            cap += c;
        }

        // Static positionId = the WithdrawalManager (the immutable anchor). The payout asset is already in
        // `balanceAsset.asset` (part of the identity key), so it is NOT duplicated in the positionId; per-request
        // legs are distinguished for display by their `userNonce` (in `positionInstanceId`).
        bytes memory positionId = abi.encode(address(WITHDRAWAL_MANAGER));
        positions = new INAVCalculator.PositionBalance[](cap);
        pendingRsETH = new uint256[](cap);
        uint256 n;
        for (uint256 a = 0; a < nAssets; a++) {
            if (counts[a] == 0) {
                continue;
            }
            address asset = assets[a];
            (INAVCalculator.Asset memory underlying, bool registered) = RegisteredAssetLib.find(reg, asset);
            if (!registered) {
                continue;
            }
            // Append this asset's per-request legs (extracted to keep this loop under the stack limit).
            // `counts[a]` (open-request count) is reused from the sizing pre-pass — no second nonce-range read.
            n = _appendAssetLegs(
                account, asset, underlying, counts[a], delayBlocks, positionId, positions, pendingRsETH, n
            );
        }

        // Trim both scratch arrays to the legs actually written (zero-amount requests drop below `cap`).
        assembly ("memory-safe") {
            mstore(positions, n)
            mstore(pendingRsETH, n)
        }
    }

    /// @dev Appends one `Supplied` leg per open request of `(asset, account)` into `temp` (starting at `n`), returning
    ///      the new count. Holds the inner per-request loop of `buildPositionsSelf`; extracted so the outer per-asset
    ///      scope stays within the via_ir stack limit. `c` is the open-request count from the sizing pre-pass (reused
    ///      here rather than re-reading `userAssociatedNonces`); zero-amount requests are skipped. Each leg carries
    ///      `expectedAssetAmount`; `pendingRsETH[n]` records the request's `rsETHUnstaked` when it is still behind the
    ///      lock cursor (live-capped by the caller), else {NOT_PENDING}.
    function _appendAssetLegs(
        address account,
        address asset,
        INAVCalculator.Asset memory underlying,
        uint256 c,
        uint256 delayBlocks,
        bytes memory positionId,
        INAVCalculator.PositionBalance[] memory temp,
        uint256[] memory pendingRsETH,
        uint256 n
    ) private view returns (uint256) {
        uint256 cursor = WITHDRAWAL_MANAGER.nextLockedNonce(asset);

        for (uint256 i = 0; i < c; i++) {
            (uint256 rsETHAmount, uint256 owed, uint256 startBlock, uint256 userNonce) =
                WITHDRAWAL_MANAGER.getUserWithdrawalRequest(asset, account, i);
            if (owed == 0) {
                continue;
            }
            pendingRsETH[n] = userNonce < cursor ? NOT_PENDING : rsETHAmount;
            // Claimable only when the lock cursor has passed AND the block delay has elapsed.
            bool unlocked = (userNonce < cursor) && (block.number >= startBlock + delayBlocks);
            temp[n++] = INAVCalculator.PositionBalance({
                balanceAsset: underlying,
                balanceAdapter: address(this),
                amount: owed,
                isDebt: false,
                protocolBrand: PROTOCOL_BRAND,
                protocolId: PROTOCOL_ID,
                protocolSubId: PROTOCOL_SUB_ID,
                positionId: positionId,
                positionKind: PositionKind.Supplied,
                isLocked: !unlocked,
                positionInstanceId: bytes32(userNonce)
            });
        }
        return n;
    }
}

/// @notice Minimal interface for Kelp DAO's LRTWithdrawalManager (the rsETH exit queue).
interface ILRTWithdrawalManager {
    /// @notice Address of the LRTConfig that holds the supported-asset registry.
    function lrtConfig() external view returns (address);

    /// @notice Public getter of the per-(asset, user) `DoubleEndedQueue.Uint256Deque` of open nonces.
    /// @return begin Front index of the deque (advances as requests are claimed).
    /// @return end One-past-the-back index. Open-request count is `end - begin`.
    function userAssociatedNonces(address asset, address user) external view returns (uint128 begin, uint128 end);

    /// @notice Returns the `userIndex`-th open withdrawal request for `(asset, user)`.
    /// @param userIndex Relative index into the user's deque, `0 ..= (end - begin - 1)`.
    /// @return rsETHAmount rsETH unstaked into the request (held by the manager until unlock burns it).
    /// @return expectedAssetAmount Request-time upper bound on the payout while the request is behind the lock cursor;
    ///         the exact payout once `unlockQueue` has passed it (rewritten to the min at unlock).
    /// @return withdrawalStartBlock Block at which the request was created.
    /// @return userNonce Absolute nonce of the request within the asset's queue.
    function getUserWithdrawalRequest(address asset, address user, uint256 userIndex)
        external
        view
        returns (uint256 rsETHAmount, uint256 expectedAssetAmount, uint256 withdrawalStartBlock, uint256 userNonce);

    /// @notice The asset's lock cursor: a request is unlocked by the cursor once `userNonce < nextLockedNonce(asset)`.
    /// @dev Advanced by the manager's `unlockQueue(asset)` as the unstaking vault accrues claimable assets.
    function nextLockedNonce(address asset) external view returns (uint256);

    /// @notice Global block delay that must elapse after `withdrawalStartBlock` before a request is claimable.
    /// @dev Second claimability gate alongside the lock cursor (both required), per `completeWithdrawal`.
    function withdrawalDelayBlocks() external view returns (uint256);

    /// @notice `amount` rsETH re-converted to `asset` at the oracle's current stored prices:
    ///         `amount * rsETHPrice() / getAssetPrice(asset)` — the expression that fixes a request's
    ///         `expectedAssetAmount` at request time and that `unlockQueue` evaluates for the payout cap at unlock.
    function getExpectedAssetAmount(address asset, uint256 amount) external view returns (uint256);
}

/// @notice Minimal interface for Kelp DAO's LRTConfig.
interface ILRTConfig {
    /// @notice The list of assets Kelp supports (and therefore can pay out from the exit queue).
    function getSupportedAssetList() external view returns (address[] memory);

    /// @notice Kelp's contract registry; `getContract(keccak256("LRT_ORACLE"))` is the LRTOracle the manager prices
    ///         against.
    function getContract(bytes32 contractId) external view returns (address);
}

/// @notice Minimal interface for Kelp DAO's LRTOracle.
interface ILRTOracle {
    /// @notice True while the oracle is paused — set by itself on an rsETH drop beyond its price-change limit, which
    ///         leaves `rsETHPrice()` frozen at the pre-drop value.
    function paused() external view returns (bool);
}
