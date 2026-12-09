// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {
    UniswapV4SicklePoolsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/vfat/UniswapV4SicklePoolsMetaBalanceAdapter.sol";
import {V4PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {IPoolKeyRegistry} from "src/balances/MetaBalanceAdapters/uniswap/v4/IPoolKeyRegistry.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {SickleHeldPositions} from "src/balances/MetaBalanceAdapters/vfat/SickleHeldPositions.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";
import {LiquidityAmounts} from "src/balances/MetaBalanceAdapters/uniswap/lib/LiquidityAmounts.sol";
import {FixedPoint128} from "src/balances/MetaBalanceAdapters/uniswap/lib/FixedPoint128.sol";

import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {IPositionEnumerable} from "src/balances/IPositionEnumerable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {NotAContract} from "src/errors.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {MockToken} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3Mocks.sol";
import {
    MockV4PoolManager,
    MockV4PositionManager
} from "test/balances/MetaBalanceAdapters/uniswap/v4/UniswapV4Mocks.sol";
import {MockSickle, MockSickleFactory} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @notice An index-shaped contract reporting a chosen storage generation, for the constructor's version check.
contract IndexVersionStub {
    address public immutable POSITION_MANAGER;
    address public immutable SICKLE_FACTORY;
    uint256 public immutable INDEX_VERSION;

    constructor(address positionManager, address sickleFactory, uint256 version) {
        POSITION_MANAGER = positionManager;
        SICKLE_FACTORY = sickleFactory;
        INDEX_VERSION = version;
    }
}

/// @title UniswapV4SicklePoolsMetaBalanceAdapter unit tests (no fork)
/// @notice Covers what the fork suite cannot reach deterministically: the exact `positionId` bytes and identity
///         fields, consented discovery (gifts and strangers cannot move valuation), the re-verification of every
///         filed id, the remove-liquidity hook gate, the shared per-instance budget, the native-currency mapping,
///         `assetFilter`, the both-currencies-registered gate, the `coverage` completeness rule, the PoolKey
///         registry, and cold gas at the budget. Valuation shape is asserted against the same Uniswap math the
///         adapter links; the INDEPENDENT recompute lives in the fork suite, against real chain state.
contract UniswapV4SicklePoolsMetaBalanceAdapterTest is Test {
    address internal constant ERC7528_NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    Mock_NAVCalculator internal nav;
    MockV4PositionManager internal posm;
    MockV4PoolManager internal poolManager;
    MockSickleFactory internal factory;
    V4PositionIndex internal index;
    UniswapV4SicklePoolsMetaBalanceAdapter internal meta;

    MockToken internal usdg;
    MockToken internal metaToken;
    MockToken internal unregistered;

    address internal safe = makeAddr("safe");
    address internal stranger = makeAddr("stranger");
    address internal sickle;

    PoolKey internal keyA; // USDG/META 0.3% — the ordinary two-ERC20 pool
    PoolKey internal keyB; // native ETH/USDG — currency0 is address(0)
    PoolKey internal keyC; // USDG/<unregistered> — the registry-gate pool
    bytes32 internal poolA;
    bytes32 internal poolB;
    bytes32 internal poolC;

    int24 internal constant TICK_LOWER = -60;
    int24 internal constant TICK_UPPER = 60;
    uint128 internal constant LIQ_A = 1e12;
    uint128 internal constant LIQ_B = 2e12;
    uint128 internal constant LIQ_C = 3e12;
    /// @dev Q128/1000 of fee growth over L of liquidity is exactly L/1000 raw tokens, which keeps the expectations
    ///      readable without weakening them: they are still computed, never typed in.
    uint256 internal constant FEE_GROWTH = FixedPoint128.Q128 / 1000;

    uint256 internal constant ID_SAFE_A = 11; // held by the Safe itself, pool A
    uint256 internal constant ID_SICKLE_A = 12; // held by the Sickle, pool A
    uint256 internal constant ID_SICKLE_B = 13; // held by the Sickle, native pool B
    uint256 internal constant ID_SICKLE_C = 14; // held by the Sickle, unregistered-currency pool C
    uint256 internal constant ID_STALE = 15; // filed under the Sickle, then transferred away
    uint256 internal constant ID_BURNED = 16; // filed under the Sickle, then burned

    function setUp() public {
        nav = new Mock_NAVCalculator();
        posm = new MockV4PositionManager();
        poolManager = new MockV4PoolManager();
        factory = new MockSickleFactory();
        index = new V4PositionIndex(address(posm), address(factory));

        sickle = address(new MockSickle(safe));
        factory.setSickle(safe, sickle);

        usdg = new MockToken("USDG", 6);
        metaToken = new MockToken("META", 18);
        unregistered = new MockToken("NOPE", 18);
        nav.registerAsset(address(usdg), 6, "USDG");
        nav.registerAsset(address(metaToken), 18, "META");
        nav.registerAsset(ERC7528_NATIVE, 18, "ETH");

        keyA = PoolKey(address(usdg), address(metaToken), 3000, 60, address(0));
        keyB = PoolKey(address(0), address(usdg), 3000, 60, address(0));
        keyC = PoolKey(address(usdg), address(unregistered), 500, 10, address(0));
        poolA = keccak256(abi.encode(keyA));
        poolB = keccak256(abi.encode(keyB));
        poolC = keccak256(abi.encode(keyC));

        meta = new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), address(poolManager), address(index), address(nav), address(factory)
        );
        bytes32[] memory governed = new bytes32[](3);
        governed[0] = poolA;
        governed[1] = poolB;
        governed[2] = poolC;
        nav.setMetaInstances(address(meta), governed);

        _mintAndSeed(safe, ID_SAFE_A, keyA, LIQ_A);
        _mintAndSeed(sickle, ID_SICKLE_A, keyA, LIQ_A);
        _mintAndSeed(sickle, ID_SICKLE_B, keyB, LIQ_B);
        _mintAndSeed(sickle, ID_SICKLE_C, keyC, LIQ_C);
        _mintAndSeed(sickle, ID_STALE, keyA, LIQ_A);
        _mintAndSeed(sickle, ID_BURNED, keyA, LIQ_A);

        _file(safe, safe, _ids1(ID_SAFE_A));
        uint256[] memory held = new uint256[](5);
        held[0] = ID_SICKLE_A;
        held[1] = ID_SICKLE_B;
        held[2] = ID_SICKLE_C;
        held[3] = ID_STALE;
        held[4] = ID_BURNED;
        // The Safe files for its Sickle: it is the Sickle's verified owner.
        _file(safe, sickle, held);

        // Now make two of the Sickle's filed entries dead, exactly as a vfat rebalance does.
        posm.transfer(sickle, stranger, ID_STALE);
        posm.burn(ID_BURNED);
    }

    //
    // Helpers
    //

    /// @dev Mints one position over [-60, 60] and seeds the PoolManager words the adapter will read for it.
    function _mintAndSeed(address holder, uint256 tokenId, PoolKey memory key, uint128 liq) internal {
        _mintAndSeedAt(holder, tokenId, key, liq, liq, TICK_LOWER, TICK_UPPER);
    }

    /// @dev `posmLiq` is what the PositionManager reports, `poolLiq` what the PoolManager's position slot holds; they
    ///      differ only where a test needs to tell which one the adapter reads.
    function _mintAndSeedAt(
        address holder,
        uint256 tokenId,
        PoolKey memory key,
        uint128 posmLiq,
        uint128 poolLiq,
        int24 tickLower,
        int24 tickUpper
    ) internal {
        bytes32 poolId = keccak256(abi.encode(key));
        posm.mint(holder, tokenId, key, tickLower, tickUpper, posmLiq);
        // Current tick 0 sits inside every range used here, so both principal legs are non-zero.
        poolManager.setPool(poolId, TickMath.getSqrtRatioAtTick(0), 0, FEE_GROWTH, FEE_GROWTH);
        poolManager.setTick(poolId, tickLower, 0, 0);
        poolManager.setTick(poolId, tickUpper, 0, 0);
        poolManager.setPosition(poolId, address(posm), tickLower, tickUpper, bytes32(tokenId), poolLiq, 0, 0);
    }

    function _file(address caller, address holder, uint256[] memory ids) internal {
        vm.prank(caller);
        index.file(holder, ids);
    }

    function _ids1(uint256 id) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = id;
    }

    function _one(bytes32 instance) internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = instance;
    }

    function _govern(bytes32 instance) internal {
        nav.setMetaInstances(address(meta), _one(instance));
    }

    /// @dev A fresh Safe with an admitted Sickle of its own.
    function _fund(string memory name) internal returns (address fund, address fundSickle) {
        fund = makeAddr(name);
        fundSickle = address(new MockSickle(fund));
        factory.setSickle(fund, fundSickle);
    }

    function _positions(address account, bytes32 instance, address assetFilter)
        internal
        view
        returns (INAVCalculator.PositionBalance[] memory)
    {
        return meta.getAdapterPositionsForInstances(account, _one(instance), assetFilter);
    }

    function _expected(uint128 liq) internal pure returns (uint256 amount0, uint256 amount1, uint256 fee) {
        (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(
            TickMath.getSqrtRatioAtTick(0),
            TickMath.getSqrtRatioAtTick(TICK_LOWER),
            TickMath.getSqrtRatioAtTick(TICK_UPPER),
            liq
        );
        fee = Math.mulDiv(FEE_GROWTH, liq, FixedPoint128.Q128);
    }

    function _assertCoverage(address account, uint256 valued, uint256 held, uint256 dismissed) internal view {
        (uint256 v, uint256 h, uint256 d) = meta.coverage(account);
        assertEq(v, valued, "coverage.valued");
        assertEq(h, held, "coverage.held");
        assertEq(d, dismissed, "coverage.dismissed");
    }

    function _sum(INAVCalculator.PositionBalance[] memory p) internal pure returns (uint256 total) {
        for (uint256 i; i < p.length; ++i) {
            total += p[i].amount;
        }
    }

    //
    // Identity
    //

    function test_supportsInterface() public view {
        assertTrue(meta.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(meta.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(meta.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(meta.supportsInterface(type(IPositionEnumerable).interfaceId));
        assertTrue(meta.supportsInterface(type(IERC165).interfaceId));
        assertTrue(meta.supportsInterface(type(IPoolKeyRegistry).interfaceId), "successors discover the key store");
        assertFalse(meta.supportsInterface(bytes4(0xdeadbeef)));
    }

    /// @notice positionId is the RAW pool id, not an address encoding — the override the base's default would break.
    function test_identityAndExactPositionIdBytes() public view {
        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        assertGt(p.length, 0, "the Safe and its Sickle both hold pool-A positions");
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].positionId, abi.encode(poolA), "positionId == abi.encode(bytes32 poolId)");
            assertEq(p[i].positionId.length, 32, "exactly one word");
            assertEq(p[i].protocolBrand, ProtocolIds.UNISWAP);
            assertEq(p[i].protocolId, ProtocolIds.UNISWAP_V4);
            assertEq(p[i].protocolSubId, ProtocolIds.UNISWAP_V4);
            assertEq(p[i].balanceAdapter, address(meta));
            assertFalse(p[i].isDebt);
            assertFalse(p[i].isLocked, "LP principal and unclaimed fees are always withdrawable");
            assertTrue(p[i].positionInstanceId != bytes32(0), "the NFT id rides in positionInstanceId");
        }
    }

    function test_protocolNameIsDerived() public view {
        assertEq(meta.protocolName(), "Uniswap V4");
    }

    /// @notice {IPositionEnumerable} requires byte-identity between the enumeration and what is emitted.
    function test_positionIdsAreByteIdenticalToEmitted() public {
        bytes32[] memory ins = new bytes32[](2);
        ins[0] = poolA;
        ins[1] = poolB;
        nav.setMetaInstances(address(meta), ins);

        bytes[] memory ids = meta.positionIds();
        assertEq(ids.length, 2);
        assertEq(ids[0], abi.encode(poolA));
        assertEq(ids[1], abi.encode(poolB));

        INAVCalculator.PositionBalance[] memory p = meta.getAdapterPositions(safe, address(0));
        assertGt(p.length, 0);
        for (uint256 i; i < p.length; ++i) {
            bool matched =
                keccak256(p[i].positionId) == keccak256(ids[0]) || keccak256(p[i].positionId) == keccak256(ids[1]);
            assertTrue(matched, "every emitted positionId appears in positionIds()");
        }
    }

    //
    // Filed ids are re-verified
    //

    /// @notice A filed id whose owner moved on contributes nothing — the entry is still filed, and still skipped.
    function test_staleIndexEntryIsSkipped() public view {
        (, bool filed,) = index.entryOf(sickle, ID_STALE);
        assertTrue(filed, "the dead entry is still on file");
        assertEq(posm.ownerOf(ID_STALE), stranger);

        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        assertEq(p.length, 8, "only the two live pool-A positions");
        for (uint256 i; i < p.length; ++i) {
            assertTrue(p[i].positionInstanceId != bytes32(ID_STALE), "a transferred position is not valued");
        }
    }

    /// @notice A burned id (the residue of every rebalance) makes `ownerOf` revert, which must be absorbed.
    function test_burnedIndexEntryIsSkipped() public view {
        (, bool filed,) = index.entryOf(sickle, ID_BURNED);
        assertTrue(filed);
        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        for (uint256 i; i < p.length; ++i) {
            assertTrue(p[i].positionInstanceId != bytes32(ID_BURNED), "a burned position is not valued");
        }
    }

    /// @notice The pool id is re-derived from the position's own PoolKey, never taken from the bucket it sits in:
    ///         an id whose key no longer hashes to the instance contributes nothing.
    function test_poolIdIsReDerivedNotTakenFromTheBucket() public {
        // Re-point the filed pool-A position's key at pool B; it stays filed in pool A's bucket.
        posm.mint(sickle, ID_SICKLE_A, keyB, TICK_LOWER, TICK_UPPER, LIQ_A);
        (bytes32 bucket, bool filed,) = index.entryOf(sickle, ID_SICKLE_A);
        assertTrue(filed);
        assertEq(bucket, poolA);

        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        for (uint256 i; i < p.length; ++i) {
            assertTrue(p[i].positionInstanceId != bytes32(ID_SICKLE_A), "a key that hashes elsewhere is not valued");
        }
        assertEq(meta.instanceValued(safe, poolA), 1, "only the Safe's own position remains");
    }

    //
    // Consent: third parties cannot move valuation
    //

    function test_strangerCannotFileIntoTheSicklesBuckets() public {
        _mintAndSeed(sickle, 700, keyA, 1);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        _file(stranger, sickle, _ids1(700));
    }

    /// @notice 100 dust positions gifted into the governed pool leave valuation exactly as it was; they only open a
    ///         coverage gap, which one consented `dismiss` closes.
    function test_giftedDustLeavesValuationUnchanged_andDismissClosesTheGap() public {
        (address fund, address fundSickle) = _fund("gifted fund");
        _govern(poolA);
        _mintAndSeed(fundSickle, 9000, keyA, LIQ_A);
        _file(fund, fundSickle, _ids1(9000));

        INAVCalculator.PositionBalance[] memory before = _positions(fund, poolA, address(0));
        assertEq(before.length, 4);
        _assertCoverage(fund, 1, 1, 0);

        uint256[] memory dust = new uint256[](100);
        for (uint256 i; i < 100; ++i) {
            dust[i] = 9100 + i;
            _mintAndSeed(fundSickle, dust[i], keyA, 1);
        }
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, fundSickle));
        _file(stranger, fundSickle, dust);

        INAVCalculator.PositionBalance[] memory afterGift = _positions(fund, poolA, address(0));
        assertEq(afterGift.length, before.length, "no gifted position is walked");
        assertEq(_sum(afterGift), _sum(before), "valuation is unchanged");
        assertEq(afterGift[0].positionInstanceId, bytes32(uint256(9000)));
        _assertCoverage(fund, 1, 101, 0);

        vm.prank(fund);
        index.dismiss(fundSickle, dust);
        _assertCoverage(fund, 1, 101, 100);
        assertEq(_sum(_positions(fund, poolA, address(0))), _sum(before), "dismissal does not touch valuation");
    }

    /// @notice The round-2 coverage bug: a dismissed gift later leaves the Sickle, nobody calls `undismiss`, and a
    ///         re-centre mints a position nobody files. A stored dismissal count would still offset the gift and read
    ///         complete; counting only dismissed ids still held shows the unfiled position as the gap it is.
    function test_staleDismissalCannotHideALaterUnfiledPosition() public {
        (address fund, address fundSickle) = _fund("stale dismissal");
        _govern(poolA);
        _mintAndSeed(fundSickle, 9000, keyA, LIQ_A); // R, the fund's position
        _file(fund, fundSickle, _ids1(9000));
        _mintAndSeed(fundSickle, 9001, keyA, 1); // G, a gift
        vm.prank(fund);
        index.dismiss(fundSickle, _ids1(9001));
        _assertCoverage(fund, 1, 2, 1);

        posm.transfer(fundSickle, stranger, 9001); // G leaves; nobody undismisses it
        _mintAndSeed(fundSickle, 9002, keyA, LIQ_A); // R2, a re-centre nobody filed

        assertEq(index.dismissedIds(fundSickle).length, 1, "the stale dismissal is still listed");
        _assertCoverage(fund, 1, 2, 0);
        (uint256 v, uint256 h, uint256 d) = meta.coverage(fund);
        assertLt(v + d, h, "the unfiled re-centre reads as a gap");
    }

    //
    // Hook gate
    //

    /// @notice A hook that can act on removal (bit 9, 8 or 0) makes pool maths an unreliable withdrawal value: the
    ///         position is not valued and shows as a coverage gap. Swap/initialise-only hooks are valued.
    function test_removeLiquidityHooksAreNotValued() public {
        uint160[4] memory gated = [uint160(1 << 9), uint160(1 << 8), uint160(1 << 0), uint160((1 << 9) | (1 << 7))];
        for (uint256 i; i < gated.length; ++i) {
            (bool valued, uint256 rows) = _hookedPosition(address(gated[i]), 4000 + i);
            assertFalse(valued, "a remove-liquidity hook is not valued");
            assertEq(rows, 0);
        }

        // beforeSwap only, and the 4663 Fables hook's beforeInitialize|beforeSwap (low bits 0x2080).
        uint160[2] memory open = [uint160(1 << 7), (uint160(0x5eb8) << 144) | 0x2080];
        for (uint256 i; i < open.length; ++i) {
            (bool valued, uint256 rows) = _hookedPosition(address(open[i]), 4100 + i);
            assertTrue(valued, "a hook that leaves the withdrawal path alone is valued");
            assertEq(rows, 4);
        }
    }

    /// @dev A position held by a fresh account in a USDG/META pool under `hooks`, filed and governed.
    function _hookedPosition(address hooks, uint256 tokenId) internal returns (bool valued, uint256 rows) {
        address holder = makeAddr(string.concat("hooked ", vm.toString(tokenId)));
        PoolKey memory key = PoolKey(address(usdg), address(metaToken), 3000, 60, hooks);
        bytes32 poolId = keccak256(abi.encode(key));
        _mintAndSeed(holder, tokenId, key, LIQ_A);
        _file(holder, holder, _ids1(tokenId));
        _govern(poolId);

        rows = _positions(holder, poolId, address(0)).length;
        (uint256 v, uint256 held,) = meta.coverage(holder);
        assertEq(held, 1);
        valued = v == 1;
        assertEq(meta.instanceValued(holder, poolId), v);
    }

    //
    // Holders and the shared budget
    //

    /// @notice Both the account and its Sickle are reported, account rows first; a Sickle asked about directly is
    ///         its own holder.
    function test_bothHoldersAreReported_accountRowsFirst() public view {
        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        assertEq(p.length, 8);
        for (uint256 i; i < 4; ++i) {
            assertEq(p[i].positionInstanceId, bytes32(ID_SAFE_A), "the account's own position first");
            assertEq(p[i + 4].positionInstanceId, bytes32(ID_SICKLE_A), "then the Sickle's");
        }

        INAVCalculator.PositionBalance[] memory direct = _positions(sickle, poolA, address(0));
        assertEq(direct.length, 4);
        for (uint256 i; i < direct.length; ++i) {
            assertEq(direct[i].positionInstanceId, bytes32(ID_SICKLE_A), "a Sickle has no Sickle of its own");
        }
    }

    /// @notice A Sickle bucket at the full budget leaves nothing for the account: the account's filed position is not
    ///         walked, and coverage says so instead of reading complete.
    function test_fullSickleBucketStarvesTheAccount_andCoverageShowsIt() public {
        (address fund, address fundSickle) = _fund("full fund");
        _govern(poolA);
        uint256 budget = meta.INSTANCE_BUDGET();
        uint256[] memory ids = new uint256[](budget);
        for (uint256 i; i < budget; ++i) {
            ids[i] = 5000 + i;
            _mintAndSeed(fundSickle, ids[i], keyA, LIQ_A);
        }
        _file(fund, fundSickle, ids);
        _mintAndSeed(fund, 5999, keyA, LIQ_A);
        _file(fund, fund, _ids1(5999));

        INAVCalculator.PositionBalance[] memory p = _positions(fund, poolA, address(0));
        assertEq(p.length, budget * 4);
        for (uint256 i; i < p.length; ++i) {
            assertTrue(p[i].positionInstanceId != bytes32(uint256(5999)), "the account is past the budget");
        }
        _assertCoverage(fund, budget, budget + 1, 0);
    }

    //
    // Coverage completeness
    //

    /// @notice The setUp book: three valued (Safe A, Sickle A, Sickle B); Sickle C is held but its currency is not
    ///         registered, so it is a gap. An unfiled mint widens the gap.
    function test_coverageCountsOnlyWhatValuationValues() public {
        _assertCoverage(safe, 3, 4, 0);
        assertEq(meta.instanceValued(safe, poolA), 2);
        assertEq(meta.instanceValued(safe, poolB), 1);
        assertEq(meta.instanceValued(safe, poolC), 0, "registered-currency gate: not valued, not counted");

        _mintAndSeed(sickle, 99, keyA, LIQ_A);
        _assertCoverage(safe, 3, 5, 0);
        _file(safe, sickle, _ids1(99));
        _assertCoverage(safe, 4, 5, 0);
    }

    function test_unregisteredCurrencyPositionIsACoverageGap() public {
        address holder = makeAddr("unpriced");
        _govern(poolC);
        _mintAndSeed(holder, 6000, keyC, LIQ_C);
        _file(holder, holder, _ids1(6000));
        assertEq(_positions(holder, poolC, address(0)).length, 0);
        _assertCoverage(holder, 0, 1, 0);
    }

    function test_ungovernedPoolPositionIsACoverageGap() public {
        address holder = makeAddr("ungoverned");
        _govern(poolB);
        _mintAndSeed(holder, 6100, keyA, LIQ_A);
        _file(holder, holder, _ids1(6100));
        _assertCoverage(holder, 0, 1, 0);
        _govern(poolA);
        _assertCoverage(holder, 1, 1, 0);
    }

    //
    // Valuation
    //

    function test_principalAndFeeLegs() public view {
        (uint256 e0, uint256 e1, uint256 eFee) = _expected(LIQ_A);
        assertGt(e0, 0);
        assertGt(e1, 0);
        assertGt(eFee, 0);

        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        // Two live pool-A positions (the Safe's and the Sickle's), four legs each.
        assertEq(p.length, 8, "2 live positions x (2 principal + 2 fee) legs");

        uint256 sup0;
        uint256 sup1;
        uint256 fee0;
        uint256 fee1;
        for (uint256 i; i < p.length; ++i) {
            bool isFee = p[i].positionKind == PositionKind.Fees;
            if (p[i].balanceAsset.asset == address(usdg)) {
                if (isFee) fee0 += p[i].amount;
                else sup0 += p[i].amount;
            } else if (p[i].balanceAsset.asset == address(metaToken)) {
                if (isFee) fee1 += p[i].amount;
                else sup1 += p[i].amount;
            } else {
                revert("unexpected asset");
            }
        }
        assertEq(sup0, 2 * e0, "currency0 principal, both positions");
        assertEq(sup1, 2 * e1, "currency1 principal, both positions");
        assertEq(fee0, 2 * eFee, "currency0 fees are feeGrowthInside-derived, not tokensOwed");
        assertEq(fee1, 2 * eFee, "currency1 fees are feeGrowthInside-derived, not tokensOwed");
    }

    /// @notice Principal comes from the PoolManager position liquidity in the same snapshot as the fees, not from a
    ///         second PositionManager read.
    function test_principalUsesTheSnapshotLiquidity() public {
        address holder = makeAddr("liquidity witness");
        _govern(poolA);
        _mintAndSeedAt(holder, 6200, keyA, 1, LIQ_B, TICK_LOWER, TICK_UPPER);
        _file(holder, holder, _ids1(6200));

        (uint256 e0, uint256 e1,) = _expected(LIQ_B);
        INAVCalculator.PositionBalance[] memory p = _positions(holder, poolA, address(0));
        assertEq(p.length, 4);
        assertTrue(p[0].positionKind == PositionKind.Supplied);
        assertEq(p[0].amount, e0, "currency0 principal from the PoolManager slot");
        assertEq(p[1].amount, e1, "currency1 principal from the PoolManager slot");
    }

    /// @notice Registry metadata is carried through from the NAV, not re-read from the token.
    function test_assetMetadataComesFromTheRegistry() public view {
        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolA, address(0));
        for (uint256 i; i < p.length; ++i) {
            if (p[i].balanceAsset.asset == address(usdg)) {
                assertEq(p[i].balanceAsset.symbol, "USDG");
                assertEq(p[i].balanceAsset.decimals, 6);
            }
        }
    }

    //
    // Native ether
    //

    /// @notice A V4 `Currency` of `address(0)` must reach the NAV as its native sentinel, never as the raw zero: the
    ///         raw zero cannot be registered, and `PriceFeedLib` drops an unpriceable leg silently.
    function test_nativeCurrencyIsMappedToTheSentinel() public view {
        assertEq(meta.NATIVE_ADDRESS(), ERC7528_NATIVE, "the ERC-7528 literal the NAV itself registers");

        INAVCalculator.PositionBalance[] memory p = _positions(safe, poolB, address(0));
        assertEq(p.length, 4, "one native position, 4 legs");
        bool sawNative;
        for (uint256 i; i < p.length; ++i) {
            assertTrue(p[i].balanceAsset.asset != address(0), "the raw zero address would be dropped unpriced");
            if (p[i].balanceAsset.asset == meta.NATIVE_ADDRESS()) {
                sawNative = true;
                (, bool registered) = nav.getRegisteredAsset(p[i].balanceAsset.asset);
                assertTrue(registered, "the emitted sentinel is an asset the NAV can price");
                assertEq(p[i].balanceAsset.symbol, "ETH");
                assertEq(p[i].balanceAsset.decimals, 18);
            }
        }
        assertTrue(sawNative, "currency0 == address(0) is emitted as the sentinel");
    }

    //
    // Gates
    //

    /// @notice `assetFilter` gates which legs are emitted, not whether the position is valued.
    function test_assetFilter() public view {
        INAVCalculator.PositionBalance[] memory only0 = _positions(safe, poolA, address(usdg));
        assertEq(only0.length, 4, "2 positions x (principal + fees) for currency0 only");
        for (uint256 i; i < only0.length; ++i) {
            assertEq(only0[i].balanceAsset.asset, address(usdg));
        }

        INAVCalculator.PositionBalance[] memory none = _positions(safe, poolA, address(unregistered));
        assertEq(none.length, 0, "a filter matching neither currency yields nothing");
    }

    /// @notice A filter naming neither currency returns before the per-position work: every matched position shares
    ///         the first one's PoolKey, so the rest of the walk could only ever emit nothing. Measured on these
    ///         mocks, slots cold, 16 filed positions: 1,165,503 with a matching filter against 177,308 with a
    ///         missing one. A walk that continued past the first match would cost about as much as the match.
    function test_filterMatchingNeitherCurrencyStopsTheWalk() public {
        (address fund, address fundSickle) = _fund("filter fast path");
        PoolKey memory key = PoolKey(address(usdg), address(metaToken), 100, 1, address(0));
        bytes32 poolId = keccak256(abi.encode(key));
        _fileSpread(fund, fundSickle, key, 7500, 16, 0);

        (uint256 matchGas, uint256 matchRows) = _coldReadFiltered(fund, fundSickle, poolId, address(usdg));
        (uint256 missGas, uint256 missRows) = _coldReadFiltered(fund, fundSickle, poolId, address(unregistered));
        emit log_named_uint("cold gas, 16 positions, filter matching currency0", matchGas);
        emit log_named_uint("cold gas, 16 positions, filter matching neither", missGas);
        assertEq(matchRows, 16 * 2, "principal + fees in currency0 per position");
        assertEq(missRows, 0);
        assertLt(missGas * 4, matchGas, "the miss stops after the first matched position");
        assertLt(missGas, 250_000, "about one position's work, not sixteen");
    }

    /// @notice Both currencies registered or the position is dropped whole: a half-priced LP understates the NAV.
    function test_unregisteredCurrencyDropsThePosition() public view {
        assertEq(_positions(safe, poolC, address(0)).length, 0, "currency1 is not registered");
        // The filter cannot rescue it either: the gate is the registry, not the filter.
        assertEq(_positions(safe, poolC, address(usdg)).length, 0);
    }

    function test_unconfiguredInstanceIsEmpty() public view {
        assertEq(_positions(safe, keccak256("no such pool"), address(0)).length, 0);
    }

    function test_accountWithNothingIsEmpty() public {
        assertEq(_positions(makeAddr("nobody"), poolA, address(0)).length, 0);
    }

    //
    // Cold gas at the budget
    //

    /// @notice One instance, the Sickle's bucket full at the budget, every position in its own tick range so each
    ///         snapshot reads its own (cold) tick and position slots. Pinned so a regression in per-position cost
    ///         fails here first; see the measured figure in the log.
    function test_gas_coldInstance_sickle64_account0() public {
        (address fund, address fundSickle) = _fund("gas 64+0");
        PoolKey memory key = PoolKey(address(usdg), address(metaToken), 100, 1, address(0));
        bytes32 poolId = keccak256(abi.encode(key));
        uint256 budget = meta.INSTANCE_BUDGET();
        _fileSpread(fund, fundSickle, key, 7000, budget, 0);

        (uint256 used, uint256 rows) = _coldRead(fund, fundSickle, poolId);
        emit log_named_uint("cold gas, one instance, 64 Sickle + 0 account positions", used);
        assertEq(rows, budget * 4);
        assertLt(used, GAS_PIN_64_0);
    }

    /// @notice As above with the budget split across both holders, so both buckets, both `sickleOf` probes and both
    ///         holders' walks are in the measured read.
    function test_gas_coldInstance_sickle32_account32() public {
        (address fund, address fundSickle) = _fund("gas 32+32");
        PoolKey memory key = PoolKey(address(usdg), address(metaToken), 100, 1, address(0));
        bytes32 poolId = keccak256(abi.encode(key));
        _fileSpread(fund, fundSickle, key, 8000, 32, 0);
        _fileSpread(fund, fund, key, 8100, 32, 32);

        (uint256 used, uint256 rows) = _coldRead(fund, fundSickle, poolId);
        emit log_named_uint("cold gas, one instance, 32 Sickle + 32 account positions", used);
        assertEq(rows, 64 * 4);
        assertLt(used, GAS_PIN_32_32);
    }

    /// @dev Measured on these mocks, slots cold: 7,523,362 (64+0) and 8,178,188 (32+32), about 118k-128k per valued
    ///      position. Pinned ~10% above, so a regression shows here before it shows on a NAV read.
    uint256 internal constant GAS_PIN_64_0 = 8_300_000;
    uint256 internal constant GAS_PIN_32_32 = 9_000_000;

    /// @dev Mints `n` positions to `holder`, the k-th over its own range [-(k+1), k+1] (offset by `tickOffset` so two
    ///      calls never share a tick), and files them with `owner`'s consent.
    function _fileSpread(
        address owner,
        address holder,
        PoolKey memory key,
        uint256 firstId,
        uint256 n,
        uint256 tickOffset
    ) internal {
        uint256[] memory ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = firstId + i;
            // casting to 'int24' is safe because the offset stays below 200
            // forge-lint: disable-next-line(unsafe-typecast)
            int24 w = int24(int256(i + tickOffset + 1));
            _mintAndSeedAt(holder, ids[i], key, LIQ_A, LIQ_A, -w, w);
        }
        _file(owner, holder, ids);
    }

    /// @dev `vm.cool` on every contract the read touches, then one measured read. `vm.cool` cools storage slots only
    ///      (forge 1.7.1; see `test/nav/AdapterLabelOverrides.t.sol`), so the figure omits ~2,500 per cold account
    ///      (eight here) and is a floor by about 20k.
    function _coldRead(address fund, address fundSickle, bytes32 poolId) internal returns (uint256 used, uint256 rows) {
        return _coldReadFiltered(fund, fundSickle, poolId, address(0));
    }

    function _coldReadFiltered(address fund, address fundSickle, bytes32 poolId, address assetFilter)
        internal
        returns (uint256 used, uint256 rows)
    {
        bytes32[] memory ins = _one(poolId);
        vm.cool(address(meta));
        vm.cool(address(posm));
        vm.cool(address(poolManager));
        vm.cool(address(index));
        vm.cool(address(nav));
        vm.cool(address(factory));
        vm.cool(fundSickle);
        uint256 start = gasleft();
        INAVCalculator.PositionBalance[] memory p = meta.getAdapterPositionsForInstances(fund, ins, assetFilter);
        used = start - gasleft();
        rows = p.length;
    }

    //
    // PoolKey registry
    //

    function test_instanceAssetsNeedAPoolKeyPreimage() public {
        bytes32[] memory ins = _one(poolB);
        assertEq(meta.underlyingAssetsSupportedForInstances(ins).length, 0, "no preimage submitted yet");

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = keyB;
        meta.registerPoolKeys(keys);

        address[] memory assets = meta.underlyingAssetsSupportedForInstances(ins);
        assertEq(assets.length, 2);
        assertEq(assets[0], ERC7528_NATIVE, "currency0 is normalised for the NAV");
        assertEq(assets[1], address(usdg));
    }

    /// @notice The registry hands back the RAW key, so a successor can re-hash it to the instance.
    function test_poolKeyOfReturnsTheRawKey() public {
        (PoolKey memory key, bool registered) = meta.poolKeyOf(poolB);
        assertFalse(registered);
        assertEq(key.currency1, address(0));

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = keyB;
        vm.expectEmit(true, false, false, true, address(meta));
        emit UniswapV4SicklePoolsMetaBalanceAdapter.PoolKeyRegistered(poolB, keyB);
        meta.registerPoolKeys(keys);

        (key, registered) = meta.poolKeyOf(poolB);
        assertTrue(registered);
        assertEq(key.currency0, address(0), "native stays Currency zero in the stored key");
        assertEq(keccak256(abi.encode(key)), poolB, "the stored key re-hashes to its instance");
    }

    /// @notice A key is only ever accepted under the pool id it hashes to, so there is nothing to gate.
    function test_registerPoolKeysIsSelfValidating() public {
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = PoolKey(address(usdg), address(metaToken), 1234, 7, address(0)); // a key nobody governs
        vm.prank(stranger);
        meta.registerPoolKeys(keys);

        (, bool registered) = meta.poolKeyOf(poolA);
        assertFalse(registered, "pool A is untouched: the forged key filed itself under its OWN id");
        (, registered) = meta.poolKeyOf(keccak256(abi.encode(keys[0])));
        assertTrue(registered);
    }

    /// @notice Write-once, and a key that cannot name a real pool (currency1 zero) is not stored at all.
    function test_registerPoolKeysIsWriteOnceAndSkipsImpossibleKeys() public {
        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = keyA;
        keys[1] = PoolKey(address(usdg), address(0), 3000, 60, address(0));
        meta.registerPoolKeys(keys);
        (, bool registered) = meta.poolKeyOf(keccak256(abi.encode(keys[1])));
        assertFalse(registered);

        vm.recordLogs();
        meta.registerPoolKeys(keys);
        assertEq(vm.getRecordedLogs().length, 0, "an already-registered key is a no-op");
    }

    function test_learnPoolKeysFromLivePositions() public {
        meta.learnPoolKeys(_ids1(ID_SICKLE_A));
        (PoolKey memory key, bool registered) = meta.poolKeyOf(poolA);
        assertTrue(registered);
        assertEq(key.currency0, address(usdg));
        assertEq(key.currency1, address(metaToken));
    }

    function test_learnPoolKeysRevertsOnAnUnknownPosition() public {
        vm.expectRevert(
            abi.encodeWithSelector(UniswapV4SicklePoolsMetaBalanceAdapter.UnknownPosition.selector, uint256(777))
        );
        meta.learnPoolKeys(_ids1(777)); // never minted: the mock returns a zeroed key
    }

    function test_positionLabels() public {
        // No preimage yet: the leaf collapses and only the category survives.
        string[] memory one = meta.positionLabels(abi.encode(poolA));
        assertEq(one.length, 1);
        assertEq(one[0], "AMM Liquidity Pool");

        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = keyA;
        keys[1] = keyB;
        meta.registerPoolKeys(keys);

        string[] memory two = meta.positionLabels(abi.encode(poolA));
        assertEq(two.length, 2);
        assertEq(two[0], "AMM Liquidity Pool");
        assertEq(two[1], "USDG/META");

        // The native leg reads its symbol off the NAV record, which is the only place it exists.
        string[] memory native = meta.positionLabels(abi.encode(poolB));
        assertEq(native[1], "ETH/USDG");
    }

    function test_positionLabelsRejectsAMalformedPositionId() public view {
        assertEq(meta.positionLabels(hex"").length, 0);
        assertEq(meta.positionLabels(abi.encodePacked(poolA, poolA)).length, 0, "two words is not this schema");
        assertEq(meta.positionLabels(hex"1234").length, 0);
    }

    //
    // Constructor
    //

    function test_constructorRejectsNonContracts() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(0), address(poolManager), address(index), address(nav), address(factory)
        );

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PoolManager"));
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), makeAddr("eoa"), address(index), address(nav), address(factory)
        );

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "V4PositionIndex"));
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), address(poolManager), makeAddr("eoa2"), address(nav), address(factory)
        );

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "SickleFactory"));
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), address(poolManager), address(index), address(nav), makeAddr("eoa3")
        );
    }

    /// @notice A v1 (open-filing) index, one consenting through another Sickle factory, or one bound to another
    ///         PositionManager is refused at deploy.
    function test_constructorRejectsAnIncompatibleIndex() public {
        address v1 = address(new IndexVersionStub(address(posm), address(factory), 1));
        vm.expectRevert(abi.encodeWithSelector(SickleHeldPositions.UnsupportedIndexVersion.selector, 1));
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), address(poolManager), v1, address(nav), address(factory)
        );

        MockSickleFactory otherFactory = new MockSickleFactory();
        address otherBinding = address(new V4PositionIndex(address(posm), address(otherFactory)));
        vm.expectRevert(
            abi.encodeWithSelector(
                SickleHeldPositions.IndexSickleFactoryMismatch.selector, address(otherFactory), address(factory)
            )
        );
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), address(poolManager), otherBinding, address(nav), address(factory)
        );

        MockV4PositionManager otherPosm = new MockV4PositionManager();
        address foreign = address(new V4PositionIndex(address(otherPosm), address(factory)));
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV4SicklePoolsMetaBalanceAdapter.IndexPositionManagerMismatch.selector,
                address(otherPosm),
                address(posm)
            )
        );
        new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(posm), address(poolManager), foreign, address(nav), address(factory)
        );
    }

    function test_immutablesArePinned() public view {
        assertEq(address(meta.POSITION_MANAGER()), address(posm));
        assertEq(address(meta.POOL_MANAGER()), address(poolManager));
        assertEq(address(meta.POSITION_INDEX()), address(index));
        assertEq(address(meta.SICKLE_FACTORY()), address(factory));
        assertEq(meta.INSTANCE_BUDGET(), 64);
        assertEq(meta.INSTANCE_BUDGET(), index.MAX_BUCKET(), "one full bucket is exactly one instance's budget");
        assertEq(meta.REMOVE_LIQUIDITY_HOOK_FLAGS(), 0x301);
        assertEq(meta.SUPPORTED_INDEX_VERSION(), index.INDEX_VERSION());
    }

    //
    // Non-NAV-path members
    //

    function test_nonMetaMembersAreEmpty() public view {
        (address[] memory a, uint256[] memory b, bool[] memory c) = meta.getAdapterBalances(safe);
        assertEq(a.length, 0);
        assertEq(b.length, 0);
        assertEq(c.length, 0);
        (uint256 amt, bool ok) = meta.getAdapterBalanceForAsset(safe, address(usdg));
        assertEq(amt, 0);
        assertFalse(ok);
    }
}
