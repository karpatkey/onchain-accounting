// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {
    UniswapV3PositionVaultsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/UniswapV3PositionVaultsMetaBalanceAdapter.sol";
import {LiquidityAmounts} from "src/balances/MetaBalanceAdapters/uniswap/lib/LiquidityAmounts.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";
import {FixedPoint128} from "src/balances/MetaBalanceAdapters/uniswap/lib/FixedPoint128.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {NotAContract} from "src/errors.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {
    MockUniswapV3Pool,
    MockPositionManager,
    MockUniswapV3Factory
} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3Mocks.sol";
import {MockUniswapV3PositionVault} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3PositionVaultMocks.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";

/// @title UniswapV3PositionVaultsMetaBalanceAdapter unit tests (no fork)
/// @notice Every expected amount is recomputed here from the vault's raw state with the same Uniswap math the vault's
///         `redeem` runs: each NFT's liquidity floored to the holder's slice BEFORE it is valued, idle balances and
///         uncollected fees pro-rated and floored separately.
contract UniswapV3PositionVaultsMetaBalanceAdapterTest is Test {
    uint256 constant Q128 = FixedPoint128.Q128;
    int24 constant TICK = 100;

    // Vault A's main position: wide and in range, so both tokens carry real principal.
    uint256 constant POS_ID = 1;
    int24 constant POS_LO = -60_000;
    int24 constant POS_HI = 60_000;
    uint128 constant POS_LIQ = 1e18 + 5; // ≡ 6 (mod 7), so a 1/7 slice floors away most of a unit of liquidity

    // Vault A's ranged order: above the spot tick, so it holds token0 only.
    uint256 constant ORDER_ID = 2;
    int24 constant ORDER_LO = 600;
    int24 constant ORDER_HI = 1200;
    uint128 constant ORDER_LIQ = 5e17 + 3;

    // Vault B's position, in another pool.
    uint256 constant B_POS_ID = 3;
    uint128 constant B_POS_LIQ = 2e18;

    Mock_NAVCalculator nav;
    MockPositionManager npm;
    MockUniswapV3Factory factory;
    UniswapV3PositionVaultsMetaBalanceAdapter meta;

    Mock_ERC20 usdc; // token0
    Mock_ERC20 weth; // token1
    Mock_ERC20 dai; // registered, in neither pool
    MockUniswapV3Pool poolA; // USDC/WETH 0.05%
    MockUniswapV3Pool poolB; // USDC/WETH 0.3%
    MockUniswapV3PositionVault vaultA;
    MockUniswapV3PositionVault vaultB;
    uint160 sqrtP;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        nav = new Mock_NAVCalculator();
        npm = new MockPositionManager();
        factory = new MockUniswapV3Factory();
        npm.setFactory(address(factory));

        usdc = new Mock_ERC20("USDC", 6);
        weth = new Mock_ERC20("WETH", 18);
        dai = new Mock_ERC20("DAI", 18);
        nav.registerAsset(address(usdc), 6, "USDC");
        nav.registerAsset(address(weth), 18, "WETH");
        nav.registerAsset(address(dai), 18, "DAI");

        sqrtP = TickMath.getSqrtRatioAtTick(TICK);
        poolA = new MockUniswapV3Pool(address(usdc), address(weth), 500, 10);
        poolB = new MockUniswapV3Pool(address(usdc), address(weth), 3000, 60);
        poolA.setSlot0(sqrtP, TICK);
        poolB.setSlot0(sqrtP, TICK);
        factory.setPool(address(usdc), address(weth), 500, address(poolA));
        factory.setPool(address(usdc), address(weth), 3000, address(poolB));

        vaultA = new MockUniswapV3PositionVault("kpk USDC/WETH 0.05% Position Vault", address(poolA));
        vaultB = new MockUniswapV3PositionVault("kpk USDC/WETH 0.3% Position Vault", address(poolB));

        _mint(address(vaultA), POS_ID, address(usdc), 500, POS_LO, POS_HI, POS_LIQ, 0, 0, 1000, 2000);
        _mint(address(vaultA), ORDER_ID, address(usdc), 500, ORDER_LO, ORDER_HI, ORDER_LIQ, 0, 0, 300, 400);
        _mint(address(vaultB), B_POS_ID, address(usdc), 3000, -600, 600, B_POS_LIQ, 0, 0, 50, 60);
        _setPoolPosition(poolA, POS_LO, POS_HI, POS_LIQ, 0, 0, 1000, 2000);
        _setPoolPosition(poolA, ORDER_LO, ORDER_HI, ORDER_LIQ, 0, 0, 300, 400);
        _setPoolPosition(poolB, -600, 600, B_POS_LIQ, 0, 0, 50, 60);
        vaultA.setPositionManager(address(npm));
        vaultB.setPositionManager(address(npm));

        vaultA.setActiveTokenId(POS_ID);
        vaultA.setTotalSupply(11);
        vaultA.setBalance(alice, 3);
        vaultB.setActiveTokenId(B_POS_ID);
        vaultB.setTotalSupply(2);
        vaultB.setBalance(alice, 1);

        meta = new UniswapV3PositionVaultsMetaBalanceAdapter(address(npm), address(nav));
    }

    //
    // Helpers
    //

    /// @dev Mints an NFT whose token1 is always WETH; `token0` is a parameter so a test can mint one in a foreign pair.
    function _mint(
        address owner,
        uint256 id,
        address token0,
        uint24 fee,
        int24 lo,
        int24 hi,
        uint128 liq,
        uint256 last0,
        uint256 last1,
        uint128 owed0,
        uint128 owed1
    ) internal {
        npm.mint(
            owner,
            id,
            MockPositionManager.PositionData({
                token0: token0,
                token1: address(weth),
                fee: fee,
                tickLower: lo,
                tickUpper: hi,
                liquidity: liq,
                feeGrowthInside0LastX128: last0,
                feeGrowthInside1LastX128: last1,
                tokensOwed0: owed0,
                tokensOwed1: owed1
            })
        );
    }

    /// @dev Sets the pool-level position the position manager holds on `pool` for `[lo, hi]`: its liquidity, its
    ///      fee-growth checkpoint and the fees it holds for collection. Given the NFT's own figures it is what that NFT
    ///      alone on the range leaves there, so collecting it pays exactly its entitlement; tests set less to make
    ///      the cap bind, or more liquidity to stand for other NFTs on the range.
    function _setPoolPosition(
        MockUniswapV3Pool pool,
        int24 lo,
        int24 hi,
        uint128 liq,
        uint256 last0,
        uint256 last1,
        uint128 held0,
        uint128 held1
    ) internal {
        pool.setPosition(address(npm), lo, hi, MockUniswapV3Pool.PositionInfo(liq, last0, last1, held0, held1));
    }

    function _inst(address vault) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(vault)));
    }

    function _pair(address first, address second) internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](2);
        ins[0] = _inst(first);
        ins[1] = _inst(second);
    }

    function _legsA(address filter) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return meta.instancePositions(alice, _inst(address(vaultA)), filter);
    }

    /// @dev Token amounts from `floor(liq × s / S)` of liquidity in `[lo, hi]` at the spot price — the slice redeem
    ///      withdraws.
    function _slicePrincipal(int24 lo, int24 hi, uint128 liq, uint256 s, uint256 supply)
        internal
        view
        returns (uint256, uint256)
    {
        return LiquidityAmounts.getAmountsForLiquidity(
            sqrtP,
            TickMath.getSqrtRatioAtTick(lo),
            TickMath.getSqrtRatioAtTick(hi),
            uint128(Math.mulDiv(liq, s, supply))
        );
    }

    /// @dev Asserts a leg's value AND its full identity, so every value assertion also pins identity.
    function _assertLeg(
        INAVCalculator.PositionBalance memory leg,
        address vault,
        address token,
        uint256 amount,
        PositionKind kind
    ) internal view {
        assertEq(leg.balanceAsset.asset, token, "asset");
        assertEq(leg.amount, amount, "amount");
        assertEq(uint8(leg.positionKind), uint8(kind), "kind");
        assertEq(leg.balanceAdapter, address(meta), "balanceAdapter");
        assertFalse(leg.isDebt, "isDebt");
        assertFalse(leg.isLocked, "isLocked");
        assertEq(leg.protocolBrand, ProtocolIds.KPK, "brand");
        assertEq(leg.protocolId, ProtocolIds.KPK_AMM_VAULTS, "protocolId");
        assertEq(leg.protocolSubId, ProtocolIds.KPK_UNISWAP_V3_POSITION_VAULTS, "subId");
        assertEq(leg.positionId, abi.encode(vault), "positionId");
        assertEq(leg.positionInstanceId, bytes32(0), "positionInstanceId");
    }

    /// @dev Fee growth on poolA such that, over `[POS_LO, POS_HI]` with spot inside it, feeGrowthInside is
    ///      `(7⅓·Q128, 4·Q128)`: global `(10⅓, 7)` minus outside-lower `(1, 2)` minus outside-upper `(2, 1)`.
    function _setPoolAFeeGrowth() internal {
        poolA.setFeeGrowthGlobal(10 * Q128 + Q128 / 3, 7 * Q128);
        poolA.setTickFeeGrowth(POS_LO, Q128, 2 * Q128);
        poolA.setTickFeeGrowth(POS_HI, 2 * Q128, Q128);
    }

    /// @dev NFT 7: the main-position range with `last = (3, 1)·Q128` and tokensOwed `(11, 13)`. Under
    ///      {_setPoolAFeeGrowth} it has accrued `(4⅓·Q128, 3·Q128) × liquidity / Q128` since its last touch.
    uint256 constant GROWING_ID = 7;

    function _growingOwed() internal pure returns (uint256 owed0, uint256 owed1) {
        owed0 = Math.mulDiv(4 * Q128 + Q128 / 3, POS_LIQ, Q128) + 11;
        owed1 = 3 * uint256(POS_LIQ) + 13;
    }

    function _useGrowingPosition() internal {
        _mint(address(vaultA), GROWING_ID, address(usdc), 500, POS_LO, POS_HI, POS_LIQ, 3 * Q128, Q128, 11, 13);
        _setPoolPosition(poolA, POS_LO, POS_HI, POS_LIQ, 3 * Q128, Q128, 11, 13);
        _setPoolAFeeGrowth();
        vaultA.setActiveTokenId(GROWING_ID);
    }

    /// @dev A broken vault A must report no legs in either fan-out while vault B, in the same call, reports exactly
    ///      what it reports alone.
    function _assertVaultADroppedVaultBKept() internal {
        bytes memory bAlone = abi.encode(meta.instancePositions(alice, _inst(address(vaultB)), address(0)));
        assertEq(meta.instancePositions(alice, _inst(address(vaultB)), address(0)).length, 4, "vault B has 4 legs");

        bytes32[] memory both = _pair(address(vaultA), address(vaultB));
        assertEq(
            abi.encode(meta.getAdapterPositionsForInstances(alice, both, address(0))), bAlone, "ForInstances: B only"
        );
        nav.setMetaInstances(address(meta), both);
        assertEq(abi.encode(meta.getAdapterPositions(alice, address(0))), bAlone, "getAdapterPositions: B only");
    }

    //
    // Valuation
    //

    /// @notice A holder with no shares gets nothing, and the vault's pool is never read for them: the same vault
    ///         reverts for a holder that has shares.
    function test_zeroShares_returnsEmptyBeforeReadingThePool() public {
        vaultA.setPoolReverts(true);
        assertEq(meta.instancePositions(bob, _inst(address(vaultA)), address(0)).length, 0);

        vm.expectRevert(bytes("pool reverts"));
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
    }

    /// @notice Supplied is the value of `floor(liquidity × s / S)` — what redeem burns — not `floor(value(L) × s / S)`.
    ///         With L ≡ 6 (mod 7) and a 1/7 holding the two differ, and the adapter matches the floored slice.
    function test_positionOnly_suppliedValuesTheFlooredLiquiditySlice() public {
        vaultA.setTotalSupply(7);
        vaultA.setBalance(alice, 1);

        (uint256 slice0, uint256 slice1) = _slicePrincipal(POS_LO, POS_HI, POS_LIQ, 1, 7);
        (uint256 full0, uint256 full1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtP, TickMath.getSqrtRatioAtTick(POS_LO), TickMath.getSqrtRatioAtTick(POS_HI), POS_LIQ
        );
        assertTrue(slice0 != full0 / 7 || slice1 != full1 / 7, "fixture must separate the two roundings");

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 4);
        _assertLeg(p[0], address(vaultA), address(usdc), slice0, PositionKind.Supplied);
        _assertLeg(p[1], address(vaultA), address(weth), slice1, PositionKind.Supplied);
        _assertLeg(p[2], address(vaultA), address(usdc), Math.mulDiv(1000, 1, 7), PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(2000, 1, 7), PositionKind.Fees);
    }

    /// @notice Position + ranged order + idle: both NFTs' slices and fees are summed, idle is pro-rated per token.
    function test_positionOrderAndIdle_sumBothNftsAndProRateIdle() public {
        vaultA.setRangedOrder(ORDER_ID, true);
        uint256 idle0 = 123_456_789_012;
        uint256 idle1 = 987_654_321_098_765;
        usdc.mint(address(vaultA), idle0);
        weth.mint(address(vaultA), idle1);

        (uint256 pos0, uint256 pos1) = _slicePrincipal(POS_LO, POS_HI, POS_LIQ, 3, 11);
        (uint256 ord0, uint256 ord1) = _slicePrincipal(ORDER_LO, ORDER_HI, ORDER_LIQ, 3, 11);
        assertGt(ord0, 0, "the order contributes token0");
        assertEq(ord1, 0, "an order above spot holds no token1");

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 4);
        _assertLeg(p[0], address(vaultA), address(usdc), pos0 + ord0 + Math.mulDiv(idle0, 3, 11), PositionKind.Supplied);
        _assertLeg(p[1], address(vaultA), address(weth), pos1 + Math.mulDiv(idle1, 3, 11), PositionKind.Supplied);
        _assertLeg(p[2], address(vaultA), address(usdc), Math.mulDiv(1000 + 300, 3, 11), PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(2000 + 400, 3, 11), PositionKind.Fees);
    }

    /// @notice Fees on an in-range NFT are tokensOwed plus `(feeGrowthInside − feeGrowthInsideLast) × L / Q128`.
    function test_fees_includeAccruedFeeGrowthOnInRangeNft() public {
        _useGrowingPosition();
        (uint256 owed0, uint256 owed1) = _growingOwed();

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 4);
        _assertLeg(p[2], address(vaultA), address(usdc), Math.mulDiv(owed0, 3, 11), PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(owed1, 3, 11), PositionKind.Fees);
    }

    /// @notice An NFT with no liquidity adds no principal and only its tokensOwed as fees, even inside a range
    ///         with fee growth.
    function test_fees_zeroLiquidityNftContributesOnlyTokensOwed() public {
        _setPoolAFeeGrowth();
        _mint(address(vaultA), 8, address(usdc), 500, POS_LO, POS_HI, 0, 0, 0, 700, 900);
        vaultA.setActiveTokenId(0);
        vaultA.setRangedOrder(8, false);

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 2, "no Supplied legs");
        _assertLeg(p[0], address(vaultA), address(usdc), Math.mulDiv(700, 3, 11), PositionKind.Fees);
        _assertLeg(p[1], address(vaultA), address(weth), Math.mulDiv(900, 3, 11), PositionKind.Fees);
    }

    /// @notice Per token, Supplied + Fees never exceeds what `redeem(shares)` pays at the same price:
    ///         `slices + floor((idle + uncollected fees) × s / S)`. Idle0 ≡ 7 (mod 11) makes `idle0 × 3 mod 11 = 10`,
    ///         so the separately floored legs land exactly one unit under the payout.
    function test_legsNeverExceedRedeemPayout() public {
        _useGrowingPosition();
        vaultA.setRangedOrder(ORDER_ID, false);
        uint256 idle0 = 11 * 1e10 + 7;
        uint256 idle1 = 5e17 + 1;
        usdc.mint(address(vaultA), idle0);
        weth.mint(address(vaultA), idle1);

        (uint256 owed0, uint256 owed1) = _growingOwed();
        owed0 += 300; // the order's tokensOwed; its range [600, 1200] has no fee growth
        owed1 += 400;
        assertTrue(owed0 % 11 != 0, "fixture: fees must leave a remainder");

        (uint256 pos0, uint256 pos1) = _slicePrincipal(POS_LO, POS_HI, POS_LIQ, 3, 11);
        (uint256 ord0, uint256 ord1) = _slicePrincipal(ORDER_LO, ORDER_HI, ORDER_LIQ, 3, 11);
        uint256 payout0 = pos0 + ord0 + Math.mulDiv(idle0 + owed0, 3, 11);
        uint256 payout1 = pos1 + ord1 + Math.mulDiv(idle1 + owed1, 3, 11);

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        uint256 sum0;
        uint256 sum1;
        for (uint256 i; i < p.length; ++i) {
            if (p[i].balanceAsset.asset == address(usdc)) sum0 += p[i].amount;
            else sum1 += p[i].amount;
        }
        assertEq(payout0 - sum0, 1, "token0: one unit of rounding under the payout");
        assertLe(sum1, payout1, "token1 never over");
        assertLe(payout1 - sum1, 1, "token1 under by at most the rounding");
    }

    /// @notice The pool rounds fees once per update of the whole tick range, so it can hold less than the position
    ///         manager says the NFT is owed; collect pays the smaller figure, and so does the Fees leg.
    function test_fees_cappedByWhatThePoolPositionHolds() public {
        _setPoolPosition(poolA, POS_LO, POS_HI, POS_LIQ, 0, 0, 993, 2000);

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 4);
        _assertLeg(p[2], address(vaultA), address(usdc), Math.mulDiv(993, 3, 11), PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(2000, 3, 11), PositionKind.Fees);
    }

    /// @notice The cap is what the pool position holds once the NFT's collect has updated it: its recorded fees
    ///         plus its own accrual. Here it records 11 wei less of each token than the NFT (11, so the 3/11 holding
    ///         keeps the difference), and accrues the same.
    function test_fees_capCountsThePoolPositionsOwnAccrual() public {
        _useGrowingPosition();
        (uint256 owed0, uint256 owed1) = _growingOwed();
        _setPoolPosition(poolA, POS_LO, POS_HI, POS_LIQ, 3 * Q128, Q128, 0, 2);

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        _assertLeg(p[2], address(vaultA), address(usdc), Math.mulDiv(owed0 - 11, 3, 11), PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(owed1 - 11, 3, 11), PositionKind.Fees);
    }

    /// @notice Two vault NFTs on one tick range draw on one pool position: the order gets only what the position's
    ///         collect left. Capping each NFT on its own would report 1000 + 300 of token0.
    function test_fees_twoNftsOnOneRangeShareThePoolHolding() public {
        _mint(address(vaultA), 9, address(usdc), 500, POS_LO, POS_HI, ORDER_LIQ, 0, 0, 300, 400);
        vaultA.setRangedOrder(9, true);
        _setPoolPosition(poolA, POS_LO, POS_HI, POS_LIQ + ORDER_LIQ, 0, 0, 1100, 2400);

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 4);
        _assertLeg(p[2], address(vaultA), address(usdc), Math.mulDiv(1000 + 100, 3, 11), PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(2000 + 400, 3, 11), PositionKind.Fees);
    }

    /// @notice On a shared range the collects run in redeem's order. The position NFT has no liquidity, so its
    ///         collect updates nothing and is capped at what the pool position records. The order's collect then
    ///         updates the pool position, adding the accrual over the pool position's WHOLE liquidity.
    function test_fees_sharedRangeAccruesAtTheFirstCollectThatUpdates() public {
        _setPoolAFeeGrowth(); // feeGrowthInside over [POS_LO, POS_HI] = (7⅓·Q128, 4·Q128)
        _mint(address(vaultA), 10, address(usdc), 500, POS_LO, POS_HI, 0, 0, 0, 800, 900);
        _mint(address(vaultA), 11, address(usdc), 500, POS_LO, POS_HI, 6, 7 * Q128, 4 * Q128, 50, 60);
        vaultA.setActiveTokenId(10);
        vaultA.setRangedOrder(11, true);
        // Idle balances keep both Supplied legs, whose principal slices are dust here, so the Fees legs sit at 2, 3.
        usdc.mint(address(vaultA), 1e9);
        weth.mint(address(vaultA), 1e18);
        // The pool position has 3000 of liquidity (other NFTs too) and last (7, 4)·Q128.
        _setPoolPosition(poolA, POS_LO, POS_HI, 3000, 7 * Q128, 4 * Q128, 720, 950);
        uint256 orderAccrued0 = Math.mulDiv(Q128 / 3, 6, Q128);
        uint256 poolAccrued0 = Math.mulDiv(Q128 / 3, 3000, Q128);
        assertGt(poolAccrued0, 50 + orderAccrued0, "fixture: the update covers the order's whole entitlement");

        // NFT 10: min(800, 720) = 720 and min(900, 950) = 900. NFT 11 then updates and collects from what is left:
        // min(50 + orderAccrued0, 0 + poolAccrued0) and min(60, 50 + 0). Accruing at NFT 10 instead would let it
        // take 800, and using the order's own liquidity for the update would leave the order orderAccrued0.
        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        _assertLeg(
            p[2], address(vaultA), address(usdc), Math.mulDiv(720 + 50 + orderAccrued0, 3, 11), PositionKind.Fees
        );
        _assertLeg(p[3], address(vaultA), address(weth), Math.mulDiv(900 + 50, 3, 11), PositionKind.Fees);
    }

    /// @notice A holder without INVESTOR can neither redeem nor transfer out, so every leg is locked; the amounts
    ///         are unchanged, and a re-grant unlocks them.
    function test_revokedInvestor_locksEveryLegAtTheSameAmounts() public {
        vaultA.setRangedOrder(ORDER_ID, true);
        INAVCalculator.PositionBalance[] memory open = _legsA(address(0));

        vaultA.setRevoked(alice, true);
        INAVCalculator.PositionBalance[] memory locked = _legsA(address(0));
        assertEq(locked.length, open.length);
        for (uint256 i; i < locked.length; ++i) {
            assertTrue(locked[i].isLocked, "locked");
            locked[i].isLocked = false;
            assertEq(abi.encode(locked[i]), abi.encode(open[i]), "only isLocked differs");
        }

        vaultA.setRevoked(alice, false);
        assertEq(abi.encode(_legsA(address(0))), abi.encode(open), "a re-grant unlocks");
    }

    //
    // assetFilter and registration
    //

    function test_assetFilter_token0Only() public {
        vaultA.setRangedOrder(ORDER_ID, true);
        INAVCalculator.PositionBalance[] memory all = _legsA(address(0));
        INAVCalculator.PositionBalance[] memory p = _legsA(address(usdc));
        assertEq(p.length, 2);
        _assertLeg(p[0], address(vaultA), address(usdc), all[0].amount, PositionKind.Supplied);
        _assertLeg(p[1], address(vaultA), address(usdc), all[2].amount, PositionKind.Fees);
    }

    function test_assetFilter_token1Only() public {
        vaultA.setRangedOrder(ORDER_ID, true);
        INAVCalculator.PositionBalance[] memory all = _legsA(address(0));
        INAVCalculator.PositionBalance[] memory p = _legsA(address(weth));
        assertEq(p.length, 2);
        _assertLeg(p[0], address(vaultA), address(weth), all[1].amount, PositionKind.Supplied);
        _assertLeg(p[1], address(vaultA), address(weth), all[3].amount, PositionKind.Fees);
    }

    function test_assetFilter_unrelatedToken_empty() public view {
        assertEq(_legsA(address(dai)).length, 0);
    }

    /// @notice A share is a claim on both tokens, so either one unregistered empties the instance — whatever the
    ///         filter asks for.
    function test_unregisteredToken_emptiesInstance() public {
        nav.unregisterAssetHelper(address(weth));
        assertEq(_legsA(address(0)).length, 0, "token1 unregistered");
        assertEq(_legsA(address(usdc)).length, 0, "token1 unregistered, token0 filter");

        nav.registerAsset(address(weth), 18, "WETH");
        nav.unregisterAssetHelper(address(usdc));
        assertEq(_legsA(address(0)).length, 0, "token0 unregistered");
        assertEq(_legsA(address(weth)).length, 0, "token0 unregistered, token1 filter");
    }

    //
    // Verification failures: exact error per instance, isolated in the fan-out
    //

    function test_bothVaultsReport_whenHealthy() public {
        nav.setMetaInstances(address(meta), _pair(address(vaultA), address(vaultB)));
        INAVCalculator.PositionBalance[] memory p = meta.getAdapterPositions(alice, address(0));
        assertEq(p.length, 8);
        assertEq(p[0].positionId, abi.encode(address(vaultA)));
        assertEq(p[4].positionId, abi.encode(address(vaultB)));
    }

    /// @notice A pool imitating the canonical one's tokens and fee is rejected: the factory maps them to poolA.
    function test_revert_nonCanonicalPool() public {
        MockUniswapV3Pool imposter = new MockUniswapV3Pool(address(usdc), address(weth), 500, 10);
        imposter.setSlot0(sqrtP, TICK);
        vaultA.setPool(address(imposter));

        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.NonCanonicalPool.selector, address(vaultA), address(imposter)
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    function test_revert_positionNftNotOwnedByVault() public {
        npm.setOwner(POS_ID, bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.UnverifiedVaultPosition.selector, address(vaultA), POS_ID
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    function test_revert_orderNftNotOwnedByVault() public {
        vaultA.setRangedOrder(ORDER_ID, true);
        npm.setOwner(ORDER_ID, bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.UnverifiedVaultPosition.selector, address(vaultA), ORDER_ID
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    /// @notice An NFT the vault does own, but in the same pair at another fee tier.
    function test_revert_nftInAnotherFeeTier() public {
        _mint(address(vaultA), 5, address(usdc), 3000, -600, 600, 1e18, 0, 0, 0, 0);
        vaultA.setActiveTokenId(5);
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.UnverifiedVaultPosition.selector, address(vaultA), 5
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    /// @notice An NFT the vault does own, at the same fee, but in another pair.
    function test_revert_nftInAnotherPair() public {
        _mint(address(vaultA), 6, address(dai), 500, -600, 600, 1e18, 0, 0, 0, 0);
        vaultA.setRangedOrder(6, true);
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.UnverifiedVaultPosition.selector, address(vaultA), 6
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    /// @notice One NFT named as both position and ranged order would be counted twice.
    function test_revert_sameNftAsPositionAndOrder() public {
        vaultA.setRangedOrder(POS_ID, true);
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.UnverifiedVaultPosition.selector, address(vaultA), POS_ID
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    /// @notice A vault on another position manager: redeem would collect there, not where ownership is checked.
    function test_revert_foreignPositionManager() public {
        MockPositionManager otherNpm = new MockPositionManager();
        vaultA.setPositionManager(address(otherNpm));
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.ForeignPositionManager.selector,
                address(vaultA),
                address(otherNpm)
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
        assertEq(meta.underlyingAssetsSupportedForInstances(_pair(address(vaultA), address(vaultB))).length, 2);
    }

    function test_revert_sharesExceedSupply() public {
        vaultA.setBalance(alice, 12);
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3PositionVaultsMetaBalanceAdapter.SharesExceedSupply.selector, address(vaultA), 12, 11
            )
        );
        meta.instancePositions(alice, _inst(address(vaultA)), address(0));
        _assertVaultADroppedVaultBKept();
    }

    //
    // Identity, enumeration, labels
    //

    /// @notice Leg order Supplied0, Supplied1, Fees0, Fees1 with the full identity on each, in the full fixture.
    function test_identity_everyLeg_andProtocolName() public {
        _useGrowingPosition();
        vaultA.setRangedOrder(ORDER_ID, true);
        usdc.mint(address(vaultA), 1e9);
        weth.mint(address(vaultA), 1e18);

        INAVCalculator.PositionBalance[] memory p = _legsA(address(0));
        assertEq(p.length, 4);
        _assertLeg(p[0], address(vaultA), address(usdc), p[0].amount, PositionKind.Supplied);
        _assertLeg(p[1], address(vaultA), address(weth), p[1].amount, PositionKind.Supplied);
        _assertLeg(p[2], address(vaultA), address(usdc), p[2].amount, PositionKind.Fees);
        _assertLeg(p[3], address(vaultA), address(weth), p[3].amount, PositionKind.Fees);
        assertEq(p[0].balanceAsset.symbol, "USDC");
        assertEq(p[1].balanceAsset.decimals, 18);
        assertEq(meta.protocolName(), "kpk AMM Vaults");
    }

    /// @notice Assets are the verified pool's two tokens; a vault whose pool fails the canonical check contributes none.
    function test_underlyingAssets() public {
        nav.setMetaInstances(address(meta), _pair(address(vaultA), address(vaultB)));
        address[] memory all = meta.underlyingAssetsSupported();
        assertEq(all.length, 4);
        assertEq(all[0], address(usdc));
        assertEq(all[1], address(weth));
        assertEq(all[2], address(usdc));
        assertEq(all[3], address(weth));

        bytes32[] memory one = new bytes32[](1);
        one[0] = _inst(address(vaultA));
        address[] memory a = meta.underlyingAssetsSupportedForInstances(one);
        assertEq(a.length, 2);
        assertEq(a[0], address(usdc));
        assertEq(a[1], address(weth));

        vaultA.setPool(address(new MockUniswapV3Pool(address(dai), address(weth), 500, 10)));
        assertEq(meta.underlyingAssetsSupportedForInstances(one).length, 0, "non-canonical pool: no assets");
    }

    function test_positionIds_oneVaultAddressPerInstance() public {
        nav.setMetaInstances(address(meta), _pair(address(vaultA), address(vaultB)));
        bytes[] memory ids = meta.positionIds();
        assertEq(ids.length, 2);
        assertEq(ids[0], abi.encode(address(vaultA)));
        assertEq(ids[1], abi.encode(address(vaultB)));
    }

    function test_positionLabels() public view {
        string[] memory labels = meta.positionLabels(abi.encode(address(vaultA)));
        assertEq(labels.length, 2);
        assertEq(labels[0], "Vault");
        assertEq(labels[1], "kpk USDC/WETH 0.05% Position Vault");
    }

    function test_positionLabels_malformedPositionId_empty() public view {
        bytes memory word = abi.encode(address(vaultA));
        bytes memory short = new bytes(31);
        for (uint256 i; i < 31; ++i) {
            short[i] = word[i + 1];
        }
        assertEq(meta.positionLabels(short).length, 0, "31 bytes");
        assertEq(
            meta.positionLabels(abi.encode(uint256(uint160(address(vaultA))) | (uint256(1) << 200))).length,
            0,
            "dirty high bits"
        );
    }

    //
    // Constructor
    //

    function test_constructor_pinsPositionManagerAndItsFactory() public view {
        assertEq(meta.POSITION_MANAGER(), address(npm));
        assertEq(meta.FACTORY(), address(factory));
    }

    function test_constructor_rejectsNonContractPositionManager() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new UniswapV3PositionVaultsMetaBalanceAdapter(makeAddr("eoa"), address(nav));
    }

    function test_constructor_rejectsNonContractFactory() public {
        MockPositionManager npm2 = new MockPositionManager();
        npm2.setFactory(makeAddr("factory-eoa"));
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "Factory"));
        new UniswapV3PositionVaultsMetaBalanceAdapter(address(npm2), address(nav));
    }
}
