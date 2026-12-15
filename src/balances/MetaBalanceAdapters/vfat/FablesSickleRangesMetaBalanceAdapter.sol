// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

import {MetaBalanceAdapter} from "src/balances/MetaBalanceAdapter.sol";
import {SickleHeldPositions} from "src/balances/MetaBalanceAdapters/vfat/SickleHeldPositions.sol";
import {LabelLib} from "src/balances/LabelLib.sol";
import {IPoolKeyRegistry} from "src/balances/MetaBalanceAdapters/uniswap/v4/IPoolKeyRegistry.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {IExtsload, PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {V4StateLibrary} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4StateLibrary.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";
import {LiquidityAmounts} from "src/balances/MetaBalanceAdapters/uniswap/lib/LiquidityAmounts.sol";
import {FixedPoint128} from "src/balances/MetaBalanceAdapters/uniswap/lib/FixedPoint128.sol";
import {
    IFablesHook,
    FablesRangeState,
    FablesUserPosition
} from "src/balances/MetaBalanceAdapters/fables/IFablesHook.sol";
import {FablesRangeIndex} from "src/balances/MetaBalanceAdapters/fables/FablesRangeIndex.sol";
import {FablesLiveness} from "src/balances/MetaBalanceAdapters/fables/FablesLiveness.sol";

/// @title Fables Sickle Ranges Meta Balance Adapter
/// @author KPK
/// @notice Reports an account's Fables hook ranges — including the ones held through its vfat **Sickle** — one
///         NAV instance per Uniswap V4 pool id. Each range contributes up to six legs: the unstaked principal
///         (`Supplied`) and the staked principal (`Staking`), both split across the pool's two currencies, and
///         the claimable fees (`Fees`). The governed pool set lives on NAVCalculator
///         (`addMetaInstances`/`removeMetaInstances`, MANAGER-gated); the PoolManager singleton and the
///         discovery index are pinned in the constructor.
///
/// @dev **WHY FABLES IS ITS OWN BRAND AND NOT A UNISWAP V4 SUB-ID.** `ProtocolIds.FABLES` is not a courtesy
///      slug. The account holds an ERC-6909 share in a range the HOOK owns, never a Uniswap position, and the
///      fee split, the claim fee and the staking behaviour are the hook's own. Filing these rows under
///      `ProtocolIds.UNISWAP` would make a portfolio view claim Uniswap liquidity the account cannot touch.
///      So brand, id and sub-id all collapse to `FABLES` — see the constant's own note in `ProtocolIds.sol`.
///
/// @dev **WHY A SEPARATE ADAPTER FROM THE UNISWAP V4 ONE.** These adapters are immutable and are swapped by
///      governance as a unit. Teaching the Uniswap V4 adapter a second venue would mean replacing the
///      contract that values an entire book in order to add a venue that book may not yet hold. Separate
///      contract, separate `protocolId`, separate governed instance set.
///
/// @dev **ONE INSTANCE PER POOL, NAMESPACED; THE POSITION ID IS THE RAW POOL ID.** A per-range instance would put
///      every re-centre behind the MANAGER-gated `addMetaInstances` and make the NAV go quiet exactly when the book
///      moves; a pool id is stable across every re-centre, so the governed set is written once. The instance is
///      `keccak256(abi.encode(ProtocolIds.FABLES, poolId))` ({instanceOf}) rather than the raw pool id because
///      NAVCalculator lets only one adapter claim a coordinate, and the Uniswap V4 adapter governs raw pool ids: a
///      Fables pool's hook does not block direct PositionManager liquidity, so both adapters can legitimately govern
///      the same pool. Identity is unchanged by the namespacing: positionId = `abi.encode(bytes32 poolId)` and the
///      hook's rangeId rides in the ephemeral `positionInstanceId` as `bytes32(rangeId)`.
///
/// @dev **A SHARE IS A UNIT OF LIQUIDITY.** `deposit` mints `liquidity` ERC-6909 shares and applies exactly
///      that much liquidity to the hook's own V4 position; `withdraw` burns and removes the same. There is no
///      share price and no dilution, so `balanceOf(holder, rangeId)` feeds `LiquidityAmounts` unscaled.
///      MEASURED, not read off the source: 1,915 live ranges across all seven deployed hooks, zero mismatches
///      against PoolManager's own position storage, chain 4663 block 71,453,253, 24 Sep 2026.
///
/// @dev **THE HOOK IS THE V4 POSITION OWNER, WITH SALT ZERO.** The hook's `LedgerLib._onModify` calls
///      `poolManager.modifyLiquidity(..., salt: bytes32(0))` from inside the hook's own unlock callback and is
///      an inlined internal library, so `address(this)` is the hook throughout. The V4 position key is
///      therefore `keccak256(hook, tickLower, tickUpper, bytes32(0))` — the same {V4StateLibrary.snapshot} the
///      Uniswap V4 adapter uses, with two arguments changed.
///
/// @dev **STAKED SHARES ARE PRINCIPAL AND ARE NOT FEE-BEARING.** Staking routes a share's ENTIRE fee accrual
///      to the Fables distributor and pays an offchain emission claim instead. The principal stays fully
///      withdrawable — `withdraw` auto-unstakes — so it IS valued, as `PositionKind.Staking` per that enum's
///      own rule that the kind reflects the outermost action family. Its fee accrual is NOT valued, because
///      booking it would record revenue the fund can never receive. "Count staked and unstaked balances alike"
///      is therefore right for principal and wrong for fees, and this contract splits the two.
///
///      MEASURED 24 Sep 2026, and deliberately NOT a reason to drop the staking path: zero `Staked` events
///      over 3,000,000 blocks on all seven hooks, with `totalStaked == 0` on all 1,915 ranges. Live code with
///      no users today is still live code; an adapter that omitted the branch would misvalue the first staker
///      silently, which is the failure mode this whole family is built to avoid.
///
/// @dev **FEES ARE ALREADY NET, TWICE OVER — A DELIBERATE DIVERGENCE FROM THE UNISWAP V4 ADAPTER.** Both the
///      staked cut and the claim fee are taken at ACCRUAL, in the hook's `LedgerLib._split`, at the rate in
///      force while the fees were earned; `claimFees` takes nothing further. So `UserPosition.owed0/owed1`
///      must be discounted by NOTHING — doing it again would under-report — while the not-yet-synced backlog
///      must have BOTH cuts applied, because they have not happened to it yet. {_backlog} is that arithmetic,
///      mirroring `_split` term for term, residual carry included. The Uniswap V4 adapter subtracts nothing at
///      all (V4's protocol fee is a surcharge on swap input, so LP fee growth is already net there too). The
///      two adapters therefore look inconsistent and are not; this paragraph exists so nobody deletes the
///      subtraction here or adds one there.
///
/// @dev **NEVER REVERTING ON A BAD READ.** `PriceFeedLib._getAdapterPositions` reads an adapter revert as
///      "nothing to report", so a reverting adapter prices every position it holds for the account at ZERO.
///      Every read here that could fail is either behind {MetaBalanceAdapter}'s per-instance isolation or
///      absorbed locally, and every arithmetic guard resolves to "report less", never to a revert. The deliberate
///      reverts are the base's `INAVCalculator.InstanceGasExhausted` and {ClaimFeeReadGasExhausted}, both for a
///      read that ran out of gas rather than answered.
///
/// @dev **NATIVE ETHER.** A Fables pool can be a NATIVE ether pool: the hook's ETH ramp overrides the ledger's
///      native refusal and the recovered PoolKey then has `currency0 == address(0)`. The NAV cannot hold the
///      raw zero address — it represents native ether by the ERC-7528 sentinel {NATIVE_ADDRESS} — and
///      `PriceFeedLib` DROPS an unpriceable leg silently rather than reverting, so an unmapped zero would make
///      the whole ETH side of a position vanish with no stale flag and no error. MEASURED on the Uniswap V4
///      sibling, 14 Sep 2026: exactly that bug dropped the ETH principal and ETH fee legs of a live position
///      from an account read that otherwise looked healthy. Every currency is mapped through {_asNavAsset} when
///      it is read; the registry keeps the RAW key, so {poolKeyOf} still hashes to the pool id.
///
/// @dev **A HOOK IS ONLY EVER CALLED IF A GOVERNED POOL NAMES IT.** Per instance, the only hook called is
///      `key.hooks` of that instance's registered PoolKey ({poolKeyOf}), and the only ranges walked are the holder's
///      {FablesRangeIndex} bucket for that pool id. A preimage cannot be forged, so neither can be steered by a
///      caller; an instance whose PoolKey has not been registered values NOTHING and shows in {coverage} as
///      `unkeyed`. Bucket writes need the holder's consent, so a third party cannot put entries ahead of the real
///      ranges in the bounded walk (ADR 0027).
///
/// @dev **A PAUSE LOCKS THE FEES, NOT THE PRINCIPAL.** `withdraw` and `unstake` carry no pause check, while
///      `claimFees` does, so while the hook reads `paused()` or `pausedFor(poolId)` as a clean `true` the Fees legs
///      carry `isLocked = true` and the principal legs do not. Both reads are fail-open probes, because
///      `pausedFor` exists on only some hooks; amounts are never haircut.
///
/// @dev **BOTH POOL CURRENCIES MUST BE REGISTERED** in NAVCalculator or the whole instance is dropped — NAV
///      values an LP from the sum of its two legs, so a half-priced LP would silently understate it. This is
///      the same rule `UniswapV3PoolsMetaBalanceAdapter` applies. `assetFilter` only gates which of the legs
///      are emitted. (The chain-4663 original had no registry gate at all; it is added here because upstream's
///      `PriceFeedLib` is the thing that would otherwise drop half an LP.)
///
/// @dev Valuation is instantaneous on-chain amounts (docs/decisions/0017-lp-valuation-instantaneous-amounts.md):
///      the principal split comes from the pool's live `sqrtPriceX96`, read out of PoolManager storage via
///      `extsload`. Holder resolution and the shared per-instance walk budget are {SickleHeldPositions}' (ADR 0026).
///      Licensing: links the GPL-2.0-or-later Uniswap math (TickMath, LiquidityAmounts, FixedPoint128) —
///      combined work is GPL-2.0-or-later (docs/decisions/0008-uniswap-v3-math-libs-gpl-license.md).
contract FablesSickleRangesMetaBalanceAdapter is MetaBalanceAdapter, SickleHeldPositions, IPoolKeyRegistry {
    using V4StateLibrary for IExtsload;

    /// @notice ERC-7528 convention for ETH address representation — what the NAV registers native ether under.
    address public constant NATIVE_ADDRESS = address(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);

    /// @notice The Uniswap V4 PoolManager singleton holding every pool's state, read via `extsload`.
    /// @dev Immutable and NEVER read off the hook: a hook's `poolManager()` would be the subject nominating its own
    ///      auditor. This is the chain's PoolManager, fixed at construction.
    IExtsload public immutable POOL_MANAGER;

    /// @notice Consented holder → (pool id → rangeIds) discovery index.
    /// @dev Required, not an optimisation: ERC-6909 has no enumeration and no per-holder count, so a `view`
    ///      on the NAV hot path cannot derive a holder's ranges from chain state at all.
    FablesRangeIndex public immutable RANGE_INDEX;

    /// @dev instance → the pool's RAW PoolKey, learned from a self-validating preimage. Raw so that {poolKeyOf}
    ///      hands a successor a key that still hashes to the pool id; currencies are NAV-normalised on read.
    ///      `currency1 == address(0)` is the "no key registered" marker: Uniswap V4 requires `currency0 < currency1`,
    ///      so a real `currency1` is never zero. LOAD-BEARING: `key.hooks` is the only hook {_holderPositions} calls
    ///      for that instance.
    mapping(bytes32 instance => PoolKey) private _keys;

    /// @notice The hook has no preimage for this range, so its PoolKey cannot be learned.
    error UnknownRange(address hook, uint256 rangeId);
    /// @notice No PoolKey is registered for this instance, so it has no positionId to advertise.
    error UnregisteredInstance(bytes32 instance);
    /// @notice The claim-fee read ran out of gas rather than answered; its absence would change a NAV number.
    error ClaimFeeReadGasExhausted(address hook, uint256 rangeId, uint256 budget, uint256 consumed);

    event PoolKeyRegistered(bytes32 indexed instance, bytes32 indexed poolId, address currency0, address currency1);

    /// @param poolManager_   The Uniswap V4 PoolManager singleton for this chain. Must be a contract.
    /// @param rangeIndex_    The {FablesRangeIndex} this adapter discovers ranges through. Must be a contract.
    /// @param sickleFactory_ vfat SickleFactory for this chain. Must be a contract.
    /// @param navCalculator_ The NAVCalculator contract for asset-registry access. Must be a contract.
    constructor(address poolManager_, address rangeIndex_, address sickleFactory_, address navCalculator_)
        MetaBalanceAdapter(navCalculator_)
        SickleHeldPositions(sickleFactory_)
    {
        AddressCheckLib.requireContract(poolManager_, "PoolManager");
        AddressCheckLib.requireContract(rangeIndex_, "FablesRangeIndex");
        _requireIndexBinding(rangeIndex_);
        // The NFT indexes share the version and the factory; this Fables-only getter reverts on them (no fallback),
        // so an NFT index recorded under the Fables name cannot be pinned here.
        FablesRangeIndex(rangeIndex_).hookOf(bytes32(0));
        POOL_MANAGER = IExtsload(poolManager_);
        RANGE_INDEX = FablesRangeIndex(rangeIndex_);
    }

    //
    // Identity hooks
    //

    /// @notice Broadest brand grouping. Fables is its own brand, not a Uniswap one — see the contract docs.
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.FABLES;
    }

    /// @notice Ecosystem id. Fables is a single-product ecosystem, so this matches the brand and the sub-id.
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.FABLES;
    }

    /// @notice Per-product slug (selects the positionId decode schema: `abi.encode(bytes32 poolId)`).
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.FABLES;
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Adds {IPoolKeyRegistry}, which `SwapMetaAdapter` probes to seed a successor's keys.
    function supportsInterface(bytes4 interfaceId) public pure override returns (bool) {
        return interfaceId == type(IPoolKeyRegistry).interfaceId || super.supportsInterface(interfaceId);
    }

    //
    // Public surface
    //

    /// @notice The governed instance coordinate of a Uniswap V4 pool id.
    function instanceOf(bytes32 poolId) public pure returns (bytes32) {
        return keccak256(abi.encode(ProtocolIds.FABLES, poolId));
    }

    /// @notice How much of `account`'s filed Fables book this adapter values, over every governed instance and
    ///         both holders (the account and its admitted Sickle). Complete iff `valued == filedLive && unkeyed == 0`.
    ///
    /// @dev **THERE IS NO DENOMINATOR FROM CHAIN STATE.** ERC-6909 has no per-holder range count, so `filedLive` is
    ///      the index's own number: it says nothing about a range nobody filed. The completeness gate for that is
    ///      offchain: the fund chooses its own ticks, so every rangeId in an executed plan is known and must be filed.
    ///      What this DOES catch is everything between filing and valuation: an unregistered currency, the shared
    ///      {INSTANCE_BUDGET} cutting a bucket short, an unregistered PoolKey, a read that fails.
    ///
    ///      A VIEW that never reverts on one bad instance: an instance whose valuation reverts (a misbehaving hook,
    ///      {ClaimFeeReadGasExhausted}, `InstanceBudgetOverrun`) counts as zero in `valued`, exactly as the NAV read
    ///      drops it, while its filed entries still count in `filedLive`, so it shows as a gap rather than taking
    ///      the answer for every other instance down with it.
    ///
    /// @return valued Positions that passed every valuation gate ({instanceValued}, summed); an instance whose
    ///         valuation reverts counts as zero.
    /// @return filedLive Filed entries, over both holders' whole buckets, not proven empty (see {_liveCount}).
    /// @return unkeyed Governed instances with no registered PoolKey; each values nothing.
    function coverage(address account) external view returns (uint256 valued, uint256 filedLive, uint256 unkeyed) {
        bytes32[] memory instances = NAV_CALCULATOR.getMetaInstances(address(this));
        address sickle = sickleOf(account);
        for (uint256 i; i < instances.length; ++i) {
            PoolKey memory key = _keys[instances[i]];
            if (key.currency1 == address(0)) {
                ++unkeyed;
                continue;
            }
            // A fresh frame per instance keeps memory linear in the instance count, and an instance the valuation
            // drops (its frame reverts) counts as unvalued here exactly as it is there.
            try this.instanceValued(account, instances[i]) returns (uint256 v) {
                valued += v;
            } catch {}
            bytes32 poolId = keccak256(abi.encode(key));
            filedLive += _liveCount(account, key.hooks, poolId);
            if (sickle != address(0)) filedLive += _liveCount(sickle, key.hooks, poolId);
        }
    }

    /// @notice Positions, over the account and its Sickle, that one instance's valuation actually values.
    function instanceValued(address account, bytes32 instance) external view returns (uint256 valued) {
        (, valued) = _walkInstance(account, instance, address(0));
    }

    /// @inheritdoc IPoolKeyRegistry
    /// @dev **A PERMISSIONLESS WRITE ON AN OTHERWISE IMMUTABLE ADAPTER, AND WHY THAT IS NOT A SETTER.** It is a
    ///      SELF-VALIDATING preimage registry: a key is only ever stored under the instance its own hash maps to, and
    ///      a keccak256 preimage cannot be forged, so the write adds no authority to anyone — it makes a fact the
    ///      chain already fixed readable from here. Uniswap V4 pool ids are one-way, and both the hook to call and
    ///      `underlyingAssetsSupported()` need the key. Write-once: an instance already recorded is left as it is.
    function registerPoolKeys(PoolKey[] calldata keys) external {
        uint256 n = keys.length;
        for (uint256 i; i < n; ++i) {
            _record(keys[i]);
        }
    }

    /// @notice Same as {registerPoolKeys}, sourcing the keys from live ranges instead of from calldata.
    /// @dev Equally self-validating: the instance is derived from the RETURNED key, so a lying hook can only register
    ///      an instance no governance names, and one returning a REAL key records the real `key.hooks`, not itself.
    function learnPoolKeys(address hook, uint256[] calldata rangeIds) external {
        uint256 n = rangeIds.length;
        for (uint256 i; i < n; ++i) {
            (PoolKey memory key,,, bool set) = IFablesHook(hook).rangeKey(rangeIds[i]);
            if (!set) revert UnknownRange(hook, rangeIds[i]);
            _record(key);
        }
    }

    /// @inheritdoc IPoolKeyRegistry
    /// @dev The RAW key, `currency0 == address(0)` for a native pool, so `keccak256(abi.encode(key))` is the pool id.
    function poolKeyOf(bytes32 instance) external view returns (PoolKey memory key, bool registered) {
        key = _keys[instance];
        registered = key.currency1 != address(0);
    }

    //
    // Meta hooks
    //

    /// @inheritdoc SickleHeldPositions
    /// @dev Runs once per holder inside the base's per-instance isolation. Reads only this pool's bucket and only the
    ///      hook the registered PoolKey names, walking at most `budget` entries. Owner-only filing means the bucket
    ///      holds what the fund filed, and dead entries cost a walk slot until pruned or reclaimed.
    function _holderPositions(address holder, bytes32 instance, address assetFilter, uint256 budget)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory, uint256 walked, uint256 valued)
    {
        PoolKey memory key = _keys[instance];
        if (key.currency1 == address(0)) return (new INAVCalculator.PositionBalance[](0), 0, 0);

        address currency0 = _asNavAsset(key.currency0);
        // Fast path: a filter matching neither currency can only ever yield an empty result.
        if (assetFilter != address(0) && assetFilter != currency0 && assetFilter != key.currency1) {
            return (new INAVCalculator.PositionBalance[](0), 0, 0);
        }

        // Both currencies must be registered: valuing the LP split needs both oracle prices.
        RowCtx memory ctx;
        bool reg0;
        bool reg1;
        (ctx.asset0, reg0) = _getAssetInfo(currency0);
        (ctx.asset1, reg1) = _getAssetInfo(key.currency1);
        if (!reg0 || !reg1) return (new INAVCalculator.PositionBalance[](0), 0, 0);
        ctx.emit0 = assetFilter == address(0) || assetFilter == currency0;
        ctx.emit1 = assetFilter == address(0) || assetFilter == key.currency1;

        bytes32 poolId = keccak256(abi.encode(key));
        // Through the hook, so the emitted id is the advertised one by construction.
        ctx.positionId = _instancePositionId(instance);

        uint256[] memory ids = RANGE_INDEX.filedRanges(holder, poolId);
        walked = ids.length > budget ? budget : ids.length;
        if (walked == 0) return (new INAVCalculator.PositionBalance[](0), 0, 0);
        ctx.feesLocked = _feesLocked(key.hooks, poolId);

        // Six legs per range at most: unstaked principal x2, staked principal x2, fees x2.
        INAVCalculator.PositionBalance[] memory buf = new INAVCalculator.PositionBalance[](walked * 6);
        uint256 k;
        for (uint256 i; i < walked; ++i) {
            Legs memory legs = _legs(key.hooks, holder, poolId, ids[i]);
            if (!legs.matched) continue;
            ++valued;
            ctx.positionInstanceId = bytes32(ids[i]);
            k = _emitLegs(buf, k, legs, ctx);
        }

        INAVCalculator.PositionBalance[] memory out = new INAVCalculator.PositionBalance[](k);
        for (uint256 i; i < k; ++i) {
            out[i] = buf[i];
        }
        return (out, walked, valued);
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Only pools whose PoolKey preimage has been submitted can be named — Uniswap V4 pool ids are one-way.
    ///      Returning an empty list is explicitly sanctioned by `IBalanceAdapter`.
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        PoolKey storage key = _keys[instance];
        address currency1 = key.currency1;
        if (currency1 == address(0)) return new address[](0);
        assets = new address[](2);
        assets[0] = _asNavAsset(key.currency0);
        assets[1] = currency1;
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev The instance is a namespaced hash, so the pool id — the positionId's only word — comes from the
    ///      registered key. An unregistered instance reverts {UnregisteredInstance}; `positionIds()` isolates that
    ///      per instance and drops the shape, which is right, since such an instance emits no rows either.
    function _instancePositionId(bytes32 instance) internal view override returns (bytes memory) {
        PoolKey memory key = _keys[instance];
        if (key.currency1 == address(0)) revert UnregisteredInstance(instance);
        return abi.encode(keccak256(abi.encode(key)));
    }

    //
    // Display
    //

    /// @inheritdoc IPositionDescribable
    /// @dev `["AMM Liquidity Pool", "<sym0>/<sym1>"]` (e.g. `["AMM Liquidity Pool", "ETH/USDG"]`). The leaf
    ///      comes from the pool's registered PoolKey preimage, because a pool id on its own names nothing —
    ///      an instance with no registered key collapses to the single-segment `["AMM Liquidity Pool"]` via
    ///      {_labels}, and a malformed positionId yields an empty array via {_pidWord}. The fee tier is
    ///      deliberately absent from the leaf: every Fables pool is created with the dynamic-fee flag, so
    ///      printing a number there would print the same meaningless constant for every pool.
    function positionLabels(bytes calldata positionId) external view override returns (string[] memory) {
        (bytes32 poolId, bool ok) = _pidWord(positionId);
        if (!ok) return new string[](0);
        PoolKey storage key = _keys[instanceOf(poolId)];
        address currency1 = key.currency1;
        if (currency1 == address(0)) return _labels("AMM Liquidity Pool", "");
        return
            _labels(
                "AMM Liquidity Pool", string.concat(_symbolOf(_asNavAsset(key.currency0)), "/", _symbolOf(currency1))
            );
    }

    /// @dev Symbol preferred from the NAV's registered-asset record, which already resolves {NATIVE_ADDRESS}
    ///      to the chain's native symbol — native ether has no `symbol()` to call, and a Fables pool can hold
    ///      it. Falls back to a direct ERC20 read, then to "?", so this never reverts a display-only view.
    function _symbolOf(address asset) private view returns (string memory) {
        (INAVCalculator.Asset memory info, bool found) = _getAssetInfo(asset);
        if (found && bytes(info.symbol).length != 0) return info.symbol;
        return LabelLib.symbol(asset, "?");
    }

    //
    // Valuation
    //

    /// @notice One range's six candidate amounts, plus whether it belongs to the instance being queried.
    /// @dev A struct rather than seven returned locals: it keeps {_valuate} and {_fees} able to fill the same
    ///      object in place instead of threading tuples back through the fan-out loop.
    struct Legs {
        bool matched;
        uint256 supplied0;
        uint256 supplied1;
        uint256 staked0;
        uint256 staked1;
        uint256 fees0;
        uint256 fees1;
    }

    /// @notice The identity of one range read, bundled so the valuation helpers stay inside the EVM's
    ///         addressable stack window. A memory struct costs ONE slot however many fields it carries.
    struct RangeCtx {
        address hook;
        bytes32 poolId;
        uint256 rangeId;
        int24 tickLower;
        int24 tickUpper;
        uint128 staked;
        uint128 unstaked;
    }

    /// @notice Values ONE range of a governed pool.
    ///
    /// @dev `hook` is the registered key's hook and `rangeId` came from the holder's consented bucket for `poolId`,
    ///      which {FablesRangeIndex.file} only accepts after checking the range's key hashes to that pool and names
    ///      that hook. Checks, in this order, nothing past them running on a failure:
    ///
    ///        1. LIVE. `balanceOf > 0`, or `owed0/owed1` non-zero. Drops the stale entry a re-centre leaves behind
    ///           before the more expensive preimage read.
    ///        2. POOL. The hook's `rangeKey` is set and hashes to `poolId`. Re-checked at read time as defence in
    ///           depth; it also fixes the ticks the snapshot needs. (Since `poolId` commits to `key.hooks`, this
    ///           also proves the returned key names the hook being called.)
    ///
    ///      A range with no shares but fees still owed (a full withdraw before `claimFees`) emits only its Fees legs,
    ///      straight from `owed`, and skips the pool snapshot: with no shares there is no principal and no accrual.
    ///
    ///      The currencies are the registered pair, resolved once per instance by the caller; check 2 proves the
    ///      range's key is the registered key, so the pairs are the same.
    function _legs(address hook, address holder, bytes32 poolId, uint256 rangeId)
        private
        view
        returns (Legs memory legs)
    {
        uint256 balance = IFablesHook(hook).balanceOf(holder, rangeId);
        FablesUserPosition memory pos = IFablesHook(hook).userPosition(rangeId, holder);
        if (balance == 0 && pos.owed0 == 0 && pos.owed1 == 0) return legs; // check 1

        RangeCtx memory c;
        c.hook = hook;
        c.poolId = poolId;
        c.rangeId = rangeId;
        // Scoped: `key` is dead once its hash has been checked, and nothing below needs it.
        {
            (PoolKey memory key, int24 lower, int24 upper, bool set) = IFablesHook(hook).rangeKey(rangeId);
            if (!set || keccak256(abi.encode(key)) != poolId) return legs; // check 2
            c.tickLower = lower;
            c.tickUpper = upper;
        }

        legs.matched = true;
        if (balance == 0) {
            legs.fees0 = pos.owed0;
            legs.fees1 = pos.owed1;
            return legs;
        }

        if (balance < pos.staked) {
            legs.matched = false; // unreachable on a conforming hook; never underflow
            return legs;
        }
        c.staked = pos.staked;
        // casting to `uint128` is safe because `balance` is a sum of uint128 liquidity mints, bounded by
        // the pool's max liquidity, and the line above proves it is at least `pos.staked`.
        // forge-lint: disable-next-line(unsafe-typecast)
        c.unstaked = uint128(balance) - pos.staked;

        _valuate(c, pos, legs);
    }

    /// @dev One `extsload` batch serves both halves: the principal needs the pool price, the fee backlog needs
    ///      the same position's fee-growth pair, and they come back in the same ten words.
    function _valuate(RangeCtx memory c, FablesUserPosition memory pos, Legs memory legs) private view {
        V4StateLibrary.Snapshot memory s = POOL_MANAGER.snapshot(c.poolId, c.hook, c.tickLower, c.tickUpper, bytes32(0));

        // Principal. The two share classes are valued SEPARATELY rather than split pro rata, so each leg
        // rounds the way the corresponding `withdraw` would.
        uint160 sqrtLower = TickMath.getSqrtRatioAtTick(c.tickLower);
        uint160 sqrtUpper = TickMath.getSqrtRatioAtTick(c.tickUpper);
        (legs.supplied0, legs.supplied1) =
            LiquidityAmounts.getAmountsForLiquidity(s.sqrtPriceX96, sqrtLower, sqrtUpper, c.unstaked);
        if (c.staked != 0) {
            (legs.staked0, legs.staked1) =
                LiquidityAmounts.getAmountsForLiquidity(s.sqrtPriceX96, sqrtLower, sqrtUpper, c.staked);
        }

        (legs.fees0, legs.fees1) = _fees(c, pos, s);
    }

    /// @notice What `holder`'s UNSTAKED shares in this range could claim right now, both currencies.
    ///
    /// @dev Three components, because the hook credits fees in three stages and a valuer that stopped at the
    ///      first would under-report every range between syncs:
    ///
    ///        1. `pos.owed_i` — settled AND checkpointed. Already net of both cuts.
    ///        2. `accFee_i - checkpoint_i` over the holder's unstaked shares — credited to the range but not
    ///           yet pushed into this holder's `owed`. Already net of both cuts, because `_split` applied them
    ///           before raising `accFee`.
    ///        3. The backlog: earned inside Uniswap V4 but not yet swept into `accFee` by any `_syncRange`.
    ///           NOT yet net of anything, so {_backlog} applies both cuts itself.
    ///
    ///      Staked shares contribute to none of the three: their accrual goes to the distributor.
    function _fees(RangeCtx memory c, FablesUserPosition memory pos, V4StateLibrary.Snapshot memory s)
        private
        view
        returns (uint256 fees0, uint256 fees1)
    {
        fees0 = pos.owed0;
        fees1 = pos.owed1;
        if (c.unstaked == 0) return (fees0, fees1);

        FablesRangeState memory st = IFablesHook(c.hook).rangeState(c.rangeId);
        // Wrapping subtraction is the protocol's own convention: fee growth is a monotonically increasing
        // Q128 counter read modulo 2^256.
        unchecked {
            fees0 += _perShare(c.unstaked, st.accFee0X128 - pos.checkpoint0X128);
            fees1 += _perShare(c.unstaked, st.accFee1X128 - pos.checkpoint1X128);
        }

        // A conforming hook keeps `totalStaked <= totalShares`; anything else skips the backlog rather than
        // underflowing, which would revert the instance and drop the principal with it.
        if (st.totalStaked >= st.totalShares) return (fees0, fees1);
        uint256 unstakedTotal = uint256(st.totalShares) - st.totalStaked;

        uint16 feeBps = _effectiveClaimFee(c.hook, c.rangeId);
        if (feeBps == type(uint16).max) return (fees0, fees1); // rate unknown: report less, never more

        unchecked {
            fees0 += _backlog(
                _perShare(s.liquidity, s.feeGrowthInside0X128 - s.feeGrowthInside0LastX128),
                st.totalShares,
                st.totalStaked,
                st.stakedResidual0,
                feeBps,
                unstakedTotal,
                c.unstaked
            );
            fees1 += _backlog(
                _perShare(s.liquidity, s.feeGrowthInside1X128 - s.feeGrowthInside1LastX128),
                st.totalShares,
                st.totalStaked,
                st.stakedResidual1,
                feeBps,
                unstakedTotal,
                c.unstaked
            );
        }
    }

    /// @notice One holder's share of fees that Uniswap V4 holds but the hook has not swept yet.
    ///
    /// @dev Mirrors the hook's `LedgerLib._split` term for term, including the residual carry, so this adapter
    ///      and the hook agree to the wei on what the next `_syncRange` would credit:
    ///
    ///        stakedCut = mulDiv(raw, staked, total) + (residual + mulDiv(mulmod(raw, staked, total), Q128,
    ///                    total)) >> 128            — the carry is a FRACTION of one fee unit, so it survives
    ///                                                the share movement every withdraw causes
    ///        net       = raw - stakedCut
    ///        claimCut  = net * feeBps / 10_000     — taken off the UNSTAKED residue, after the staked cut
    ///        perShare  = mulDiv(net - claimCut, Q128, unstakedTotal)
    ///        mine      = mulDiv(unstaked, perShare, Q128)
    ///
    ///      The Q128 round trip is kept rather than simplified to `unstaked * net / unstakedTotal`, because
    ///      the hook truncates at each of those two steps and matching its rounding is the whole point.
    function _backlog(
        uint256 raw,
        uint128 total,
        uint128 staked,
        uint128 residual,
        uint16 feeBps,
        uint256 unstakedTotal,
        uint128 unstaked
    ) private pure returns (uint256) {
        if (raw == 0 || total == 0) return 0;

        uint256 net = raw;
        if (staked != 0) {
            uint256 carried = uint256(residual) + Math.mulDiv(mulmod(raw, staked, total), FixedPoint128.Q128, total);
            uint256 stakedCut = Math.mulDiv(raw, staked, total) + (carried >> 128);
            if (stakedCut >= raw) return 0;
            net = raw - stakedCut;
        }
        if (feeBps != 0) {
            net -= (net * feeBps) / 10_000;
        }
        return _perShare(unstaked, Math.mulDiv(net, FixedPoint128.Q128, unstakedTotal));
    }

    /// @notice `mulDiv(shares, growthX128, Q128)`, declining rather than reverting on an unreal input.
    /// @dev A fee leg must never revert this read: the base's per-instance isolation reads a revert as "no
    ///      positions" and drops the whole instance, principal included. A growth delta large enough to
    ///      overflow the multiplication is not reachable from real pool state — it would mean fees on the order
    ///      of 1e38 raw tokens — so declining to report such a leg costs nothing real and removes the revert.
    function _perShare(uint256 shares, uint256 growthX128) private pure returns (uint256) {
        if (growthX128 == 0 || shares == 0) return 0;
        if (growthX128 > type(uint256).max / shares) return 0;
        return Math.mulDiv(growthX128, shares, FixedPoint128.Q128);
    }

    /// @notice The claim-fee rate for this range, or `type(uint16).max` if the hook would not say.
    ///
    /// @dev ONLY `effectiveClaimFee(uint256)` is ever called, never `claimFeeBps()` in either of its shapes.
    ///      MEASURED 24 Sep 2026 on chain 4663: the no-arg getter answers on six deployed hooks and REVERTS on
    ///      `0x5eb87f69be00df39981622fd60a8de4b7837e080`, which declares `claimFeeBps(bytes32)` — and that hook
    ///      alone hosts four of the ten candidate pools. A revert there would price all four at zero,
    ///      silently.
    ///
    ///      `claimFeeRecipient() == address(0)` means `_split` takes no claim fee at all regardless of the
    ///      rate, so it is read too and short-circuits to zero. That zero is a MEANINGFUL value the branch
    ///      turns on, which is why the word is rejected rather than masked when its upper bits are dirty:
    ///      manufacturing `address(0)` out of garbage would change the answer, not merely lose it.
    ///
    ///      The sentinel matters. A hook that will not answer leaves the backlog's net rate unknown, and
    ///      guessing zero would over-report by up to the cap. The caller drops the backlog entirely instead:
    ///      under-reporting an unsynced sliver is recoverable, over-reporting a NAV is not. A `bps >= 10_000`
    ///      reading is rejected the same way — a rate that takes everything is not a rate.
    ///
    ///      Both reads forward a share of the frame ({StaticCallLib.probeWordMetered}) and REVERT
    ///      {ClaimFeeReadGasExhausted} when starved: a fixed-stipend probe would read an out-of-gas as "rate unknown"
    ///      and silently drop the backlog, which then could not be rescued by giving the read more gas.
    function _effectiveClaimFee(address hook, uint256 rangeId) private view returns (uint16) {
        (, bool hasRecipient, uint256 recipientWord, bool starved, uint256 budget, uint256 consumed) =
            StaticCallLib.probeWordMetered(hook, abi.encodeCall(IFablesHook.claimFeeRecipient, ()));
        if (starved) revert ClaimFeeReadGasExhausted(hook, rangeId, budget, consumed);
        if (!hasRecipient || recipientWord >> 160 != 0) return type(uint16).max;
        // casting to `uint160` is safe because the line above already rejected any word with dirty bits
        // above 160 — this is the REJECT policy, not the mask one, because `address(0)` is meaningful here.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (address(uint160(recipientWord)) == address(0)) return 0;

        bool hasBps;
        uint256 bps;
        (, hasBps, bps, starved, budget, consumed) =
            StaticCallLib.probeWordMetered(hook, abi.encodeCall(IFablesHook.effectiveClaimFee, (rangeId)));
        if (starved) revert ClaimFeeReadGasExhausted(hook, rangeId, budget, consumed);
        if (!hasBps || bps >= 10_000) return type(uint16).max;
        // casting to `uint16` is safe because the line above bounds `bps` below 10_000.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint16(bps);
    }

    //
    // Pause and liveness probes
    //

    /// @dev True only when `paused()` or `pausedFor(poolId)` answers a clean `true` (the word exactly 1). Fail-open:
    ///      `pausedFor` is absent on most deployed hooks (see {IFablesHook.pausedFor}), and a lock flag is advisory —
    ///      a missing or malformed answer leaves the legs unlocked rather than dropping anything.
    function _feesLocked(address hook, bytes32 poolId) private view returns (bool) {
        (,, uint256 word) = StaticCallLib.probeWord(hook, abi.encodeCall(IFablesHook.paused, ()));
        if (word == 1) return true;
        (,, word) = StaticCallLib.probeWord(hook, abi.encodeCall(IFablesHook.pausedFor, (poolId)));
        return word == 1;
    }

    /// @dev Entries in (`holder`, `poolId`)'s whole bucket (at most `RANGE_INDEX.MAX_BUCKET`) not proven empty: the
    ///      index's own liveness rule ({FablesLiveness}), counted FAIL-CLOSED. An entry whose reads do not answer
    ///      counts as live, because a read failure that shrank this denominator would hide the very gap {coverage}
    ///      exists to show. Bounded fail-open probes, so a hostile reply cannot revert the view.
    function _liveCount(address holder, address hook, bytes32 poolId) private view returns (uint256 live) {
        uint256[] memory ids = RANGE_INDEX.filedRanges(holder, poolId);
        for (uint256 i; i < ids.length; ++i) {
            (bool answered, bool isLive) = FablesLiveness.read(hook, holder, ids[i]);
            if (isLive || !answered) ++live;
        }
    }

    //
    // Row assembly
    //

    /// @notice The fields every row of one range shares, resolved once per holder and instance.
    struct RowCtx {
        INAVCalculator.Asset asset0;
        INAVCalculator.Asset asset1;
        bool emit0;
        bool emit1;
        bool feesLocked;
        bytes positionId;
        bytes32 positionInstanceId;
    }

    /// @dev Appends this range's six candidate legs in a fixed order: unstaked principal, staked principal,
    ///      then fees; currency0 before currency1 within each.
    function _emitLegs(INAVCalculator.PositionBalance[] memory buf, uint256 k, Legs memory legs, RowCtx memory ctx)
        private
        view
        returns (uint256)
    {
        k = _push(buf, k, ctx, true, legs.supplied0, PositionKind.Supplied);
        k = _push(buf, k, ctx, false, legs.supplied1, PositionKind.Supplied);
        k = _push(buf, k, ctx, true, legs.staked0, PositionKind.Staking);
        k = _push(buf, k, ctx, false, legs.staked1, PositionKind.Staking);
        k = _push(buf, k, ctx, true, legs.fees0, PositionKind.Fees);
        k = _push(buf, k, ctx, false, legs.fees1, PositionKind.Fees);
        return k;
    }

    /// @dev Appends one leg, honouring the batch row contract: a zero amount is not a row, and a currency the
    ///      `assetFilter` excluded is not a row either. Built by the base `_leg`, then given the rangeId and, for a
    ///      Fees leg on a paused hook, the lock. Principal is never locked: `withdraw` auto-unstakes and carries no
    ///      pause check.
    function _push(
        INAVCalculator.PositionBalance[] memory buf,
        uint256 k,
        RowCtx memory ctx,
        bool isCurrency0,
        uint256 amount,
        PositionKind kind
    ) private view returns (uint256) {
        if (amount == 0) return k;
        if (!(isCurrency0 ? ctx.emit0 : ctx.emit1)) return k;
        INAVCalculator.PositionBalance memory leg =
            _leg(isCurrency0 ? ctx.asset0 : ctx.asset1, amount, false, ctx.positionId, kind);
        leg.positionInstanceId = ctx.positionInstanceId;
        leg.isLocked = kind == PositionKind.Fees && ctx.feesLocked;
        buf[k] = leg;
        return k + 1;
    }

    /// @dev Stores the RAW key under the instance its own hash maps to; write-once. A key with `currency1 == 0` cannot
    ///      name a real pool (and would read as unregistered anyway), so it is skipped rather than recorded.
    function _record(PoolKey memory key) private {
        if (key.currency1 == address(0)) return;
        bytes32 poolId = keccak256(abi.encode(key));
        bytes32 instance = instanceOf(poolId);
        if (_keys[instance].currency1 != address(0)) return;
        _keys[instance] = key;
        emit PoolKeyRegistered(instance, poolId, _asNavAsset(key.currency0), key.currency1);
    }

    /// @dev Maps a PoolKey currency onto the asset identifier the NAV actually knows. Only `currency0` can ever be
    ///      native: Uniswap V4 requires `currency0 < currency1` and native ether is `Currency` zero, so it sorts
    ///      first in every pool that trades it — which is also what lets `currency1 == address(0)` mark an
    ///      unregistered instance.
    function _asNavAsset(address currency) private pure returns (address) {
        return currency == address(0) ? NATIVE_ADDRESS : currency;
    }
}
