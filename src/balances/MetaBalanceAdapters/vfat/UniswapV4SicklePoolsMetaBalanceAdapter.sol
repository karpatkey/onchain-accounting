// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

import {MetaBalanceAdapter} from "src/balances/MetaBalanceAdapter.sol";
import {LabelLib} from "src/balances/LabelLib.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

import {SickleHeldPositions} from "src/balances/MetaBalanceAdapters/vfat/SickleHeldPositions.sol";
import {IExtsload, IV4PositionManager, PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {IPoolKeyRegistry} from "src/balances/MetaBalanceAdapters/uniswap/v4/IPoolKeyRegistry.sol";
import {V4PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";
import {V4StateLibrary} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4StateLibrary.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";
import {LiquidityAmounts} from "src/balances/MetaBalanceAdapters/uniswap/lib/LiquidityAmounts.sol";
import {FixedPoint128} from "src/balances/MetaBalanceAdapters/uniswap/lib/FixedPoint128.sol";

/// @title Uniswap V4 Sickle Pools Meta Balance Adapter
/// @author KPK
/// @notice One immutable meta-adapter that reports an account's Uniswap V4 LP across every configured pool — the
///         in-range liquidity (`Supplied`) and the full unclaimed fees (`Fees`) of each position NFT held, **including
///         the ones held through the account's vfat Sickle**. The instance coordinate is the V4 `bytes32` pool id; the
///         active pool set is governed on NAVCalculator (`addMetaInstances`/`removeMetaInstances`, MANAGER-gated).
///         The PositionManager, the PoolManager singleton and the {V4PositionIndex} are chain-level constants pinned
///         in the constructor.
///
/// @dev **INSTANCE COORDINATE.** The V3 sibling widens a pool ADDRESS into bytes32; V4 has no per-pool contract at
///      all (one PoolManager singleton holds every pool's state), so the instance IS the `bytes32` pool id, used raw.
///      Consequently `positionId = abi.encode(bytes32 poolId)` and {_instancePositionId} is overridden — the base's
///      default `abi.encode(_toAddress(instance))` would reject every real coordinate here, since a keccak256 pool id
///      has zero upper 96 bits only with probability 2^-96. The position NFT id rides in the typed
///      `positionInstanceId`, exactly as in V3.
///
/// @dev **DISCOVERY IS CONSENTED; VALUATION IS RE-VERIFIED.** V4's PositionManager cannot enumerate a holder's ids,
///      so each instance walks the holder's {V4PositionIndex} bucket for that pool. Only the holder, its verified
///      Sickle owner, or a filer one of them approved can write into a bucket, so a third party cannot crowd the
///      fund's real positions out of the walk. The index is still treated as a hint: every id is re-checked against
///      `POSITION_MANAGER.ownerOf` AND against the pool id re-derived from the position's own PoolKey before a single
///      wei is valued, so a stale entry left by a rebalance contributes nothing and the index can never inflate the
///      NAV.
///
/// @dev **ONE BUDGET PER POOL.** {SickleHeldPositions.INSTANCE_BUDGET} entries per instance across both holders,
///      Sickle first. A bucket holds at most `V4PositionIndex.MAX_BUCKET` (equal to the budget) ids, so the Sickle's
///      walk alone can use the whole budget; the account's bucket is then not read, and its positions show as a gap
///      in {coverage} rather than as a short NAV nobody notices.
///
/// @dev **HOOK GATE.** A position in a pool whose hook can act on liquidity removal — `beforeRemoveLiquidity`,
///      `afterRemoveLiquidity` or `afterRemoveLiquidityReturnDelta` (hook-address bits 9, 8 and 0) — is NOT valued.
///      Such a hook can block a withdrawal or take a cut of it, so the pool-math amount is not what the holder can
///      actually take out, and pricing it would risk over-reporting. The position shows as a {coverage} gap. Hooks
///      that only act on initialisation or swaps (the 4663 Fables hook has bits `0x2080`) leave the withdrawal path
///      untouched and are valued normally.
///
/// @dev **NEVER REVERTING ON INCOMPLETENESS.** `PriceFeedLib._getAdapterPositions` reads an adapter revert as
///      "nothing to report", and {MetaBalanceAdapter}'s per-instance `catch` does the same for one pool. An adapter
///      that reverted to signal "my index is behind" would therefore zero the affected pools — the positions it
///      COULD see included — while the NAV read still succeeds, which is strictly worse than under-reporting the
///      missing position. Incompleteness is consequently surfaced as data, via {coverage}, for the operator to
///      assert on offchain.
///
/// @dev **Both pool currencies must be registered in NAVCalculator** or the position is dropped whole — NAV values an
///      LP from the sum of its two legs, so a half-priced LP would silently understate it. This is the same rule as
///      `UniswapV3PoolsMetaBalanceAdapter`'s; the currencies are read off the position's own PoolKey, never from the
///      {registerPoolKeys} store, so valuation does not depend on anyone having registered the key. `assetFilter`
///      only gates which of the two legs are emitted.
///
/// @dev **FEES AND THE PROTOCOL FEE.** Uncollected fees are `feeGrowthInside - feeGrowthInsideLast` times the
///      position's liquidity over Q128, exactly as in V3 — V4 just keeps the position's last-seen growth in the
///      PoolManager's position state instead of in the NFT manager. The V4 protocol fee is a SURCHARGE taken off the
///      swap input BEFORE `lpFee` applies to the remainder, not a cut of LP fees: META-USDG on 4663 has `lpFee` 3000
///      and `protocolFee` 500/500 (**measured**), i.e. swappers pay 0.05% + 0.3%·(1 − 0.05%) = 34.99 bp of which LPs
///      receive 29.99 bp. LP fee growth is already net of it. There is nothing to subtract here, and subtracting
///      anything would under-report. (The sibling `FablesSickleRangesMetaBalanceAdapter` DOES subtract, because the
///      Fables hook takes its cut at accrual; the two are not inconsistent, they are different venues.)
///
/// @dev **NATIVE ETHER.** V4 trades native ether directly, as `Currency` zero — there is no WETH in the PoolKey of a
///      native pool, `currency0` IS `address(0)`. The NAV cannot hold that: `registerAsset(address(0), …)` reverts
///      `InvalidArguments()`, because the NAV represents native ether by the ERC-7528 sentinel
///      `0xEeee…eEeE` (`Balances.NATIVE_ADDRESS`), which IS registered and priced. An adapter emitting the raw zero
///      address would hand the NAV a leg it cannot price — and since `PriceFeedLib` DROPS an unpriceable leg instead
///      of reverting, the position's entire native side vanishes from `getAccountNav` with no revert, no stale flag
///      and no entry in `stalePriceAssets`. **That is not hypothetical: it shipped.** On 4663 (PR #10, discovered
///      14 Sep 2026, fixed 16 Sep, verified on chain 17 Sep) the unmapped zero made the native side of one position
///      disappear — `getAdapterPositions` returned 24 rows, `getAccountPositions` 22, the two missing being the ETH
///      principal and ETH fees of tokenId 2475032, worth **about 1,660 USDG** (**measured** 14 Sep 2026; note the
///      source repo records this figure inconsistently across its own pages, as 1,846 / 1,710 / 1,660 — 1,660 is the
///      value in `experiments/2026-09-11-first-deployment.md`). Every currency read out of a PoolKey is consequently
///      mapped through {_asNavAsset} before it is emitted or described.
///
/// @dev Valuation = instantaneous on-chain amounts (docs/decisions/0017-lp-valuation-instantaneous-amounts.md): the
///      in-range split is computed from the pool's live `slot0.sqrtPriceX96`/`tick` and the position's liquidity,
///      all read in one `extsload`; fees are the full unclaimed amount. NAVCalculator prices the reported amounts
///      with external oracles.
///      Licensing: links the GPL-2.0-or-later Uniswap math (TickMath, LiquidityAmounts, FixedPoint128) — combined
///      work is GPL-2.0-or-later (docs/decisions/0008-uniswap-v3-math-libs-gpl-license.md).
contract UniswapV4SicklePoolsMetaBalanceAdapter is MetaBalanceAdapter, SickleHeldPositions, IPoolKeyRegistry {
    using V4StateLibrary for IExtsload;

    /// @notice Hook-address permission bits that let a hook act on liquidity removal: `beforeRemoveLiquidity` (1<<9),
    ///         `afterRemoveLiquidity` (1<<8) and `afterRemoveLiquidityReturnDelta` (1<<0). A position in a pool whose
    ///         hook has any of them is not valued; see the contract note.
    uint160 public constant REMOVE_LIQUIDITY_HOOK_FLAGS = (1 << 9) | (1 << 8) | (1 << 0);

    /// @notice Uniswap V4 PositionManager — the ownership authority and the source of every PoolKey.
    IV4PositionManager public immutable POSITION_MANAGER;

    /// @notice The PoolManager singleton holding every pool's state, read via `extsload`.
    IExtsload public immutable POOL_MANAGER;

    /// @notice Consented holder → (pool → tokenIds) discovery index. A hint; see the contract note.
    V4PositionIndex public immutable POSITION_INDEX;

    /// @notice ERC-7528 convention for ETH address representation
    /// @dev This is the identifier the NAV knows native ether by: the same literal `Balances.NATIVE_ADDRESS`
    ///      declares and registers for the chain's native token, mirrored here exactly as
    ///      `ERC20DefaultBalanceAdapter.NATIVE_ADDRESS` mirrors it. Every V4 `Currency` of `address(0)` is mapped
    ///      onto it by {_asNavAsset} before it is emitted or described, for the reason in the contract note.
    address public constant NATIVE_ADDRESS = address(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);

    /// @dev poolId → the RAW PoolKey preimage, as submitted. Stored unnormalised so `keccak256(abi.encode(key))`
    ///      re-derives the pool id, which is what lets a successor adapter seed itself from {poolKeyOf} without
    ///      trusting this one. `currency1 == address(0)` marks "not registered": a real key cannot have it, because
    ///      V4 requires `currency0 < currency1`.
    mapping(bytes32 poolId => PoolKey) private _poolKeys;

    /// @notice A tokenId handed to {learnPoolKeys} does not resolve to a usable PoolKey.
    error UnknownPosition(uint256 tokenId);
    /// @notice The index files ids from a different PositionManager than this adapter values.
    error IndexPositionManagerMismatch(address indexPositionManager, address positionManager);

    event PoolKeyRegistered(bytes32 indexed poolId, PoolKey key);

    /// @param positionManager_ The Uniswap V4 PositionManager for this chain. Must be a contract.
    /// @param poolManager_     The Uniswap V4 PoolManager singleton for this chain. Must be a contract.
    /// @param positionIndex_   A v2 {V4PositionIndex} bound to `positionManager_`.
    /// @param navCalculator_   The NAVCalculator contract for asset-registry access. Must be a contract.
    /// @param sickleFactory_   vfat SickleFactory for this chain. Must be a contract.
    constructor(
        address positionManager_,
        address poolManager_,
        address positionIndex_,
        address navCalculator_,
        address sickleFactory_
    ) MetaBalanceAdapter(navCalculator_) SickleHeldPositions(sickleFactory_) {
        AddressCheckLib.requireContract(positionManager_, "PositionManager");
        AddressCheckLib.requireContract(poolManager_, "PoolManager");
        AddressCheckLib.requireContract(positionIndex_, "V4PositionIndex");
        // An index of another generation, another Sickle factory or another PositionManager would hand this adapter
        // buckets it cannot read, refuse the Sickle owner's filings, or file ids it cannot verify against the right
        // authority; all deploy mistakes, refused here.
        _requireIndexBinding(positionIndex_);
        address indexPm = address(V4PositionIndex(positionIndex_).POSITION_MANAGER());
        if (indexPm != positionManager_) revert IndexPositionManagerMismatch(indexPm, positionManager_);
        POSITION_MANAGER = IV4PositionManager(positionManager_);
        POOL_MANAGER = IExtsload(poolManager_);
        POSITION_INDEX = V4PositionIndex(positionIndex_);
    }

    //
    // Identity hooks
    //

    /// @notice Broadest brand grouping — the same brand the V2/V3 adapters report.
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.UNISWAP;
    }

    /// @notice Ecosystem/version id. V4 is one product, so the ecosystem and sub slugs match (as they do for V3).
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.UNISWAP_V4;
    }

    /// @notice Per-product slug; selects the positionId decode schema, which here is a raw `bytes32` pool id.
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.UNISWAP_V4;
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Adds {IPoolKeyRegistry}, so a successor adapter or the deploy scripts can discover the key store.
    function supportsInterface(bytes4 interfaceId) public pure override returns (bool) {
        return interfaceId == type(IPoolKeyRegistry).interfaceId || super.supportsInterface(interfaceId);
    }

    //
    // Meta hooks
    //

    /// @inheritdoc SickleHeldPositions
    /// @dev `instance` is the V4 pool id. Walks the first `budget` ids of the holder's bucket for this pool, keeps
    ///      the ones that pass {_legs}' gates (still owned, PoolKey hashes to this instance, no remove-liquidity
    ///      hook), and emits up to 4 legs per position: `Supplied` x2 (in-range split) + `Fees` x2 (full unclaimed)
    ///      — dropping zeros and honouring `assetFilter`. When the pool's currencies are not both registered, nothing
    ///      is valued.
    function _holderPositions(address holder, bytes32 instance, address assetFilter, uint256 budget)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory, uint256 walked, uint256 valued)
    {
        uint256[] memory ids = POSITION_INDEX.filedIds(holder, instance);
        walked = ids.length > budget ? budget : ids.length;
        if (walked == 0) return (new INAVCalculator.PositionBalance[](0), 0, 0);

        bytes memory positionId = _instancePositionId(instance);
        // Up to 4 legs per position (liq0, liq1, fee0, fee1).
        INAVCalculator.PositionBalance[] memory temp = new INAVCalculator.PositionBalance[](walked * 4);
        uint256 count;

        // The registry/filter gate is resolved once, from the first position that matches. Every matched position in
        // this instance provably shares one PoolKey — matching IS `keccak256(abi.encode(key)) == instance` — so its
        // currencies, their registry records and the filter decision are identical for all of them.
        bool gateResolved;
        INAVCalculator.Asset memory a0;
        INAVCalculator.Asset memory a1;
        bool emit0;
        bool emit1;

        for (uint256 i; i < walked; ++i) {
            uint256 tokenId = ids[i];
            Legs memory legs = _legs(holder, instance, tokenId);
            if (!legs.matched) continue;

            if (!gateResolved) {
                gateResolved = true;
                bool reg0;
                bool reg1;
                (a0, reg0) = _getAssetInfo(legs.currency0);
                (a1, reg1) = _getAssetInfo(legs.currency1);
                // Both currencies or nothing: valuing the LP split needs both oracle prices.
                if (!reg0 || !reg1) return (new INAVCalculator.PositionBalance[](0), walked, 0);
                emit0 = assetFilter == address(0) || assetFilter == legs.currency0;
                emit1 = assetFilter == address(0) || assetFilter == legs.currency1;
                // Every later match shares this PoolKey, so a filter naming neither currency can only ever yield
                // nothing: stop before paying for the rest of the walk. `valued` is not counted for a filtered read
                // (coverage never filters).
                if (!emit0 && !emit1) return (new INAVCalculator.PositionBalance[](0), walked, 0);
            }
            ++valued;

            bytes32 instanceId = bytes32(tokenId);
            if (emit0 && legs.amount0 != 0) {
                temp[count++] = _row(a0, legs.amount0, positionId, PositionKind.Supplied, instanceId);
            }
            if (emit1 && legs.amount1 != 0) {
                temp[count++] = _row(a1, legs.amount1, positionId, PositionKind.Supplied, instanceId);
            }
            if (emit0 && legs.fees0 != 0) {
                temp[count++] = _row(a0, legs.fees0, positionId, PositionKind.Fees, instanceId);
            }
            if (emit1 && legs.fees1 != 0) {
                temp[count++] = _row(a1, legs.fees1, positionId, PositionKind.Fees, instanceId);
            }
        }

        INAVCalculator.PositionBalance[] memory positions = new INAVCalculator.PositionBalance[](count);
        for (uint256 i; i < count; ++i) {
            positions[i] = temp[i];
        }
        return (positions, walked, valued);
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Only pools whose PoolKey preimage has been submitted to {registerPoolKeys} can be named, because a V4
    ///      pool id is a one-way hash and the PoolManager has no `poolKey(poolId)` getter. Returning a short list —
    ///      or an empty one — is explicitly sanctioned by `IBalanceAdapter`, and nothing on the NAV pricing path
    ///      depends on this method: the valuation reads each PoolKey straight off the position.
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        PoolKey storage key = _poolKeys[instance];
        address currency1 = key.currency1;
        if (currency1 == address(0)) return new address[](0);
        assets = new address[](2);
        assets[0] = _asNavAsset(key.currency0);
        assets[1] = currency1;
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev **Mandatory override, not a convenience.** The coordinate is a raw `bytes32` pool id, so the base default
    ///      `abi.encode(_toAddress(instance))` would revert on every real coordinate, and even where it did not it
    ///      would advertise ids no position ever carries — silently breaking {IPositionEnumerable}'s byte-identity
    ///      guarantee. positionId = `abi.encode(bytes32 poolId)`; it is the same bytes {_holderPositions} stamps on
    ///      every leg.
    function _instancePositionId(bytes32 instance) internal pure override returns (bytes memory) {
        return abi.encode(instance);
    }

    //
    // Completeness gate
    //

    /// @notice How much of what `account` and its admitted Sickle hold the NAV actually values.
    /// @dev Complete iff `valued + dismissed == held`; anything less is a held position the NAV does not count. A gap
    ///      opens for a position nobody has filed (the 17-20 Sep and 29-31 Oct 2026 incidents, ADR 0027), for one
    ///      past the per-instance budget, in an ungoverned pool, in a pool with a remove-liquidity hook, or whose
    ///      currencies are not both registered — `valued` counts only what valuation actually values, so none of
    ///      those can read as covered. A gifted NFT also opens a gap, because it raises `balanceOf`; the holder clears
    ///      it with one consented `V4PositionIndex.dismiss`, after which it counts in `dismissed` for as long as the
    ///      holder still holds it — a dismissal whose gift has left stops counting, so it cannot offset a later
    ///      unfiled position. A VIEW, not a revert: see the contract note on the NAV failing open.
    /// @param account The account the NAV is asked about (the Safe); its Sickle is resolved here.
    /// @return valued Positions, summed over every governed instance and both holders, that valuation values.
    /// @return held Every V4 position NFT the account and its Sickle hold (`balanceOf`), filed or not.
    /// @return dismissed Dismissed ids the two holders still hold right now (`V4PositionIndex.heldDismissedCount`).
    function coverage(address account) external view returns (uint256 valued, uint256 held, uint256 dismissed) {
        bytes32[] memory instances = NAV_CALCULATOR.getMetaInstances(address(this));
        for (uint256 i; i < instances.length; ++i) {
            // A fresh frame per instance keeps memory linear in the instance count, and an instance the valuation
            // drops (its frame reverts) counts as unvalued here exactly as it is there.
            try this.instanceValued(account, instances[i]) returns (uint256 v) {
                valued += v;
            } catch {}
        }
        held = POSITION_MANAGER.balanceOf(account);
        dismissed = POSITION_INDEX.heldDismissedCount(account);
        address sickle = sickleOf(account);
        if (sickle != address(0)) {
            held += POSITION_MANAGER.balanceOf(sickle);
            dismissed += POSITION_INDEX.heldDismissedCount(sickle);
        }
    }

    /// @notice Positions in `instance`, over `account` and its admitted Sickle, that valuation values.
    /// @dev The same walk, budget and gates as the NAV read, so it can never count a position the NAV skips.
    function instanceValued(address account, bytes32 instance) external view returns (uint256 valued) {
        (, valued) = _walkInstance(account, instance, address(0));
    }

    //
    // PoolKey preimages (descriptive only)
    //

    /// @inheritdoc IPoolKeyRegistry
    /// @dev Permissionless and self-validating: a key is stored only under the pool id it hashes to, and a preimage of
    ///      a keccak256 cannot be forged, so there is nothing to gate. It exists because V4 pool ids are one-way and
    ///      {_instanceAssets} / {positionLabels} have to name the assets behind the governed instance set.
    ///      **Purely descriptive: valuation never consults it**, it reads the PoolKey straight off the position.
    ///      Write-once; a key with `currency1 == address(0)` cannot name a real pool and is skipped.
    function registerPoolKeys(PoolKey[] calldata keys) external {
        uint256 n = keys.length;
        for (uint256 i; i < n; ++i) {
            _record(keys[i]);
        }
    }

    /// @notice Same as {registerPoolKeys}, sourcing the keys from live positions instead of from calldata.
    /// @dev Convenience for an operator who has tokenIds but not the keys typed out. Reverts on a tokenId whose key
    ///      is unusable, so a caller who got the list wrong finds out.
    function learnPoolKeys(uint256[] calldata tokenIds) external {
        uint256 n = tokenIds.length;
        for (uint256 i; i < n; ++i) {
            (PoolKey memory key,) = POSITION_MANAGER.getPoolAndPositionInfo(tokenIds[i]);
            if (key.currency1 == address(0)) revert UnknownPosition(tokenIds[i]);
            _record(key);
        }
    }

    /// @inheritdoc IPoolKeyRegistry
    /// @dev The raw key as submitted — `currency0` is NOT mapped to the native sentinel — so the caller can re-hash
    ///      it to `instance`.
    function poolKeyOf(bytes32 instance) external view returns (PoolKey memory key, bool registered) {
        key = _poolKeys[instance];
        registered = key.currency1 != address(0);
    }

    /// @dev Write-once storage of one key under the id it hashes to.
    function _record(PoolKey memory key) private {
        if (key.currency1 == address(0)) return;
        bytes32 poolId = keccak256(abi.encode(key));
        if (_poolKeys[poolId].currency1 != address(0)) return;
        _poolKeys[poolId] = key;
        emit PoolKeyRegistered(poolId, key);
    }

    //
    // Valuation
    //

    /// @notice One position's four candidate legs, plus whether it passed every per-position gate.
    /// @dev A struct in its own frame rather than eight locals threaded through the fan-out loop; it also keeps the
    ///      authority checks and the maths in one place that can be read top to bottom.
    struct Legs {
        bool matched;
        address currency0;
        address currency1;
        uint256 amount0;
        uint256 amount1;
        uint256 fees0;
        uint256 fees1;
    }

    /// @dev Values ONE position, and only if the PositionManager says `holder` owns it right now, its pool id
    ///      re-derived from its own PoolKey is exactly `instance`, and the pool's hook cannot act on removal. The
    ///      first two are why a stale index entry contributes nothing; the third is the contract-level hook gate.
    function _legs(address holder, bytes32 instance, uint256 tokenId) private view returns (Legs memory legs) {
        // THE AUTHORITY CHECK. Nothing past this line runs for a position the PositionManager does not currently
        // attribute to `holder`.
        if (_ownerOf(tokenId) != holder) return legs;

        (PoolKey memory key, uint256 info) = POSITION_MANAGER.getPoolAndPositionInfo(tokenId);
        if (keccak256(abi.encode(key)) != instance) return legs;
        if (uint160(key.hooks) & REMOVE_LIQUIDITY_HOOK_FLAGS != 0) return legs;

        (int24 tickLower, int24 tickUpper) = _ticks(info);
        V4StateLibrary.Snapshot memory s =
            POOL_MANAGER.snapshot(instance, address(POSITION_MANAGER), tickLower, tickUpper, bytes32(tokenId));

        (legs.amount0, legs.amount1) = LiquidityAmounts.getAmountsForLiquidity(
            s.sqrtPriceX96, TickMath.getSqrtRatioAtTick(tickLower), TickMath.getSqrtRatioAtTick(tickUpper), s.liquidity
        );

        unchecked {
            legs.fees0 = _feeAmount(s.feeGrowthInside0X128 - s.feeGrowthInside0LastX128, s.liquidity);
            legs.fees1 = _feeAmount(s.feeGrowthInside1X128 - s.feeGrowthInside1LastX128, s.liquidity);
        }

        legs.matched = true;
        legs.currency0 = _asNavAsset(key.currency0);
        legs.currency1 = key.currency1;
    }

    /// @dev `PositionInfo` packing: bit 0 `hasSubscriber`, bits 8..31 `tickLower`, bits 32..55 `tickUpper`, bits 56..
    ///      the truncated pool id. Both ticks are int24 two's complement, so the cast through `uint24` before `int24`
    ///      is what restores the sign. Verified on 4663 tokenId 2268430: (211380, 211800), both multiples of the
    ///      pool's tickSpacing 60 (**measured**).
    function _ticks(uint256 info) private pure returns (int24 tickLower, int24 tickUpper) {
        // Casting is safe because these ARE the packed fields: `PositionInfo` stores each tick as an int24 at a known
        // offset, and the uint24 hop is what carries the sign bit through.
        // forge-lint: disable-next-line(unsafe-typecast)
        tickLower = int24(uint24(info >> 8));
        // forge-lint: disable-next-line(unsafe-typecast)
        tickUpper = int24(uint24(info >> 32));
    }

    /// @dev Fee legs must never be able to revert this read: a revert here lands in {MetaBalanceAdapter}'s
    ///      per-instance `catch` and drops the whole pool's legs, for both holders. `Math.mulDiv` itself cannot revert
    ///      here (`liquidity` is below the 2^128 divisor, so the quotient always fits a word); the guard instead
    ///      declines to report a delta whose product with `liquidity` exceeds a word, which real pool state does not
    ///      reach (it would mean fees on the order of 1e38 raw tokens).
    function _feeAmount(uint256 growthDelta, uint128 liquidity) private pure returns (uint256) {
        if (growthDelta == 0 || liquidity == 0) return 0;
        if (growthDelta > type(uint256).max / liquidity) return 0;
        return Math.mulDiv(growthDelta, liquidity, FixedPoint128.Q128);
    }

    /// @dev Maps a PoolKey currency onto the identifier the NAV actually knows. Only `currency0` can ever be native:
    ///      V4 requires `currency0 < currency1` and native ether is `Currency` zero, so it sorts first in every pool
    ///      that trades it. `currency1 == address(0)` therefore does not mean "native" anywhere in this contract — it
    ///      means "no such pool", which is exactly how {learnPoolKeys}, {_record} and {poolKeyOf} read it.
    function _asNavAsset(address currency) private pure returns (address) {
        return currency == address(0) ? NATIVE_ADDRESS : currency;
    }

    /// @dev `ownerOf` reverts for a burned tokenId — the residue of every rebalance — which is expected traffic here
    ///      rather than an error, so the revert is absorbed and read as `address(0)`. One SLOAD behind one
    ///      staticcall, so no nested out-of-gas can hide inside the absorbed revert. A dirty word is rejected rather
    ///      than masked: it is a broken answer, not an owner.
    function _ownerOf(uint256 tokenId) private view returns (address) {
        (bool ok, address owner, bool malformed) = StaticCallLib.safeAddrStrict(
            address(POSITION_MANAGER), abi.encodeCall(IV4PositionManager.ownerOf, (tokenId))
        );
        return (ok && !malformed) ? owner : address(0);
    }

    //
    // Display
    //

    /// @inheritdoc IPositionDescribable
    /// @dev `["AMM Liquidity Pool", "<sym0>/<sym1>"]` (e.g. `["AMM Liquidity Pool", "ETH/USDG"]`). Unlike the V3
    ///      sibling there is no `<fee>%` segment and the leaf is not read from the coordinate: a V4 pool id is a
    ///      one-way hash, so the currencies come from the {registerPoolKeys} store and the leaf collapses to just the
    ///      category for a pool whose key has never been submitted. Symbols prefer the NAV's registered-asset record
    ///      — which is what resolves the native sentinel to the chain's native symbol, something no `symbol()` call
    ///      on `0xEeee…eEeE` ever could — and fall back to a live `symbol()` read with "?" for anything unreadable.
    ///      Empty for a malformed positionId (see {_pidWord}).
    function positionLabels(bytes calldata positionId) external view override returns (string[] memory) {
        (bytes32 poolId, bool ok) = _pidWord(positionId);
        if (!ok) return new string[](0);
        PoolKey storage key = _poolKeys[poolId];
        address currency1 = key.currency1;
        string memory leaf = currency1 == address(0)
            ? ""
            : string.concat(_symbolOf(_asNavAsset(key.currency0)), "/", _symbolOf(currency1));
        return _labels("AMM Liquidity Pool", leaf);
    }

    /// @dev Registered symbol first, live `symbol()` second, "?" last. Fail-open throughout: `positionLabels` is a
    ///      display-only view and must not revert.
    function _symbolOf(address asset) private view returns (string memory) {
        (INAVCalculator.Asset memory info, bool found) = _getAssetInfo(asset);
        if (found && bytes(info.symbol).length != 0) return info.symbol;
        return LabelLib.symbol(asset, "?");
    }

    /// @dev The base {_leg} plus the NFT tokenId in `positionInstanceId`, which is what tells two positions sharing
    ///      one pool (and so one positionId) apart. LP principal and unclaimed fees are always withdrawable, so
    ///      `isLocked` stays false.
    function _row(
        INAVCalculator.Asset memory asset,
        uint256 amount,
        bytes memory positionId,
        PositionKind kind,
        bytes32 positionInstanceId
    ) private view returns (INAVCalculator.PositionBalance memory leg) {
        leg = _leg(asset, amount, false, positionId, kind);
        leg.positionInstanceId = positionInstanceId;
    }
}
