// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

import {MetaBalanceAdapter} from "src/balances/MetaBalanceAdapter.sol";
import {LabelLib} from "src/balances/LabelLib.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {
    INonfungiblePositionManager,
    IUniswapV3Pool,
    UniswapV3PoolLib
} from "src/balances/MetaBalanceAdapters/uniswap/UniswapV3PoolLib.sol";
import {V3PositionIndex, v3PositionBucket} from "src/balances/MetaBalanceAdapters/uniswap/V3PositionIndex.sol";
import {SickleHeldPositions} from "src/balances/MetaBalanceAdapters/vfat/SickleHeldPositions.sol";

/// @title Uniswap V3 Sickle Pools Meta Balance Adapter
/// @author KPK
/// @notice Reports an account's Uniswap V3 LP AND the LP its vfat **Sickle** holds on its behalf, per NAV-governed
///         pool, valuing only the position NFTs filed for each holder in {POSITION_INDEX}. Identity, positionId,
///         labels and per-position maths are those of `UniswapV3PoolsMetaBalanceAdapter`; WHICH NFTs are read is not.
///
/// @dev **WHY A SICKLE ADAPTER AT ALL.** A vfat deposit moves the portfolio's tokens out of the Safe and into the
///      Safe's Sickle, and the Sickle is what the NonfungiblePositionManager records as the NFT's owner.
///      NAVCalculator is account-scoped, so a plain V3 adapter asked about the Safe reports **zero** for a fully
///      deployed portfolio. {SickleHeldPositions} owns that indirection (resolution, the two-way admission check,
///      fail-open, the shared per-instance budget).
///
/// @dev **WHY THE INDEX, NOT `tokenOfOwnerByIndex`.** Each instance walks at most {INSTANCE_BUDGET} entries across both
///      holders, because the read has to fit an `eth_call`. Walking the NPM's enumeration under that bound lets anyone
///      evict a real position: mint ~64 dust NFTs to the Sickle (NPM `mint` takes any recipient) and every later
///      re-centre sits past the bound. The 4663 build this replaces capped at 256 and was evicted that way; reproduced
///      on a kRHSPY fork at block 81,841,547 on 6 Oct 2026, NAV fell 51,104.607966 → 50,038.900112 USDG, −2.09%
///      (**simulated**). Only the holder, its Sickle owner or a filer they approved can file into the index, so a
///      gift never takes a slot. The cost is liveness: a position nobody filed is not valued, which {coverage} shows.
///
/// @dev **WHY THIS DOES NOT SUBCLASS `UniswapV3PoolsMetaBalanceAdapter`.** Overriding that adapter's
///      `_instancePositions` would need it to be `virtual`, which changes a file whose bytecode is deployed on several
///      chains. The per-position maths live in `UniswapV3PoolLib` and are shared, so the amounts cannot diverge; what
///      is repeated here is the pool-token gate, the leg filter and the label formatting, which must stay in step with
///      that adapter (same `protocolSubId` and positionId, so consumers treat the two as one product).
///
/// @dev **WHAT A ROW STILL NEEDS.** A filed id is a hint. It is valued only if, at read time, the NPM says the holder
///      owns it AND its `(token0, token1, fee)` equals the governed pool's, AND both pool tokens are registered on
///      NAVCalculator (NAV values an LP from the sum of its two legs; a half-priced LP would understate it). A stale,
///      burned or foreign entry contributes nothing, so the index can only make this adapter under-report.
///
/// @dev **FEES ARE NOT `tokensOwed`.** `tokensOwed{0,1}` only moves when a position is poked, and Sickle positions are
///      opened and left alone: measured 16 Oct 2026 at block 90,186,157, all six v3 NFTs held by the kRHUSD Sickle
///      (`0x6f94B45B68d9d446706436eB9D55E3a600a723Ba`) reported `tokensOwed0 == tokensOwed1 == 0` while their
///      `feeGrowthInside*LastX128` lagged the pools' accumulators. `UniswapV3PoolLib` recomputes the accrued part as
///      `Position.update` would and adds the settled `tokensOwed`.
///
/// @dev **ISOLATION IS PER INSTANCE.** Both holder reads run inside one {MetaBalanceAdapter} `_instancePositions`
///      frame, so a pool that reverts costs that pool's legs for both holders, and an out-of-gas still surfaces as
///      `INAVCalculator.InstanceGasExhausted` rather than a short answer.
///
/// @dev Licensing: links the GPL-2.0-or-later Uniswap math through `UniswapV3PoolLib`
///      (docs/decisions/0008-uniswap-v3-math-libs-gpl-license.md) — combined work is GPL-2.0-or-later.
contract UniswapV3SicklePoolsMetaBalanceAdapter is MetaBalanceAdapter, SickleHeldPositions {
    using Strings for uint256;

    /// @notice The Uniswap V3 NonfungiblePositionManager — ownership authority and source of every position.
    INonfungiblePositionManager public immutable POSITION_MANAGER;

    /// @notice Consented holder → NFT index over {POSITION_MANAGER}. The only source of ids this adapter values.
    V3PositionIndex public immutable POSITION_INDEX;

    /// @notice The index files NFTs of a different NonfungiblePositionManager than this adapter values.
    error PositionIndexMismatch(address indexPositionManager, address positionManager);

    /// @param positionManager_ The Uniswap V3 NonfungiblePositionManager for this chain. Must be a contract.
    /// @param positionIndex_   The {V3PositionIndex} deployed over `positionManager_`. Must be a contract.
    /// @param navCalculator_   The NAVCalculator contract for asset-registry access. Must be a contract.
    /// @param sickleFactory_   vfat SickleFactory for this chain. Must be a contract.
    constructor(address positionManager_, address positionIndex_, address navCalculator_, address sickleFactory_)
        MetaBalanceAdapter(navCalculator_)
        SickleHeldPositions(sickleFactory_)
    {
        AddressCheckLib.requireContract(positionManager_, "PositionManager");
        AddressCheckLib.requireContract(positionIndex_, "V3PositionIndex");
        _requireIndexBinding(positionIndex_);
        address indexPm = address(V3PositionIndex(positionIndex_).POSITION_MANAGER());
        if (indexPm != positionManager_) revert PositionIndexMismatch(indexPm, positionManager_);
        POSITION_MANAGER = INonfungiblePositionManager(positionManager_);
        POSITION_INDEX = V3PositionIndex(positionIndex_);
    }

    //
    // Identity hooks — the same three slugs `UniswapV3PoolsMetaBalanceAdapter` reports
    //

    /// @notice Broadest brand grouping.
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.UNISWAP;
    }

    /// @notice Ecosystem/version id. For V3 the ecosystem and sub slugs match.
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.UNISWAP_V3;
    }

    /// @notice Per-product slug; positionId decodes as `abi.encode(address pool)`.
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.UNISWAP_V3;
    }

    //
    // Meta hooks
    //

    /// @inheritdoc SickleHeldPositions
    /// @dev `instance` is the pool address. Walks up to `budget` ids filed for `holder` under the pool's triple and
    ///      emits up to 4 legs per valued NFT: `Supplied` x2 (in-range split at live `slot0`) + `Fees` x2 (full
    ///      unclaimed), dropping zeros and honouring `assetFilter`. `walked` counts every entry examined, live or not,
    ///      because each one costs the reads the budget exists to bound.
    function _holderPositions(address holder, bytes32 instance, address assetFilter, uint256 budget)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory, uint256 walked, uint256 valued)
    {
        address pool = _toAddress(instance);
        address token0 = IUniswapV3Pool(pool).token0();
        address token1 = IUniswapV3Pool(pool).token1();
        uint24 fee = IUniswapV3Pool(pool).fee();

        if (assetFilter != address(0) && assetFilter != token0 && assetFilter != token1) {
            return (new INAVCalculator.PositionBalance[](0), 0, 0);
        }
        // Both tokens or nothing: valuing the LP split needs both oracle prices.
        (INAVCalculator.Asset memory a0, bool reg0) = _getAssetInfo(token0);
        (INAVCalculator.Asset memory a1, bool reg1) = _getAssetInfo(token1);
        if (!reg0 || !reg1) return (new INAVCalculator.PositionBalance[](0), 0, 0);
        bool emit0 = assetFilter == address(0) || assetFilter == token0;
        bool emit1 = assetFilter == address(0) || assetFilter == token1;

        uint256[] memory ids = POSITION_INDEX.filedIds(holder, v3PositionBucket(token0, token1, fee));
        walked = ids.length > budget ? budget : ids.length;
        if (walked == 0) return (new INAVCalculator.PositionBalance[](0), 0, 0);

        (uint160 sqrtPriceX96, int24 tick,,,,,) = IUniswapV3Pool(pool).slot0();
        bytes memory positionId = _instancePositionId(instance);
        INAVCalculator.PositionBalance[] memory temp = new INAVCalculator.PositionBalance[](walked * 4);
        uint256 count;

        for (uint256 i; i < walked; ++i) {
            uint256 tokenId = ids[i];
            // THE AUTHORITY CHECK: nothing below runs for an id the NPM does not attribute to `holder` right now.
            if (_ownerOf(tokenId) != holder) continue;
            UniswapV3PoolLib.Position memory p = UniswapV3PoolLib.readPosition(address(POSITION_MANAGER), tokenId);
            if (p.token0 != token0 || p.token1 != token1 || p.fee != fee) continue;
            ++valued;

            (uint256 liq0, uint256 liq1, uint256 fee0, uint256 fee1) =
                UniswapV3PoolLib.positionAmounts(pool, p, sqrtPriceX96, tick);
            if (emit0 && liq0 > 0) temp[count++] = _row(a0, liq0, positionId, PositionKind.Supplied, tokenId);
            if (emit1 && liq1 > 0) temp[count++] = _row(a1, liq1, positionId, PositionKind.Supplied, tokenId);
            if (emit0 && fee0 > 0) temp[count++] = _row(a0, fee0, positionId, PositionKind.Fees, tokenId);
            if (emit1 && fee1 > 0) temp[count++] = _row(a1, fee1, positionId, PositionKind.Fees, tokenId);
        }

        INAVCalculator.PositionBalance[] memory rows = new INAVCalculator.PositionBalance[](count);
        for (uint256 i; i < count; ++i) {
            rows[i] = temp[i];
        }
        return (rows, walked, valued);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        address pool = _toAddress(instance);
        assets = new address[](2);
        assets[0] = IUniswapV3Pool(pool).token0();
        assets[1] = IUniswapV3Pool(pool).token1();
    }

    //
    // Completeness gate
    //

    /// @notice How much of what `account` and its admitted Sickle hold this adapter values right now.
    /// @dev Complete iff `valued + dismissed == held`. A shortfall is a held NFT nobody filed (or one filed in a pool
    ///      that is not governed, or whose tokens are not both registered, or past the shared budget), or a gift the
    ///      owner has not yet dismissed in {POSITION_INDEX}. A VIEW, not a revert: the NAV keeps reading.
    ///      Each governed instance is counted in its own frame through {instanceValued}; one that reverts counts as
    ///      zero, which is what valuation does with it too. `dismissed` counts only dismissed ids the holder still
    ///      holds at read time, so a dismissal whose gift has since left cannot offset a later unfiled position.
    /// @return valued Positions, over both holders and every governed pool, that valuation values.
    /// @return held `balanceOf` the account plus `balanceOf` its admitted Sickle on {POSITION_MANAGER}.
    /// @return dismissed Both holders' {V3PositionIndex.heldDismissedCount}: dismissed ids each still holds.
    function coverage(address account) external view returns (uint256 valued, uint256 held, uint256 dismissed) {
        bytes32[] memory instances = NAV_CALCULATOR.getMetaInstances(address(this));
        for (uint256 i; i < instances.length; ++i) {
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

    /// @notice Positions in `instance`, over `account` and its admitted Sickle, that valuation values — the same walk,
    ///         budget and gates as the NAV read.
    function instanceValued(address account, bytes32 instance) external view returns (uint256 valued) {
        (, valued) = _walkInstance(account, instance, address(0));
    }

    //
    // Display — kept identical to `UniswapV3PoolsMetaBalanceAdapter.positionLabels`
    //

    /// @inheritdoc IPositionDescribable
    /// @dev `["AMM Liquidity Pool", "<sym0>/<sym1> <fee>%"]`, read live from the pool in `positionId`; just the
    ///      category when the pool does not answer; empty for a malformed positionId.
    function positionLabels(bytes calldata positionId) external view override returns (string[] memory) {
        (address pool, bool pidOk) = _pidAddress(positionId);
        if (!pidOk) return new string[](0);
        return _labels("AMM Liquidity Pool", _poolLeaf(pool));
    }

    /// @dev "<sym0>/<sym1> <fee>%", or "" unless the pool answers all three reads with a well-formed value. Raw
    ///      bounded probes, because `positionLabels` accepts any clean address and a typed call would revert on a
    ///      code-less one or on undecodable returndata.
    function _poolLeaf(address pool) private view returns (string memory) {
        (, bool hasFee, uint256 rawFee) =
            StaticCallLib.probeWord(pool, abi.encodeWithSelector(IUniswapV3Pool.fee.selector));
        if (!hasFee || rawFee > type(uint24).max) return "";

        (bool ok0, address t0, bool bad0) =
            StaticCallLib.safeAddrStrict(pool, abi.encodeWithSelector(IUniswapV3Pool.token0.selector));
        if (!ok0 || bad0 || t0 == address(0)) return "";

        (bool ok1, address t1, bool bad1) =
            StaticCallLib.safeAddrStrict(pool, abi.encodeWithSelector(IUniswapV3Pool.token1.selector));
        if (!ok1 || bad1 || t1 == address(0)) return "";

        // casting is safe because rawFee was range-checked against uint24 above
        // forge-lint: disable-next-line(unsafe-typecast)
        return
            string.concat(
                LabelLib.symbol(t0, "?"), "/", LabelLib.symbol(t1, "?"), " ", _feePercent(uint24(rawFee)), "%"
            );
    }

    /// @dev A V3 fee in hundredths of a bip (3000 = 0.3%) as a percentage with trailing zeros trimmed.
    function _feePercent(uint24 fee) private pure returns (string memory) {
        uint256 whole = uint256(fee) / 10000;
        uint256 frac = uint256(fee) % 10000;
        if (frac == 0) return whole.toString();
        bytes memory f = bytes(frac.toString());
        bytes memory padded = new bytes(4);
        uint256 lead = 4 - f.length;
        for (uint256 i; i < 4; ++i) {
            padded[i] = i < lead ? bytes1("0") : f[i - lead];
        }
        uint256 end = 4;
        while (padded[end - 1] == bytes1("0")) {
            --end; // frac != 0 guarantees a non-zero digit
        }
        bytes memory trimmed = new bytes(end);
        for (uint256 i; i < end; ++i) {
            trimmed[i] = padded[i];
        }
        return string.concat(whole.toString(), ".", string(trimmed));
    }

    //
    // Internals
    //

    /// @dev `ownerOf` reverts for a burned id, the residue of every rebalance; that reads as "nobody". A dirty word is
    ///      rejected rather than masked, so it can never match a holder.
    function _ownerOf(uint256 tokenId) private view returns (address) {
        (bool ok, address owner, bool malformed) = StaticCallLib.safeAddrStrict(
            address(POSITION_MANAGER), abi.encodeCall(INonfungiblePositionManager.ownerOf, (tokenId))
        );
        return ok && !malformed ? owner : address(0);
    }

    /// @dev The base `_leg` plus the NFT id in `positionInstanceId` (an ephemeral per-item coordinate).
    function _row(
        INAVCalculator.Asset memory asset,
        uint256 amount,
        bytes memory positionId,
        PositionKind kind,
        uint256 tokenId
    ) private view returns (INAVCalculator.PositionBalance memory leg) {
        leg = _leg(asset, amount, false, positionId, kind);
        leg.positionInstanceId = bytes32(tokenId);
    }
}
