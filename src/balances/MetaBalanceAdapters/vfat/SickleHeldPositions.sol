// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MetaBalanceAdapter} from "src/balances/MetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {HolderFilingConsent} from "./HolderFilingConsent.sol";
import {ISickleFactory} from "./ISickleFactory.sol";
import {SickleLib} from "./SickleLib.sol";

/// @title SickleHeldPositions
/// @author KPK
/// @notice Meta-adapter mixin for protocols whose positions are held by the account's vfat **Sickle** rather than by
///         the account itself: it answers each instance for the account AND for that account's Sickle, and
///         concatenates the two.
///
/// @dev **WHY THIS EXISTS.** A vfat deposit moves the portfolio's tokens out of the Safe into the Safe's Sickle — a
///      per-owner proxy the factory deploys — and the Sickle is what ends up owning the LP position. NAVCalculator is
///      strictly account-scoped (`getAccountNav(account, quote)`; there is no sub-account aggregation anywhere in its
///      surface), so an adapter that only inspected `account` reports **zero** for a fully deployed portfolio. That is
///      not a theoretical hole: on chain 4663 the whole working book of three live vaults sits behind a Sickle.
///
/// @dev **WHY RESOLUTION IS SAFE HERE, AND WHAT IT IS CHECKED AGAINST.** This is the first adapter family in this repo
///      that reports positions held by an address other than the queried account, so the admission rule is explicit:
///      an address is admitted as a second holder only if **both** immutable vfat contracts agree, in **both**
///      directions — `SICKLE_FACTORY.sickles(account) == sickle` **and** `ISickle(sickle).owner() == account`. The
///      forward map alone would make the factory a single point of authority over what an account appears to own; the
///      reverse attestation alone would admit any contract that returns the right address. Nothing a third party can
///      do — deploying a Sickle, transferring an NFT into one, calling anything on either contract — satisfies both
///      for an account that does not own that Sickle. This mirrors `GearboxV3CreditAccountsMetaBalanceAdapter`, which
///      admits a factory-created Credit Account only after checking `creditAccountInfo(ca).borrower == account`; the
///      difference is that vfat publishes the forward map too, so the check runs both ways. See
///      [ADR 0026](../../../../docs/decisions/0026-sickle-held-positions.md).
///
/// @dev **FAIL-OPEN, DELIBERATELY, AND ONLY HERE.** Every read in {sickleOf} is a bounded `StaticCallLib` probe
///      ({SickleLib}), and any failure — no Sickle, a factory that does not answer, an owner mismatch — resolves to
///      "this account has no second holder", never to a revert. The direction is the family's: an unresolvable
///      Sickle **under-reports** the account. Reverting instead would be strictly worse, because {sickleOf} runs
///      inside every instance's frame: {MetaBalanceAdapter}'s per-instance `catch` would drop each instance's legs
///      for BOTH holders, the account's own positions included.
///
/// @dev **ISOLATION IS THE BASE'S, UNCHANGED.** Both holder reads happen inside ONE `_instancePositions` frame, so
///      {MetaBalanceAdapter}'s per-instance `try`/`catch` and its {GasStipendLib} exhaustion classification apply to
///      the pair exactly as they do to every single-holder adapter: a reverting instance costs that instance's legs
///      for both holders and nothing else, and an instance that runs out of gas still reverts
///      `InstanceGasExhausted` rather than returning a short answer.
///
/// @dev **ONE BUDGET PER INSTANCE, SHARED BY BOTH HOLDERS.** Each instance walks at most {INSTANCE_BUDGET} entries in
///      total, so the gas of one instance is bounded no matter how the entries are split between the holders. The
///      Sickle is walked first because it is where a deployed portfolio's positions sit; the account gets what is
///      left. A hook that reports walking more than it was given reverts {InstanceBudgetOverrun}, which drops the
///      instance rather than letting the bound silently stop holding.
///
/// @dev **COST.** Two extra staticcalls per instance (the pair is re-resolved per instance because a `view` adapter
///      has nowhere to cache it). Both hit the same two addresses for the whole fan-out, so only the first instance
///      pays cold-account pricing.
abstract contract SickleHeldPositions is MetaBalanceAdapter {
    /// @notice Most entries one instance walks, summed over the Sickle and the account.
    uint256 public constant INSTANCE_BUDGET = 64;

    /// @notice The discovery-index generation this family reads ({HolderFilingConsent.INDEX_VERSION}).
    uint256 public constant SUPPORTED_INDEX_VERSION = 2;

    /// @notice vfat's `SickleFactory` — the forward `owner → sickle` map. Immutable, per chain.
    ISickleFactory public immutable SICKLE_FACTORY;

    /// @notice A {_holderPositions} implementation reported walking more entries than its budget allowed.
    error InstanceBudgetOverrun(address holder, uint256 walked, uint256 budget);
    /// @notice The index is not of the generation this adapter reads.
    error UnsupportedIndexVersion(uint256 version);
    /// @notice The index resolves Sickle owners through a different factory than this adapter admits Sickles by.
    error IndexSickleFactoryMismatch(address indexSickleFactory, address sickleFactory);

    /// @param sickleFactory_ vfat SickleFactory for this chain. Must be a contract.
    constructor(address sickleFactory_) {
        AddressCheckLib.requireContract(sickleFactory_, "SickleFactory");
        SICKLE_FACTORY = ISickleFactory(sickleFactory_);
    }

    /// @notice The Sickle whose positions count as `account`'s, or `address(0)` when there is none to admit.
    /// @dev Admits only on agreement in both directions (see the contract-level `@dev` and
    ///      {SickleLib.sickleOf}). Nothing in this function reverts.
    function sickleOf(address account) public view returns (address) {
        return SickleLib.sickleOf(SICKLE_FACTORY, account);
    }

    /// @dev Called by each adapter's constructor on its index. An index of another generation has buckets this adapter
    ///      cannot read; one whose consent rule resolves Sickle owners through another factory refuses every filing
    ///      the Safe makes for its Sickle, so every Sickle-held position stays unfiled and unvalued. Both are deploy
    ///      mistakes on an immutable contract, refused here rather than left to the deploy script alone.
    function _requireIndexBinding(address index) internal view {
        uint256 version = HolderFilingConsent(index).INDEX_VERSION();
        if (version != SUPPORTED_INDEX_VERSION) revert UnsupportedIndexVersion(version);
        address indexFactory = address(HolderFilingConsent(index).SICKLE_FACTORY());
        if (indexFactory != address(SICKLE_FACTORY)) {
            revert IndexSickleFactoryMismatch(indexFactory, address(SICKLE_FACTORY));
        }
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev The rows of {_walkInstance}. `virtual` so a concrete adapter can still specialise, though none needs to.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        virtual
        override
        returns (INAVCalculator.PositionBalance[] memory rows)
    {
        (rows,) = _walkInstance(account, instance, assetFilter);
    }

    /// @notice Reads one instance for the account's admitted Sickle and for the account, under one shared budget.
    /// @dev The Sickle is walked first with the full {INSTANCE_BUDGET}; the account gets the remainder and is not
    ///      read at all when nothing is left. Rows come back account first, then Sickle, the order consumers have
    ///      always seen.
    /// @return rows The account's rows followed by the Sickle's.
    /// @return valued Positions, over both holders, that passed every valuation gate.
    function _walkInstance(address account, bytes32 instance, address assetFilter)
        internal
        view
        returns (INAVCalculator.PositionBalance[] memory rows, uint256 valued)
    {
        uint256 remaining = INSTANCE_BUDGET;
        INAVCalculator.PositionBalance[] memory held;
        address sickle = sickleOf(account);
        if (sickle != address(0)) {
            uint256 walked;
            (held, walked, valued) = _holderPositions(sickle, instance, assetFilter, remaining);
            if (walked > remaining) revert InstanceBudgetOverrun(sickle, walked, remaining);
            remaining -= walked;
        }

        INAVCalculator.PositionBalance[] memory own;
        if (remaining != 0) {
            uint256 walkedOwn;
            uint256 valuedOwn;
            (own, walkedOwn, valuedOwn) = _holderPositions(account, instance, assetFilter, remaining);
            if (walkedOwn > remaining) revert InstanceBudgetOverrun(account, walkedOwn, remaining);
            valued += valuedOwn;
        }

        if (held.length == 0) return (own, valued);
        if (own.length == 0) return (held, valued);

        rows = new INAVCalculator.PositionBalance[](own.length + held.length);
        for (uint256 i; i < own.length; ++i) {
            rows[i] = own[i];
        }
        for (uint256 i; i < held.length; ++i) {
            rows[own.length + i] = held[i];
        }
    }

    /// @notice One holder, one instance: the per-venue read this mixin calls once per holder.
    /// @dev Implementations receive a HOLDER, not the queried account, and must not re-resolve anything from it.
    /// @param budget Most entries this call may walk.
    /// @return rows The holder's legs in this instance.
    /// @return walked Entries actually walked; MUST be `<= budget`.
    /// @return valued Positions that passed every valuation gate (counted even when all their legs are zero).
    function _holderPositions(address holder, bytes32 instance, address assetFilter, uint256 budget)
        internal
        view
        virtual
        returns (INAVCalculator.PositionBalance[] memory rows, uint256 walked, uint256 valued);
}
