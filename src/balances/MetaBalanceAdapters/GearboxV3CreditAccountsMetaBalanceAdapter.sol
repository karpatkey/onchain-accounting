// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MetaBalanceAdapter} from "../MetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LabelLib} from "src/balances/LabelLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {GasStipendLib} from "src/utils/GasStipendLib.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title Gearbox V3 Credit Accounts Meta Balance Adapter
/// @author KPK
/// @notice One immutable adapter that reports an account's **borrow-side** Gearbox V3 positions — the collateral
///         basket and the debt held in its **Credit Accounts** — complementing `GearboxV3MarketsMetaBalanceAdapter`,
///         which covers only the passive ERC4626 *supply* side (pool LPs). The instance coordinate is the **credit
///         account address** (widened to bytes32); the active set lives on NAVCalculator
///         (`addMetaInstances`/`removeMetaInstances`, MANAGER-gated). See ADR 0010.
/// @dev **Why the credit account is the instance (not the CreditManager).** Gearbox V3 has no on-chain
///      borrower→creditAccount lookup — `ICreditManagerV3` exposes only the reverse
///      (`creditAccountInfo(ca).borrower`) plus `creditAccounts()` returning *every* open account. Keying on the
///      CreditManager would therefore force an unbounded scan of all accounts inside the NAV read (an OOG there is
///      NOT caught by NAVCalculator's try/catch, so it would brick the account's whole scan). Keying on the credit
///      account instead makes discovery a governance concern: the fund's own credit accounts are curated as the
///      instance set (exactly like Morpho markets or Aave instances), and each read is O(#instances). Per instance:
///        - the adapter resolves the CreditManager from the credit account (`ICreditAccountV3.creditManager()`) and
///          confirms `creditAccountInfo(ca).borrower == account` — so a queried sub-account only ever sees the credit
///          accounts it actually owns (a closed/liquidated CA reads `borrower == address(0)` ⇒ empty);
///        - it emits one **Borrowed** leg (`isDebt = true`) for the total owed in the pool's underlying
///          (`debt + accruedInterest + accruedFees` from `calcDebtAndCollateral(ca, DEBT_ONLY)`), and one
///          **Collateral** leg per enabled token (`balanceOf(ca)`), so NAV nets the basket against the debt into the
///          trader's equity — the same double-entry the Aave/Spark/Euler adapters use.
///      All legs of a credit account share its `positionId` (`abi.encode(creditAccount)`) and are distinguished by
///      `positionKind` + `balanceAsset`; `positionInstanceId` is `bytes32(0)` (the credit account *is* the instance,
///      so its identity lives in `positionId`, not in the ephemeral field).
///
///      **Never over-reports (assisted-family spirit, on-chain here).** If the debt read fails for a credit account,
///      the WHOLE account is dropped (empty) rather than emitting collateral with no offsetting debt — reporting
///      collateral alone would overstate equity. Collateral tokens that are unregistered/unpriced in NAVCalculator
///      are likewise dropped while the full debt is still counted, so the position can only **under**-report.
///
///      **Starvation is not an answer.** Every fail-open protocol read on the NAV path tells a read that ran out of
///      gas apart from one that reverted: a revert keeps the fail-open answer above, a starved read reverts
///      {CreditAccountReadGasExhausted}, which the base fan-out surfaces as `InstanceGasExhausted`. Swallowing it
///      instead would return successfully with the account (or a collateral token) silently missing — invisible to
///      every outer guard (see `GasStipendLib`'s "What this cannot see at all").
///
///      **Valuation note.** Collateral is valued at instantaneous on-chain token balances priced by NAVCalculator's
///      external oracles (the basket includes leveraged positions) — not a manipulation-resistant mark; acceptable
///      under the asynchronous NAV-consumer model (see ADR 0017), same as the AMM-LP adapters.
contract GearboxV3CreditAccountsMetaBalanceAdapter is MetaBalanceAdapter {
    /// @notice A Gearbox read on the NAV path consumed essentially its whole frame instead of answering.
    /// @dev Raised so the instance FAILS rather than returning with a leg missing; the base fan-out re-raises it
    ///      as `INAVCalculator.InstanceGasExhausted`. `budget` is the frame the read was classified against —
    ///      the frame, not the stipend it forwarded, so this guard never fires below the fan-out's own threshold
    ///      (see `StaticCallLib.probeWordMetered`).
    error CreditAccountReadGasExhausted(address target, uint256 budget, uint256 consumed);

    /// @param navCalculator_ The NAVCalculator contract for asset-registry access.
    constructor(address navCalculator_) MetaBalanceAdapter(navCalculator_) {}

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `instance` is the credit account address. Returns an empty array when: the credit manager can't be
    ///      resolved, the account is not the credit account's borrower, or the debt can't be valued or reported
    ///      (whole-account drop, so collateral is never reported without its offsetting debt). Reverts
    ///      {CreditAccountReadGasExhausted} when any protocol read on this path is starved.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory)
    {
        address ca = _toAddress(instance);

        address cm = _creditManagerOf(ca);
        if (cm == address(0)) return new INAVCalculator.PositionBalance[](0);

        (uint256 enabledMask, address borrower) = _accountInfo(cm, ca);
        if (borrower != account) return new INAVCalculator.PositionBalance[](0);

        // Value the obligation FIRST. If it can't be read, drop the whole credit account — emitting collateral without
        // its offsetting debt would overstate equity (over-report). A successful read with debt == 0 is fine (a
        // pure-long account: collateral, no borrow).
        (bool debtOk, uint256 debt) = _debtOf(cm, ca);
        if (!debtOk) return new INAVCalculator.PositionBalance[](0);

        // Same reasoning one step further: a debt that is READ but cannot be REPORTED — `underlying()`
        // unreadable, or the underlying not a registered NAV asset — would leave the collateral legs below
        // standing alone, which overstates equity exactly as an unreadable debt would. Checked on registration
        // only, not the assetFilter: a filtered view showing collateral while hiding an unreportable debt
        // over-reports the same way. The asset resolved here is the one the Borrowed leg is emitted in — read
        // once, so no later read can disagree with the gate.
        INAVCalculator.Asset memory debtAsset;
        if (debt > 0) {
            bool reportable;
            (reportable, debtAsset) = _debtReportable(cm);
            if (!reportable) return new INAVCalculator.PositionBalance[](0);
        }

        // Upper bound: one Collateral leg per enabled token + one Borrowed leg. Over-allocate and resize (a tighter
        // count would mean re-reading balances/registry twice). `enabledMask` is bounded by the manager's allowed-token
        // count, and only set bits are visited.
        INAVCalculator.PositionBalance[] memory temp = new INAVCalculator.PositionBalance[](_popcount(enabledMask) + 1);
        uint256 n;
        n = _appendCollateral(ca, cm, enabledMask, assetFilter, temp, n);
        n = _appendBorrow(ca, debtAsset, debt, assetFilter, temp, n);

        INAVCalculator.PositionBalance[] memory positions = new INAVCalculator.PositionBalance[](n);
        for (uint256 i = 0; i < n; i++) {
            positions[i] = temp[i];
        }
        return positions;
    }

    /// @dev Appends one `Collateral` leg per enabled token the credit account holds a balance of. Unregistered or
    ///      asset-filtered-out tokens, and zero balances, are skipped (the account can only under-report). Iterates
    ///      only the set bits of `mask`; a per-token read that reverts or answers an unusable word skips that token,
    ///      one that is starved reverts. Extracted from `_instancePositions` to keep its frame under the via_ir
    ///      stack limit.
    function _appendCollateral(
        address ca,
        address cm,
        uint256 mask,
        address assetFilter,
        INAVCalculator.PositionBalance[] memory temp,
        uint256 n
    ) private view returns (uint256) {
        while (mask != 0) {
            uint256 bit = mask & (~mask + 1); // lowest set bit
            mask ^= bit;

            (bool tokenOk, address token) = _tokenByMask(cm, bit);
            if (!tokenOk || token == address(0)) continue;
            if (assetFilter != address(0) && assetFilter != token) continue;

            (INAVCalculator.Asset memory info, bool found) = _getAssetInfo(token);
            if (!found) continue;

            (bool balOk, uint256 bal) = _probeWord(token, abi.encodeCall(IERC20.balanceOf, (ca)));
            if (!balOk || bal == 0) continue;

            temp[n++] = _leg(info, bal, false, abi.encode(ca), PositionKind.Collateral);
        }
        return n;
    }

    /// @notice True iff a non-zero debt on `cm` can actually be emitted as a leg: its `underlying()` is readable
    ///         and that asset is registered on the NAV. Also returns that asset, which {_appendBorrow} emits the
    ///         debt in.
    /// @dev Deliberately ignores `assetFilter`, unlike {_appendBorrow}, and the asymmetry is the point — the
    ///      two cases look alike and differ in kind:
    ///
    ///        - **Unreadable or unregistered `underlying()`** — nobody can price that debt, on any path, so
    ///          emitting the collateral basket alone states a figure no consumer is able to offset. Dropping the
    ///          whole credit account is the safe direction, and that is what this gate produces.
    ///        - **Excluded by `assetFilter`** ({_appendBorrow}) — the debt is perfectly priceable and merely
    ///          outside the caller's query. A per-asset read is a PROJECTION, not a sub-portfolio valuation: ask
    ///          for asset X and you get the legs denominated in X. Omitting the Borrowed leg there is the
    ///          requested answer, not a failure to report.
    ///
    ///      Scope, so this is not mistaken for a live NAV hazard: no NAV figure is ever computed with a filter.
    ///      `getAccountNav`, `getAccountNavForAdapters` and `getAccountNavVerbose` take no filter and reach
    ///      `PriceFeedLib.computeNav` with `address(0)`. The only non-zero-filter entrypoints are
    ///      `NAVCalculator.getAccountPositionsForAsset` / `…ForAssetVerbose`, which return `Position[]`. The
    ///      residual risk is a CONSUMER summing a filtered position list as if it were a net position — a
    ///      contract stated on those entrypoints, not something this adapter fixes by hiding a requested leg.
    function _debtReportable(address cm) private view returns (bool reportable, INAVCalculator.Asset memory debtAsset) {
        (bool ok, address underlying) = _underlyingOf(cm);
        if (!ok) return (false, debtAsset);
        (debtAsset, reportable) = _getAssetInfo(underlying);
    }

    /// @dev Appends the single `Borrowed` leg (the total owed in the pool's underlying) if `debt > 0` and it
    ///      matches `assetFilter`, if set. `debtAsset` is the registered underlying {_debtReportable} resolved —
    ///      not re-read here, which is what keeps the debt from being dropped while the collateral stays.
    ///      Extracted to relieve stack.
    function _appendBorrow(
        address ca,
        INAVCalculator.Asset memory debtAsset,
        uint256 debt,
        address assetFilter,
        INAVCalculator.PositionBalance[] memory temp,
        uint256 n
    ) private view returns (uint256) {
        if (debt == 0) return n;
        if (assetFilter != address(0) && assetFilter != debtAsset.asset) return n;
        temp[n++] = _leg(debtAsset, debt, true, abi.encode(ca), PositionKind.Borrowed);
        return n;
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev The credit account's assets: the pool underlying (debt) + currently-enabled collateral tokens. Used by the
    ///      non-NAV `underlyingAssetsSupported` view; returns an empty array if the credit manager can't be resolved
    ///      or the pool `underlying()` read fails. Shares the position path's readers, so a starved read reverts
    ///      here too. That is loud only to a direct caller: `NAVRegistryLib.getAdaptersForAsset` catches the revert
    ///      and skips the whole adapter.
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        address ca = _toAddress(instance);
        address cm = _creditManagerOf(ca);
        if (cm == address(0)) return new address[](0);

        (bool ok, address underlying) = _underlyingOf(cm);
        if (!ok) return new address[](0);

        (uint256 mask,) = _accountInfo(cm, ca);
        assets = new address[](1 + _popcount(mask));
        assets[0] = underlying;
        uint256 k = 1;
        while (mask != 0) {
            uint256 bit = mask & (~mask + 1);
            mask ^= bit;
            (bool tokenOk, address t) = _tokenByMask(cm, bit);
            if (tokenOk) assets[k++] = t;
        }
        if (k < assets.length) {
            address[] memory trimmed = new address[](k);
            for (uint256 i = 0; i < k; i++) {
                trimmed[i] = assets[i];
            }
            assets = trimmed;
        }
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Returns `["Credit Account", <leaf>]` where the leaf is the credit manager's `name()` (e.g.
    ///      "Trade WETH Tier 1"). If `name()` is missing/empty, falls back to the underlying asset symbol
    ///      (e.g. "USDC") via `underlying()` — the same accessor the position read uses. Leaf is "" (→ just
    ///      `["Credit Account"]`) only if both are unreadable. Returns an empty array for a malformed positionId (see {_pidAddress}).
    ///
    ///      **All THREE reads** go through the shared hardened readers rather than `try`/`catch`. `_creditManagerOf`
    ///      guards the *credit account's* codesize but returns whatever `creditManager()` answered, so `cm` itself may
    ///      be code-less — a high-level call to it reverts via `extcodesize` in this frame, past any `catch`. And a
    ///      `cm` that answers any of these selectors successfully but with undecodable returndata reverts in this
    ///      frame too. All of it would take down a display-only view; see {LabelLib} and {StaticCallLib}.
    ///
    ///      The tier-2 `symbol()` hop matters as much as the first two, and is easy to overlook: the chain is only as
    ///      fail-open as its last link, and `u` is *manager-chosen* (see the inline note below). Hardening `name()`
    ///      and `underlying()` while leaving the symbol read on `try`/`catch` would have left the whole function
    ///      revert-able and gas-unbounded through a one-line gap.
    ///
    ///      Note the deliberate asymmetry inside this file: `underlying()` is read through the capped
    ///      {StaticCallLib.safeAddr} here, but through the frame-metered {_underlyingOf} on the NAV path. A label
    ///      must never revert, so it absorbs starvation behind a fixed cap; a NAV-path read must never absorb it,
    ///      so it forwards a share of the frame and reverts when starved.
    function positionLabels(bytes calldata pid) external view override returns (string[] memory) {
        (address ca, bool ok) = _pidAddress(pid);
        if (!ok) return new string[](0);
        address cm = _creditManagerOf(ca);
        if (cm == address(0)) return _labels("Credit Account", "");

        string memory leaf = LabelLib.readString(cm, ICreditManagerV3.name.selector, "");

        if (bytes(leaf).length == 0) {
            (, address u) = StaticCallLib.safeAddr(cm, abi.encodeWithSelector(ICreditManagerV3.underlying.selector));
            // `u` is whatever the (already untrusted) credit manager returned from `underlying()`, and `safeAddr`
            // masks that word rather than rejecting it — so this hop's target is fully manager-chosen and must be
            // read just as defensively as the two above. `LabelLib.symbol` is exactly that: PR #165 replaced its
            // `try`/`catch` with the same capped raw staticcall and head validation this file used to hand-roll,
            // which is why the local copy is gone.
            if (u != address(0)) leaf = LabelLib.symbol(u, "");
        }
        return _labels("Credit Account", leaf);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.GEARBOX;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.GEARBOX_V3;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.GEARBOX_V3_CREDIT_ACCOUNTS;
    }

    //
    // Internal — Gearbox reads. A revert or unusable reply fails open (a non-Gearbox/stale instance degrades to
    // empty); a starved read reverts {CreditAccountReadGasExhausted}.
    //

    /// @dev Resolves the CreditManager that owns a credit account; `address(0)` if `ca` does not answer with one
    ///      clean address word — not a Gearbox credit account, or not a well-behaved contract at all.
    /// @dev Read through {StaticCallLib.safeAddrStrict} rather than `try ICreditAccountV3(ca).creditManager()`.
    ///      `ca` is caller-supplied — `positionLabels` accepts any clean address word by design — and the typed
    ///      form fails open for only ONE of the three ways that read can go wrong:
    ///        - code-less `ca`: the compiler's `extcodesize` check reverts BEFORE the call, outside `catch`. The
    ///          `ca.code.length` guard this replaces existed for exactly that, and is now redundant.
    ///        - the call reverts: `catch` handles it. This was the only covered case.
    ///        - the call SUCCEEDS with returndata that will not decode as an address — zero bytes, a short reply,
    ///          or a full word with dirty upper 96 bits. The decode is emitted after the call, so its revert is
    ///          outside `catch` too. The mundane instance is any ordinary contract with a no-op
    ///          `fallback() external {}` — a plain receiver or a default-fallback proxy — which succeeds and
    ///          returns nothing. That reverted this display-only view.
    ///      The STRICT form is deliberate: masking a dirty word could name a real CreditManager, and `address(0)`
    ///      here is a MEANINGFUL sentinel the callers branch on (drop the account / collapse the label), so
    ///      inventing an address from garbage would change the answer rather than lose it. The probe is also gas-
    ///      bounded, which the typed call was not.
    /// @dev The fixed {StaticCallLib.PROBE_GAS} cap is the one NAV-path read here that is not frame-metered, and it
    ///      does not reopen the silent drop. A real credit account answers `creditManager()` from an immutable for
    ///      a few thousand gas, so it starves only in an instance frame too small for anything after it to finish;
    ///      a contract that needs more than the cap answers "not a credit account" identically at every gas
    ///      limit — a property of the instance, not of the reader's budget. The cap also has to stay for
    ///      {positionLabels}, which must never revert.
    function _creditManagerOf(address ca) private view returns (address cm) {
        (, cm,) = StaticCallLib.safeAddrStrict(ca, abi.encodeWithSelector(ICreditAccountV3.creditManager.selector));
    }

    /// @dev Reads `(enabledTokensMask, borrower)` from the manager's `creditAccountInfo`. `(0, address(0))` on revert
    ///      — a zero borrower fails the ownership check in the caller, so the account is dropped. Reverts when
    ///      starved (see {_revertIfStarved}).
    function _accountInfo(address cm, address ca) private view returns (uint256 enabledTokensMask, address borrower) {
        uint256 available = gasleft();
        try ICreditManagerV3(cm).creditAccountInfo{gas: GasStipendLib.stipendFrom(available)}(ca) returns (
            uint256, uint256, uint128, uint128, uint256 mask, uint16, uint64, address b
        ) {
            enabledTokensMask = mask;
            borrower = b;
        } catch {
            _revertIfStarved(cm, available);
            return (0, address(0));
        }
    }

    /// @dev Total debt owed (principal + accrued interest + accrued fees) in the pool underlying, via
    ///      `calcDebtAndCollateral(ca, DEBT_ONLY)` (no price reads, so it does not need the oracle). Returns
    ///      `ok = false` on revert so the caller drops the whole credit account rather than reporting collateral with
    ///      no offsetting debt. Reverts when starved: the one read here costly enough (it walks the account's quotas)
    ///      to starve in practice, and reading that as "no account" would erase a net-debt account's negative equity.
    function _debtOf(address cm, address ca) private view returns (bool ok, uint256 debt) {
        uint256 available = gasleft();
        try ICreditManagerV3(cm).calcDebtAndCollateral{gas: GasStipendLib.stipendFrom(available)}(
            ca, CollateralCalcTask.DEBT_ONLY
        ) returns (
            CollateralDebtData memory cdd
        ) {
            return (true, cdd.debt + cdd.accruedInterest + cdd.accruedFees);
        } catch {
            _revertIfStarved(cm, available);
            return (false, 0);
        }
    }

    /// @dev The pool underlying; `ok = false` when it cannot be read as one clean address word.
    function _underlyingOf(address cm) private view returns (bool ok, address underlying) {
        return _probeAddress(cm, abi.encodeCall(ICreditManagerV3.underlying, ()));
    }

    /// @dev The collateral token at single-bit `bit`; `ok = false` when it cannot be read as one clean address word.
    function _tokenByMask(address cm, uint256 bit) private view returns (bool ok, address token) {
        return _probeAddress(cm, abi.encodeCall(ICreditManagerV3.getTokenByMask, (bit)));
    }

    /// @dev {_probeWord}, accepting the word only as a clean address. A word with bits above 160 is not an address,
    ///      and masking it could name a real token, so it is treated exactly as a revert would be.
    function _probeAddress(address target, bytes memory data) private view returns (bool ok, address a) {
        (bool hasWord, uint256 word) = _probeWord(target, data);
        if (!hasWord || word >> 160 != 0) return (false, address(0));
        return (true, address(uint160(word)));
    }

    /// @dev One-word NAV-path read through {StaticCallLib.probeWordMetered}: `ok = false` on a revert or a short
    ///      reply (the caller's fail-open answer), revert {CreditAccountReadGasExhausted} when starved.
    function _probeWord(address target, bytes memory data) private view returns (bool ok, uint256 word) {
        bool starved;
        uint256 budget;
        uint256 consumed;
        (, ok, word, starved, budget, consumed) = StaticCallLib.probeWordMetered(target, data);
        if (starved) revert CreditAccountReadGasExhausted(target, budget, consumed);
    }

    /// @dev The catch-arm half of a multi-word typed read forwarded `GasStipendLib.stipendFrom(available)`:
    ///      reverts if the failed call consumed essentially the whole frame. Classified against `available`, never
    ///      the forwarded stipend, so it cannot fire below the fan-out's own threshold — see
    ///      `StaticCallLib.probeWordMetered` for the band a stipend-relative test opens. No behaviour test can tell
    ///      the two operands apart at its two call sites: the genuine-revert answer of `creditAccountInfo` and
    ///      `calcDebtAndCollateral` (drop the whole account) is exactly what the fan-out's benign catch produces, so
    ///      the operand rests on this reasoning and the shared {GasStipendLib} rule, not on a test.
    function _revertIfStarved(address target, uint256 available) private view {
        uint256 consumed = available - gasleft();
        if (GasStipendLib.exhausted(available, consumed)) {
            revert CreditAccountReadGasExhausted(target, available, consumed);
        }
    }

    //
    // Internal — fail-open label reads (display-only; must never revert)
    //

    /// @dev Population count (number of set bits) of `x`, via Kernighan's algorithm. Used to size the per-account leg
    ///      buffer to the enabled-token count.
    function _popcount(uint256 x) private pure returns (uint256 c) {
        while (x != 0) {
            x &= x - 1;
            ++c;
        }
    }
}

/// @notice Minimal interface for a Gearbox V3 credit account (the isolated per-position contract).
interface ICreditAccountV3 {
    /// @notice The CreditManager that opened and manages this credit account.
    function creditManager() external view returns (address);
}

/// @notice Gearbox V3 `CollateralCalcTask` — selects how much of a credit account's collateral/debt is computed.
///         `DEBT_ONLY` returns the debt side (debt + accrued interest + fees) without pricing collateral.
enum CollateralCalcTask {
    GENERIC_PARAMS,
    DEBT_ONLY,
    FULL_COLLATERAL_CHECK_LAZY,
    DEBT_COLLATERAL,
    DEBT_COLLATERAL_SAFE_PRICES
}

/// @notice Gearbox V3 `CollateralDebtData` (exact field order — `calcDebtAndCollateral`'s ABI-decoded return).
struct CollateralDebtData {
    uint256 debt;
    uint256 cumulativeIndexNow;
    uint256 cumulativeIndexLastUpdate;
    uint128 cumulativeQuotaInterest;
    uint256 accruedInterest;
    uint256 accruedFees;
    uint256 totalDebtUSD;
    uint256 totalValue;
    uint256 totalValueUSD;
    uint256 twvUSD;
    uint256 enabledTokensMask;
    uint256 quotedTokensMask;
    address[] quotedTokens;
    address _poolQuotaKeeper;
}

/// @notice Minimal interface for a Gearbox V3 CreditManager (the borrow-side reads this adapter needs).
interface ICreditManagerV3 {
    /// @notice Per-credit-account record. Returns, in order: debt, cumulativeIndexLastUpdate, cumulativeQuotaInterest,
    ///         quotaFees, enabledTokensMask, flags, lastDebtUpdate, borrower.
    function creditAccountInfo(address creditAccount)
        external
        view
        returns (
            uint256 debt,
            uint256 cumulativeIndexLastUpdate,
            uint128 cumulativeQuotaInterest,
            uint128 quotaFees,
            uint256 enabledTokensMask,
            uint16 flags,
            uint64 lastDebtUpdate,
            address borrower
        );

    /// @notice The pool's underlying asset — the token debt is denominated in.
    function underlying() external view returns (address);

    /// @notice The collateral token at a given single-bit token mask.
    function getTokenByMask(uint256 tokenMask) external view returns (address token);

    /// @notice Computes a credit account's debt/collateral data for the given task.
    function calcDebtAndCollateral(address creditAccount, CollateralCalcTask task)
        external
        view
        returns (CollateralDebtData memory cdd);

    /// @notice Human-readable credit manager name (e.g. "Gearbox USDC v3").
    function name() external view returns (string memory);
}
