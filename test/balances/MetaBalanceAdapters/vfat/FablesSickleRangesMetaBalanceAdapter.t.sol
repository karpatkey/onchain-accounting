// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test, Vm} from "forge-std/Test.sol";
import {
    FablesSickleRangesMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/vfat/FablesSickleRangesMetaBalanceAdapter.sol";
import {FablesRangeIndex} from "src/balances/MetaBalanceAdapters/fables/FablesRangeIndex.sol";
import {FablesRangeState, FablesUserPosition} from "src/balances/MetaBalanceAdapters/fables/IFablesHook.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {SickleHeldPositions} from "src/balances/MetaBalanceAdapters/vfat/SickleHeldPositions.sol";
import {IPoolKeyRegistry} from "src/balances/MetaBalanceAdapters/uniswap/v4/IPoolKeyRegistry.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";
import {LiquidityAmounts} from "src/balances/MetaBalanceAdapters/uniswap/lib/LiquidityAmounts.sol";
import {FixedPoint128} from "src/balances/MetaBalanceAdapters/uniswap/lib/FixedPoint128.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {IPositionEnumerable} from "src/balances/IPositionEnumerable.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";
import {NotAContract} from "src/errors.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {MockSickleFactory, MockSickle} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";
import {MockToken} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3Mocks.sol";
import {
    MockFablesHook,
    MockForgedHook,
    MockV4PoolManager
} from "test/balances/MetaBalanceAdapters/fables/FablesMocks.sol";
import {V4PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";

/// @notice An index of the v1 generation: right factory, wrong version.
contract MockRangeIndexV1 {
    uint256 public constant INDEX_VERSION = 1;
    address public immutable SICKLE_FACTORY;

    constructor(address sickleFactory_) {
        SICKLE_FACTORY = sickleFactory_;
    }

    function hookOf(bytes32) external pure returns (address) {
        return address(0);
    }
}

/// @title FablesSickleRangesMetaBalanceAdapter unit tests (no fork)
/// @author KPK
/// @notice Covers the valuation (staked-principal/staked-fees split, the `_backlog` arithmetic including its Q128 round
///         trip, owed-only ranges, the `totalStaked >= totalShares` guard), the native-ether sentinel, the registry
///         gate and `assetFilter`, the namespaced instance and its PoolKey registry, the consented per-pool buckets
///         and the shared Sickle-first walk budget, the pause lock on Fees legs, {coverage}, and a cold gas pin.
///
/// @dev **WHY THE FEE NUMBERS ARE WHOLE.** The pool state is built so each stage of the fee reconstruction
///      lands on an exact integer: pool liquidity 1,000,000 against a fee-growth delta of exactly one Q128
///      unit makes the raw backlog exactly 1,000,000. Every expected value below is therefore written as a
///      literal rather than recomputed through the adapter's own formula, which would be a tautology. The one
///      deliberate exception is {test_backlogIsNetOfTheClaimFeeAndKeepsTheQ128RoundTrip}, where the literal is
///      899,999 and the single missing wei IS the assertion.
contract FablesSickleRangesMetaBalanceAdapterTest is Test {
    /// @dev `LPFeeLibrary.DYNAMIC_FEE_FLAG`. Every Fables pool is created with it, which is why the label
    ///      leaf carries no fee tier.
    uint24 internal constant DYNAMIC_FEE = 8_388_608;
    int24 internal constant TICK_LOWER = -100;
    int24 internal constant TICK_UPPER = 100;
    uint128 internal constant LIQUIDITY = 1_000_000;
    uint256 internal constant RANGE_ID = uint256(keccak256("range/A"));

    address internal constant NATIVE = address(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);

    Mock_NAVCalculator internal nav;
    MockV4PoolManager internal poolManager;
    FablesRangeIndex internal index;
    MockSickleFactory internal sickleFactory;
    MockFablesHook internal hook;
    FablesSickleRangesMetaBalanceAdapter internal meta;

    address internal token0;
    address internal token1;
    PoolKey internal key;
    bytes32 internal poolId;
    bytes32 internal instance;

    address internal holder = makeAddr("holder");
    address internal feeRecipient = makeAddr("claimFeeRecipient");

    function setUp() public {
        nav = new Mock_NAVCalculator();
        poolManager = new MockV4PoolManager();
        sickleFactory = new MockSickleFactory();
        index = new FablesRangeIndex(address(sickleFactory));
        hook = new MockFablesHook(feeRecipient);

        address a = address(new MockToken("TKA", 18));
        address b = address(new MockToken("TKB", 18));
        (token0, token1) = a < b ? (a, b) : (b, a);
        nav.registerAsset(token0, 18, a < b ? "TKA" : "TKB");
        nav.registerAsset(token1, 18, a < b ? "TKB" : "TKA");
        nav.registerAsset(NATIVE, 18, "ETH");

        key = PoolKey({currency0: token0, currency1: token1, fee: DYNAMIC_FEE, tickSpacing: 10, hooks: address(hook)});
        poolId = keccak256(abi.encode(key));

        meta = new FablesSickleRangesMetaBalanceAdapter(
            address(poolManager), address(index), address(sickleFactory), address(nav)
        );
        instance = meta.instanceOf(poolId);

        _seedRange(holder, LIQUIDITY, 0, 5, 7);
        _seedPool(FixedPoint128.Q128, FixedPoint128.Q128, 0, 0);

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = key;
        meta.registerPoolKeys(keys);

        nav.setMetaInstances(address(meta), _instances(instance));
        _file(holder, RANGE_ID);
    }

    //
    // fixture helpers
    //

    /// @dev Configure the hook: `who` holds `balance` shares of the range, `staked` of them staked, and is
    ///      already owed `owed0`/`owed1` that the hook has settled and checkpointed.
    function _seedRange(address who, uint128 balance, uint128 staked, uint128 owed0, uint128 owed1) internal {
        hook.setRange(RANGE_ID, key, TICK_LOWER, TICK_UPPER, true);
        hook.setBalance(who, RANGE_ID, balance);

        FablesRangeState memory st;
        st.totalShares = LIQUIDITY;
        st.totalStaked = staked;
        hook.setRangeState(RANGE_ID, st);

        FablesUserPosition memory p;
        p.staked = staked;
        p.owed0 = owed0;
        p.owed1 = owed1;
        hook.setUserPosition(RANGE_ID, who, p);
    }

    /// @dev Pool state: price at tick 0 (inside [-100, 100]), fee-growth globals `g0`/`g1` with both boundary
    ///      ticks' outside pairs at zero, so `feeGrowthInside == global`, and the hook's own V4 position
    ///      carrying `LIQUIDITY` with `feeGrowthInsideLast` at `last0`/`last1`.
    function _seedPool(uint256 g0, uint256 g1, uint256 last0, uint256 last1) internal {
        poolManager.setSlot0(poolId, TickMath.getSqrtRatioAtTick(0), 0, 0, 0);
        poolManager.setFeeGrowthGlobals(poolId, g0, g1);
        poolManager.setTickFeeGrowthOutside(poolId, TICK_LOWER, 0, 0);
        poolManager.setTickFeeGrowthOutside(poolId, TICK_UPPER, 0, 0);
        poolManager.setPosition(poolId, address(hook), TICK_LOWER, TICK_UPPER, bytes32(0), LIQUIDITY, last0, last1);
    }

    /// @dev `who` files its own range on {hook}.
    function _file(address who, uint256 rangeId) internal {
        _fileAs(who, who, rangeId);
    }

    function _fileAs(address caller, address who, uint256 rangeId) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = rangeId;
        vm.prank(caller);
        index.file(who, address(hook), ids);
    }

    function _instances(bytes32 id) internal pure returns (bytes32[] memory one) {
        one = new bytes32[](1);
        one[0] = id;
    }

    function _rows(address account) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return meta.getAdapterPositionsForInstances(account, _instances(instance), address(0));
    }

    function _amount(INAVCalculator.PositionBalance[] memory rows, address asset, PositionKind kind)
        internal
        pure
        returns (uint256 total)
    {
        for (uint256 i; i < rows.length; ++i) {
            if (rows[i].balanceAsset.asset == asset && rows[i].positionKind == kind) total += rows[i].amount;
        }
    }

    function _countKind(INAVCalculator.PositionBalance[] memory rows, PositionKind kind)
        internal
        pure
        returns (uint256 n)
    {
        for (uint256 i; i < rows.length; ++i) {
            if (rows[i].positionKind == kind) ++n;
        }
    }

    function _expectedPrincipal(uint128 liquidity) internal pure returns (uint256 amount0, uint256 amount1) {
        return LiquidityAmounts.getAmountsForLiquidity(
            TickMath.getSqrtRatioAtTick(0),
            TickMath.getSqrtRatioAtTick(TICK_LOWER),
            TickMath.getSqrtRatioAtTick(TICK_UPPER),
            liquidity
        );
    }

    /// @dev Opens `n` live ranges in pool `key_` held by `who`, each with its OWN ticks and its own V4 position (so
    ///      every snapshot reads distinct storage), a claim fee in force and an unsynced backlog — the full read path.
    function _openRanges(PoolKey memory key_, address who, uint256 n, uint256 salt)
        internal
        returns (uint256[] memory ids)
    {
        bytes32 pid = keccak256(abi.encode(key_));
        poolManager.setSlot0(pid, TickMath.getSqrtRatioAtTick(0), 0, 0, 0);
        poolManager.setFeeGrowthGlobals(pid, FixedPoint128.Q128, FixedPoint128.Q128);
        ids = new uint256[](n);
        FablesRangeState memory st;
        st.totalShares = LIQUIDITY;
        FablesUserPosition memory p;
        p.owed0 = 1;
        for (uint256 i; i < n; ++i) {
            ids[i] = uint256(keccak256(abi.encode("range", salt, i)));
            // casting to 'int24' is safe because `salt * 100 + i` stays far inside the tick range.
            // forge-lint: disable-next-line(unsafe-typecast)
            int24 lower = -int24(int256(salt * 100 + i + 1)) * 10;
            int24 upper = -lower;
            hook.setRange(ids[i], key_, lower, upper, true);
            hook.setBalance(who, ids[i], LIQUIDITY);
            hook.setRangeState(ids[i], st);
            hook.setUserPosition(ids[i], who, p);
            hook.setClaimFee(ids[i], 1000);
            poolManager.setTickFeeGrowthOutside(pid, lower, 0, 0);
            poolManager.setTickFeeGrowthOutside(pid, upper, 0, 0);
            poolManager.setPosition(pid, address(hook), lower, upper, bytes32(0), LIQUIDITY, 0, 0);
        }
    }

    function _fileMany(address caller, address who, uint256[] memory ids) internal {
        vm.prank(caller);
        index.file(who, address(hook), ids);
    }

    /// @dev A Safe that owns a Sickle, both vfat directions agreeing.
    function _safeWithSickle(string memory name) internal returns (address safe, address sickle) {
        safe = makeAddr(name);
        sickle = address(new MockSickle(safe));
        sickleFactory.setSickle(safe, sickle);
    }

    //
    // shape and identity
    //

    function test_supportsInterface() public view {
        assertTrue(meta.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(meta.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(meta.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(meta.supportsInterface(type(IPositionEnumerable).interfaceId));
        assertTrue(meta.supportsInterface(type(IERC165).interfaceId));
        assertTrue(meta.supportsInterface(type(IPoolKeyRegistry).interfaceId), "advertises the PoolKey registry");
        assertFalse(meta.supportsInterface(bytes4(0xdeadbeef)));
    }

    /// @notice Every row carries the Fables brand at all three levels and the documented id shapes.
    /// @dev `ProtocolIds.FABLES` at brand level is the point, not an oversight: a Fables share is not a
    ///      Uniswap position, and filing these rows under `UNISWAP` would make a portfolio view claim
    ///      liquidity the account cannot touch.
    function test_identityFieldsAndExactPositionIdBytes() public view {
        INAVCalculator.PositionBalance[] memory rows = _rows(holder);
        assertGt(rows.length, 0, "fixture produced no rows");
        for (uint256 i; i < rows.length; ++i) {
            assertEq(rows[i].protocolBrand, ProtocolIds.FABLES, "brand");
            assertEq(rows[i].protocolId, ProtocolIds.FABLES, "id");
            assertEq(rows[i].protocolSubId, ProtocolIds.FABLES, "subId");
            assertEq(rows[i].positionId, abi.encode(poolId), "positionId is abi.encode(bytes32 poolId)");
            assertEq(rows[i].positionId.length, 32, "positionId is exactly one word");
            assertEq(rows[i].positionInstanceId, bytes32(RANGE_ID), "rangeId rides in positionInstanceId");
            assertEq(rows[i].balanceAdapter, address(meta), "balanceAdapter");
            assertFalse(rows[i].isDebt, "an LP leg is never debt");
            assertFalse(rows[i].isLocked, "nothing is locked while the hook is not paused");
        }
        assertEq(meta.protocolName(), ProtocolNames.FABLES, "display name is derived from the protocolId");
    }

    /// @notice The instance is the namespaced hash; the positionId is still the raw pool id.
    function test_instanceIsNamespacedAndPositionIdIsThePoolId() public {
        assertEq(instance, keccak256(abi.encode(ProtocolIds.FABLES, poolId)), "instanceOf");
        assertTrue(instance != poolId, "the coordinate is not the raw pool id");

        bytes[] memory ids = meta.positionIds();
        assertEq(ids.length, 1, "one governed shape");
        assertEq(ids[0], abi.encode(poolId), "advertises the pool id, not the instance");
        assertEq(ids[0], _rows(holder)[0].positionId, "advertised id equals the emitted positionId");

        // An instance with no registered key has no id to advertise: dropped, not reverted.
        bytes32 unkeyed = meta.instanceOf(keccak256("unregistered pool"));
        bytes32[] memory both = new bytes32[](2);
        both[0] = unkeyed;
        both[1] = instance;
        nav.setMetaInstances(address(meta), both);
        ids = meta.positionIds();
        assertEq(ids.length, 1, "the unkeyed instance is dropped");
        assertEq(ids[0], abi.encode(poolId));
        vm.expectRevert(
            abi.encodeWithSelector(FablesSickleRangesMetaBalanceAdapter.UnregisteredInstance.selector, unkeyed)
        );
        meta.instancePositionId(unkeyed);

        // The raw pool id is not a coordinate this adapter values.
        assertEq(meta.getAdapterPositionsForInstances(holder, _instances(poolId), address(0)).length, 0);
    }

    function test_positionLabels() public view {
        string[] memory lbl = meta.positionLabels(abi.encode(poolId));
        assertEq(lbl.length, 2, "[category, leaf]");
        assertEq(lbl[0], "AMM Liquidity Pool");
        assertEq(lbl[1], string.concat(MockToken(token0).symbol(), "/", MockToken(token1).symbol()));

        // A malformed positionId degrades to nothing rather than reverting or labelling a foreign coordinate.
        assertEq(meta.positionLabels(abi.encodePacked(poolId, poolId)).length, 0, "two words is not our shape");
        assertEq(meta.positionLabels(hex"").length, 0, "empty");

        // A pool whose key was never registered has no leaf to derive, so the category collapses to one segment.
        string[] memory unknown = meta.positionLabels(abi.encode(keccak256("never registered")));
        assertEq(unknown.length, 1, "empty-leaf collapse");
        assertEq(unknown[0], "AMM Liquidity Pool");
    }

    function test_constructorRequiresContracts() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PoolManager"));
        new FablesSickleRangesMetaBalanceAdapter(makeAddr("eoa"), address(index), address(sickleFactory), address(nav));
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "FablesRangeIndex"));
        new FablesSickleRangesMetaBalanceAdapter(
            address(poolManager), makeAddr("eoa"), address(sickleFactory), address(nav)
        );
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "SickleFactory"));
        new FablesSickleRangesMetaBalanceAdapter(address(poolManager), address(index), makeAddr("eoa"), address(nav));
    }

    /// @notice The constructor refuses an index this adapter cannot read or whose consent rule cannot admit the
    ///         Safe's Sickle filings, and refuses an NFT index pinned as the range index.
    function test_constructorRefusesAMisboundIndex() public {
        address v1 = address(new MockRangeIndexV1(address(sickleFactory)));
        vm.expectRevert(abi.encodeWithSelector(SickleHeldPositions.UnsupportedIndexVersion.selector, 1));
        new FablesSickleRangesMetaBalanceAdapter(address(poolManager), v1, address(sickleFactory), address(nav));

        MockSickleFactory otherFactory = new MockSickleFactory();
        FablesRangeIndex foreign = new FablesRangeIndex(address(otherFactory));
        vm.expectRevert(
            abi.encodeWithSelector(
                SickleHeldPositions.IndexSickleFactoryMismatch.selector, address(otherFactory), address(sickleFactory)
            )
        );
        new FablesSickleRangesMetaBalanceAdapter(
            address(poolManager), address(foreign), address(sickleFactory), address(nav)
        );

        // Same version, same factory, wrong kind of index.
        V4PositionIndex nftIndex = new V4PositionIndex(address(poolManager), address(sickleFactory));
        vm.expectRevert();
        new FablesSickleRangesMetaBalanceAdapter(
            address(poolManager), address(nftIndex), address(sickleFactory), address(nav)
        );
    }

    function test_emptyAccountReportsNothing() public {
        assertEq(_rows(makeAddr("nobody")).length, 0);
        (address[] memory assets, uint256[] memory amounts, bool[] memory debts) = meta.getAdapterBalances(holder);
        assertEq(assets.length, 0, "meta adapters are not on the flat-balance path");
        assertEq(amounts.length, 0);
        assertEq(debts.length, 0);
        (uint256 amount, bool ok) = meta.getAdapterBalanceForAsset(holder, token0);
        assertEq(amount, 0);
        assertFalse(ok);
    }

    //
    // valuation
    //

    /// @notice Principal and fees for the plain case: no staking, no claim fee.
    /// @dev The fee literal is `owed` plus the whole raw backlog, because with `totalStaked == 0` and a zero
    ///      claim fee {_backlog} must pass the raw amount through untouched.
    function test_principalAndFeesWithNoCuts() public view {
        INAVCalculator.PositionBalance[] memory rows = _rows(holder);
        (uint256 e0, uint256 e1) = _expectedPrincipal(LIQUIDITY);
        assertGt(e0, 0, "fixture is in range on currency0");
        assertGt(e1, 0, "fixture is in range on currency1");
        assertEq(_amount(rows, token0, PositionKind.Supplied), e0, "supplied0");
        assertEq(_amount(rows, token1, PositionKind.Supplied), e1, "supplied1");
        assertEq(_amount(rows, token0, PositionKind.Fees), 1_000_005, "owed0 + the whole raw backlog");
        assertEq(_amount(rows, token1, PositionKind.Fees), 1_000_007, "owed1 + the whole raw backlog");
        assertEq(_amount(rows, token0, PositionKind.Staking), 0, "nothing is staked in this fixture");
    }

    /// @notice The mid-stage component: fees credited to the range but not yet pushed into this holder's
    ///         `owed`, which a valuer stopping at `owed` would miss entirely.
    /// @dev `accFee0X128 - checkpoint0X128` is one Q128 unit per unstaked share, so the component is exactly
    ///      the holder's share count. Already net of both cuts (the hook applied them before raising
    ///      `accFee`), which is why no rate is involved here.
    function test_accruedButUnsettledFeesAreReported() public {
        FablesRangeState memory st;
        st.totalShares = LIQUIDITY;
        st.accFee0X128 = FixedPoint128.Q128;
        hook.setRangeState(RANGE_ID, st);
        // No backlog, so the only moving part is the accFee-minus-checkpoint term.
        _seedPool(0, 0, 0, 0);

        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 5 + 1_000_000, "owed0 + accrued-not-settled");
    }

    /// @notice Staked principal IS valued, as `PositionKind.Staking`; the fees those shares earn are NOT.
    /// @dev This is the split issue #40 got half right. `withdraw` auto-unstakes, so staked principal is
    ///      fully withdrawable and must be on the books. Its fee accrual goes to the Fables distributor
    ///      against an offchain emission claim, so booking it would record revenue the fund can never
    ///      receive. The fee leg therefore drops to the unstaked quarter-share exactly: 750,000, not
    ///      1,000,000.
    function test_stakedPrincipalIsValuedAndItsFeesAreNot() public {
        _seedRange(holder, LIQUIDITY, 250_000, 5, 7);

        INAVCalculator.PositionBalance[] memory rows = _rows(holder);
        (uint256 u0, uint256 u1) = _expectedPrincipal(750_000);
        (uint256 s0, uint256 s1) = _expectedPrincipal(250_000);

        assertEq(_amount(rows, token0, PositionKind.Supplied), u0, "unstaked principal0");
        assertEq(_amount(rows, token1, PositionKind.Supplied), u1, "unstaked principal1");
        assertEq(_amount(rows, token0, PositionKind.Staking), s0, "staked principal0");
        assertEq(_amount(rows, token1, PositionKind.Staking), s1, "staked principal1");
        assertGt(s0 + s1, 0, "the staking legs must actually carry something");

        assertEq(_amount(rows, token0, PositionKind.Fees), 5 + 750_000, "only the unstaked shares earn");
        assertEq(_amount(rows, token1, PositionKind.Fees), 7 + 750_000, "only the unstaked shares earn");
    }

    /// @notice The backlog is net of the claim fee, and the Q128 round trip is kept rather than simplified.
    /// @dev 10% of a 1,000,000 raw backlog leaves 900,000 — but the hook truncates at BOTH of its two Q128
    ///      steps, and this adapter mirrors it term for term, so the holder's share is 899,999. The missing
    ///      wei is the assertion: a valuer that simplified to `unstaked * net / unstakedTotal` would report
    ///      exactly 900,000 and disagree with the hook on every claim.
    ///
    ///      `owed` is NOT discounted again — it was already net at accrual — so the row is `5 + 899,999`.
    function test_backlogIsNetOfTheClaimFeeAndKeepsTheQ128RoundTrip() public {
        hook.setClaimFee(RANGE_ID, 1000);
        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 5 + 899_999, "net of 10%, floored twice");
    }

    /// @notice The staked cut comes off the backlog before the claim fee, mirroring `LedgerLib._split`.
    /// @dev A quarter of the range's shares are staked across all holders, so a quarter of the raw backlog is
    ///      routed to the distributor before anything else happens to it.
    function test_backlogIsNetOfTheStakedCut() public {
        _seedRange(holder, LIQUIDITY, 250_000, 0, 0);
        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 750_000, "raw minus the staked quarter");
    }

    /// @notice A hook that will not say what the claim fee is loses its backlog, not its principal.
    /// @dev The `type(uint16).max` sentinel. Guessing zero would over-report by up to the cap; under-reporting
    ///      an unsynced sliver is recoverable, over-reporting a NAV is not. Only the backlog is dropped —
    ///      `owed` and the accrued-not-settled component are already net and stay.
    function test_unknownClaimFeeRateDropsOnlyTheBacklog() public {
        (uint256 e0,) = _expectedPrincipal(LIQUIDITY);

        hook.setEffectiveClaimFeeReverts(true);
        INAVCalculator.PositionBalance[] memory rows = _rows(holder);
        assertEq(_amount(rows, token0, PositionKind.Fees), 5, "backlog dropped, owed kept");
        assertEq(_amount(rows, token0, PositionKind.Supplied), e0, "principal untouched");

        // Same outcome when the recipient getter is the one that will not answer...
        hook.setEffectiveClaimFeeReverts(false);
        hook.setClaimFeeRecipientReverts(true);
        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 5, "recipient unreadable");

        // ...and when it answers with a word that is not an address. `address(0)` is a MEANINGFUL value here
        // ("no claim fee at all"), so manufacturing it out of a dirty word would change the answer.
        hook.setClaimFeeRecipientReverts(false);
        hook.setClaimFeeRecipientDirty(true);
        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 5, "recipient word is not an address");

        // A rate that takes everything is not a rate.
        hook.setClaimFeeRecipientDirty(false);
        hook.setClaimFee(RANGE_ID, 10_000);
        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 5, "bps >= 10_000 rejected");
    }

    /// @notice No claim-fee recipient means `_split` takes no claim fee at all, whatever the rate says.
    function test_zeroRecipientMeansNoClaimFee() public {
        hook.setClaimFee(RANGE_ID, 1000);
        hook.setClaimFeeRecipient(address(0));
        assertEq(_amount(_rows(holder), token0, PositionKind.Fees), 5 + 1_000_000, "rate is moot with no recipient");
    }

    /// @notice A range with no shares but fees still owed reports exactly those fees, as Fees legs only.
    /// @dev A full withdraw before `claimFees` leaves `owed` behind; it is the holder's money. With no shares there is
    ///      no principal and no accrual, so the pool snapshot is skipped — proved here by making PoolManager revert.
    function test_owedOnlyRangeEmitsOnlyFeesLegs() public {
        hook.setBalance(holder, RANGE_ID, 0);
        vm.mockCallRevert(address(poolManager), bytes(""), "snapshot read");

        INAVCalculator.PositionBalance[] memory rows = _rows(holder);
        assertEq(rows.length, 2, "two Fees legs and nothing else");
        assertEq(_amount(rows, token0, PositionKind.Fees), 5, "owed0");
        assertEq(_amount(rows, token1, PositionKind.Fees), 7, "owed1");
        assertEq(_countKind(rows, PositionKind.Supplied), 0, "no principal");

        (uint256 valued, uint256 filedLive, uint256 unkeyed) = meta.coverage(holder);
        assertEq(valued, 1, "counted as valued");
        assertEq(filedLive, 1, "and as live");
        assertEq(unkeyed, 0);
    }

    /// @notice `totalStaked > totalShares` skips the backlog instead of underflowing — the principal survives.
    /// @dev Not reachable on a conforming hook, but the subtraction was checked arithmetic: a revert there dropped
    ///      the whole instance through the base's isolation, principal included.
    function test_totalStakedAboveTotalSharesKeepsThePrincipal() public {
        FablesRangeState memory st;
        st.totalShares = LIQUIDITY;
        st.totalStaked = LIQUIDITY + 1;
        hook.setRangeState(RANGE_ID, st);

        INAVCalculator.PositionBalance[] memory rows = _rows(holder);
        (uint256 e0, uint256 e1) = _expectedPrincipal(LIQUIDITY);
        assertEq(_amount(rows, token0, PositionKind.Supplied), e0, "principal0 kept");
        assertEq(_amount(rows, token1, PositionKind.Supplied), e1, "principal1 kept");
        assertEq(_amount(rows, token0, PositionKind.Fees), 5, "owed only: the backlog is skipped");
    }

    /// @notice A claim-fee read that runs out of gas reverts rather than silently dropping the backlog.
    function test_starvedClaimFeeReadReverts() public {
        hook.setClaimFeeRecipientBurnsGas(true);
        vm.expectPartialRevert(FablesSickleRangesMetaBalanceAdapter.ClaimFeeReadGasExhausted.selector);
        meta.instancePositions{gas: 5_000_000}(holder, instance, address(0));
    }

    /// @notice A pause locks the Fees legs and nothing else, and changes no amount.
    /// @dev `withdraw` carries no pause check, `claimFees` does. `pausedFor` exists only on some hooks and is read
    ///      fail-open; only a clean `true` (the word 1) counts.
    function test_pauseLocksOnlyTheFeesLegs() public {
        INAVCalculator.PositionBalance[] memory before = _rows(holder);
        assertEq(_lockedFees(before), 0, "unpaused: nothing locked");

        hook.setPaused(true);
        _assertOnlyFeesLocked(before, _rows(holder), "paused()");
        hook.setPaused(false);

        hook.setPausedForWord(poolId, 1);
        _assertOnlyFeesLocked(before, _rows(holder), "pausedFor(poolId)");

        hook.setPausedForWord(poolId, 2);
        assertEq(_lockedFees(_rows(holder)), 0, "a word that is not a clean true does not lock");

        hook.setPausedForWord(poolId, 0);
        hook.setPausedForWord(keccak256("another pool"), 1);
        assertEq(_lockedFees(_rows(holder)), 0, "another pool's pause does not lock this one");
    }

    function _lockedFees(INAVCalculator.PositionBalance[] memory rows) internal pure returns (uint256 n) {
        for (uint256 i; i < rows.length; ++i) {
            if (rows[i].isLocked) ++n;
        }
    }

    function _assertOnlyFeesLocked(
        INAVCalculator.PositionBalance[] memory before,
        INAVCalculator.PositionBalance[] memory rows,
        string memory why
    ) internal pure {
        assertEq(rows.length, before.length, why);
        uint256 fees;
        for (uint256 i; i < rows.length; ++i) {
            assertEq(rows[i].amount, before[i].amount, why);
            bool isFee = rows[i].positionKind == PositionKind.Fees;
            assertEq(rows[i].isLocked, isFee, why);
            if (isFee) ++fees;
        }
        assertEq(fees, 2, "both Fees legs present");
    }

    //
    // native ether
    //

    /// @notice A native-ether pool reports its ETH side under the ERC-7528 sentinel, never the raw zero.
    /// @dev `registerAsset(address(0), ...)` is rejected by the NAV and `PriceFeedLib` DROPS an unpriceable
    ///      leg silently, so an unmapped zero makes the whole ETH side of a position vanish with no stale
    ///      flag and no error. That exact bug was measured on the Uniswap V4 sibling on 14 Sep 2026.
    function test_nativeCurrencyIsMappedToTheSentinel() public {
        PoolKey memory nativeKey = PoolKey({
            currency0: address(0), currency1: token1, fee: DYNAMIC_FEE, tickSpacing: 10, hooks: address(hook)
        });
        bytes32 nativePoolId = keccak256(abi.encode(nativeKey));
        uint256 nativeRangeId = uint256(keccak256("range/native"));

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = nativeKey;
        meta.registerPoolKeys(keys);

        bytes32 nativeInstance = meta.instanceOf(nativePoolId);
        (PoolKey memory stored, bool registered) = meta.poolKeyOf(nativeInstance);
        assertTrue(registered);
        assertEq(stored.currency0, address(0), "the registry keeps the RAW key, so it still hashes to the pool id");
        assertEq(keccak256(abi.encode(stored)), nativePoolId);
        address[] memory navAssets = meta.underlyingAssetsSupportedForInstances(_instances(nativeInstance));
        assertEq(navAssets[0], NATIVE, "currency0 normalised to the sentinel on read");
        assertEq(navAssets[1], token1, "currency1 untouched");

        hook.setRange(nativeRangeId, nativeKey, TICK_LOWER, TICK_UPPER, true);
        hook.setBalance(holder, nativeRangeId, LIQUIDITY);
        FablesRangeState memory st;
        st.totalShares = LIQUIDITY;
        hook.setRangeState(nativeRangeId, st);
        poolManager.setSlot0(nativePoolId, TickMath.getSqrtRatioAtTick(0), 0, 0, 0);
        poolManager.setPosition(nativePoolId, address(hook), TICK_LOWER, TICK_UPPER, bytes32(0), LIQUIDITY, 0, 0);
        _file(holder, nativeRangeId);

        INAVCalculator.PositionBalance[] memory rows =
            meta.getAdapterPositionsForInstances(holder, _instances(nativeInstance), address(0));
        (uint256 e0,) = _expectedPrincipal(LIQUIDITY);
        assertEq(_amount(rows, NATIVE, PositionKind.Supplied), e0, "ETH principal under the sentinel");
        assertEq(_amount(rows, address(0), PositionKind.Supplied), 0, "never the raw zero address");

        // And the label reads the native symbol out of the registry rather than calling `symbol()` on nothing.
        string[] memory lbl = meta.positionLabels(abi.encode(nativePoolId));
        assertEq(lbl[1], string.concat("ETH/", MockToken(token1).symbol()));
    }

    //
    // registry gate and assetFilter
    //

    /// @notice One unregistered currency drops the WHOLE instance.
    /// @dev NAV values an LP from the sum of its two legs, so a half-priced LP would silently understate it.
    ///      Same rule as `UniswapV3PoolsMetaBalanceAdapter`.
    function test_unregisteredAssetDropsTheInstance() public {
        assertGt(_rows(holder).length, 0, "registered to begin with");
        nav.unregisterAssetHelper(token1);
        assertEq(_rows(holder).length, 0, "one unregistered currency drops both legs");
    }

    /// @notice `assetFilter` gates which legs are emitted, never whether the instance is valued.
    function test_assetFilter() public {
        INAVCalculator.PositionBalance[] memory only1 =
            meta.getAdapterPositionsForInstances(holder, _instances(instance), token1);
        assertGt(only1.length, 0, "filtered rows exist");
        for (uint256 i; i < only1.length; ++i) {
            assertEq(only1[i].balanceAsset.asset, token1, "only the filtered currency");
        }

        // A filter naming neither currency short-circuits to nothing.
        assertEq(
            meta.getAdapterPositionsForInstances(holder, _instances(instance), makeAddr("other")).length,
            0,
            "filter matching neither currency"
        );
    }

    function test_underlyingAssetsForInstances() public view {
        address[] memory assets = meta.underlyingAssetsSupportedForInstances(_instances(instance));
        assertEq(assets.length, 2);
        assertEq(assets[0], token0);
        assertEq(assets[1], token1);
        // A pool with no registered preimage names nothing: V4 pool ids are one-way.
        assertEq(meta.underlyingAssetsSupportedForInstances(_instances(keccak256("unknown"))).length, 0);
        // The raw pool id is not this adapter's coordinate.
        assertEq(meta.underlyingAssetsSupportedForInstances(_instances(poolId)).length, 0, "raw pool id");
    }

    //
    // consented buckets and the read path
    //

    /// @notice A third party cannot write into a holder's bucket, even with a range the holder really holds.
    function test_strangerCannotFile() public {
        address stranger = makeAddr("stranger");
        uint256 gift = uint256(keccak256("gift"));
        hook.setRange(gift, key, TICK_LOWER, TICK_UPPER, true);
        hook.setBalance(holder, gift, 1);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, holder));
        _fileAs(stranger, holder, gift);
    }

    /// @notice Shares gifted into a range nobody consented to file are never read, let alone valued.
    function test_giftedSharesInAnUnfiledRangeAreNeverWalked() public {
        INAVCalculator.PositionBalance[] memory before = _rows(holder);
        uint256 gift = uint256(keccak256("gift"));
        hook.setRange(gift, key, TICK_LOWER, TICK_UPPER, true);
        hook.setBalance(holder, gift, LIQUIDITY);

        vm.expectCall(address(hook), abi.encodeCall(MockFablesHook.balanceOf, (holder, gift)), 0);
        INAVCalculator.PositionBalance[] memory afterGift = _rows(holder);
        assertEq(afterGift.length, before.length, "row count");
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterGift[i].amount, before[i].amount, "amount");
            assertEq(afterGift[i].positionInstanceId, bytes32(RANGE_ID), "only the filed range");
        }
    }

    /// @notice A contract answering with the real PoolKey never reaches the walk: the index refuses it.
    function test_forgedHookCannotBeFiled() public {
        MockForgedHook forged = new MockForgedHook(key, type(uint128).max, TICK_LOWER, TICK_UPPER);
        uint256[] memory ids = new uint256[](1);
        ids[0] = RANGE_ID;
        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(FablesRangeIndex.HookMismatch.selector, address(forged), RANGE_ID, address(hook))
        );
        index.file(holder, address(forged), ids);
    }

    /// @notice A filed range whose preimage no longer hashes to the instance's pool is not valued.
    /// @dev Check 2, defence in depth: the index validated the key at filing, and the read re-checks it.
    function test_rangeWhosePreimageNoLongerMatchesThePoolIsNotValued() public {
        PoolKey memory otherKey = key;
        otherKey.tickSpacing = 60;
        hook.setRange(RANGE_ID, otherKey, TICK_LOWER, TICK_UPPER, true);
        assertEq(_rows(holder).length, 0, "wrong pool");
    }

    /// @notice A filed range the holder has exited, with nothing owed, contributes nothing before anyone prunes.
    function test_staleRangeEntryIsNotValued() public {
        hook.setBalance(holder, RANGE_ID, 0);
        _seedRange(holder, 0, 0, 0, 0);
        assertEq(_rows(holder).length, 0, "an emptied range was still valued");
        assertTrue(index.isFiled(holder, poolId, RANGE_ID), "the entry is still filed");
        (uint256 valued, uint256 filedLive,) = meta.coverage(holder);
        assertEq(valued, 0);
        assertEq(filedLive, 0, "a dead entry is not live");
    }

    /// @notice A hook that says `set == false` for the range is not valued.
    function test_rangeWithoutAPreimageIsNotValued() public {
        hook.setRange(RANGE_ID, key, TICK_LOWER, TICK_UPPER, false);
        assertEq(_rows(holder).length, 0, "no preimage, no valuation");
    }

    /// @notice A full bucket in one pool does not hide a range in another pool on the same hook.
    function test_fullBucketInOnePoolDoesNotHideAnotherPool() public {
        address crowded = makeAddr("crowded");
        _fileMany(crowded, crowded, _openRanges(key, crowded, 64, 1));

        PoolKey memory keyB = key;
        keyB.tickSpacing = 60;
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = keyB;
        meta.registerPoolKeys(keys);
        bytes32 instanceB = meta.instanceOf(keccak256(abi.encode(keyB)));
        uint256[] memory idsB = _openRanges(keyB, crowded, 1, 2);
        _fileMany(crowded, crowded, idsB);

        INAVCalculator.PositionBalance[] memory rowsB =
            meta.getAdapterPositionsForInstances(crowded, _instances(instanceB), address(0));
        assertGt(_countKind(rowsB, PositionKind.Supplied), 0, "pool B is valued");
        for (uint256 i; i < rowsB.length; ++i) {
            assertEq(rowsB[i].positionInstanceId, bytes32(idsB[0]), "pool B's own range");
        }
        assertEq(meta.instanceValued(crowded, instance), 64, "pool A's full bucket is valued too");
    }

    /// @notice The Sickle is walked first and the account gets what is left of the shared budget.
    /// @dev 64 live ranges in the Sickle's bucket exhaust {SickleHeldPositions.INSTANCE_BUDGET}, so the account's own
    ///      range is not valued — and {coverage} says so rather than reading complete.
    function test_sharedBudgetWalksTheSickleFirst() public {
        (address safe, address sickle) = _safeWithSickle("budgetSafe");
        _fileMany(safe, sickle, _openRanges(key, sickle, 64, 3));
        uint256[] memory own = _openRanges(key, safe, 1, 4);
        _fileMany(safe, safe, own);

        assertEq(meta.INSTANCE_BUDGET(), 64);
        INAVCalculator.PositionBalance[] memory rows = _rows(safe);
        for (uint256 i; i < rows.length; ++i) {
            assertTrue(rows[i].positionInstanceId != bytes32(own[0]), "the account's range was walked");
        }
        assertEq(meta.instanceValued(safe, instance), 64);
        (uint256 valued, uint256 filedLive, uint256 unkeyed) = meta.coverage(safe);
        assertEq(valued, 64, "valued");
        assertEq(filedLive, 65, "the account's live range is counted, so the gap shows");
        assertEq(unkeyed, 0);
    }

    //
    // the pool-key registry
    //

    /// @notice No registered PoolKey, no rows — and {coverage} counts the instance as `unkeyed`.
    function test_unkeyedGovernedInstanceValuesNothingAndShowsInCoverage() public {
        FablesSickleRangesMetaBalanceAdapter fresh = new FablesSickleRangesMetaBalanceAdapter(
            address(poolManager), address(index), address(sickleFactory), address(nav)
        );
        nav.setMetaInstances(address(fresh), _instances(instance));
        (, bool registered) = fresh.poolKeyOf(instance);
        assertFalse(registered);
        assertEq(fresh.getAdapterPositionsForInstances(holder, _instances(instance), address(0)).length, 0);
        (uint256 valued, uint256 filedLive, uint256 unkeyed) = fresh.coverage(holder);
        assertEq(valued, 0);
        assertEq(filedLive, 0);
        assertEq(unkeyed, 1, "the unkeyed governed instance is a coverage gap");

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = key;
        fresh.registerPoolKeys(keys);
        assertGt(fresh.getAdapterPositionsForInstances(holder, _instances(instance), address(0)).length, 0);
        (valued, filedLive, unkeyed) = fresh.coverage(holder);
        assertEq(valued, 1);
        assertEq(filedLive, 1);
        assertEq(unkeyed, 0);
    }

    /// @notice A key is only ever stored under the instance it hashes to, and the first write wins.
    function test_registerPoolKeysIsSelfValidatingAndIdempotent() public {
        (PoolKey memory stored, bool registered) = meta.poolKeyOf(instance);
        assertTrue(registered);
        assertEq(keccak256(abi.encode(stored)), poolId, "the stored key IS the preimage");
        assertEq(stored.hooks, address(hook));

        PoolKey memory impostor = key;
        impostor.hooks = address(new MockForgedHook(key, 1, TICK_LOWER, TICK_UPPER));
        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = impostor;
        keys[1] = key;
        meta.registerPoolKeys(keys);
        (stored,) = meta.poolKeyOf(instance);
        assertEq(stored.hooks, address(hook), "a different key hashes to a different instance");
        (stored, registered) = meta.poolKeyOf(meta.instanceOf(keccak256(abi.encode(impostor))));
        assertTrue(registered, "the impostor landed under its own instance");
        assertEq(stored.hooks, impostor.hooks);
    }

    /// @notice The recorded hook is the one the KEY names, never the contract that was asked.
    function test_learnPoolKeysRecordsTheKeysHookNotTheCaller() public {
        FablesSickleRangesMetaBalanceAdapter fresh = new FablesSickleRangesMetaBalanceAdapter(
            address(poolManager), address(index), address(sickleFactory), address(nav)
        );
        MockForgedHook forged = new MockForgedHook(key, type(uint128).max, TICK_LOWER, TICK_UPPER);
        uint256[] memory ids = new uint256[](1);
        ids[0] = RANGE_ID;
        fresh.learnPoolKeys(address(forged), ids);

        (PoolKey memory stored, bool registered) = fresh.poolKeyOf(instance);
        assertTrue(registered);
        assertEq(stored.hooks, address(hook), "the forger recorded the real hook");
        assertEq(stored.currency0, token0);
        assertEq(stored.currency1, token1);
    }

    function test_learnPoolKeysRejectsAnUnknownRange() public {
        uint256[] memory ids = new uint256[](1);
        ids[0] = uint256(keccak256("never deposited into"));
        vm.expectRevert(
            abi.encodeWithSelector(FablesSickleRangesMetaBalanceAdapter.UnknownRange.selector, address(hook), ids[0])
        );
        meta.learnPoolKeys(address(hook), ids);
    }

    //
    // the Sickle indirection
    //

    /// @notice A range held by the account's Sickle, filed by the Safe that owns it, is reported as the account's.
    function test_sickleHeldRangeIsReportedForTheOwner() public {
        (address safe, address sickle) = _safeWithSickle("safe");
        assertEq(_rows(safe).length, 0, "the Safe itself holds nothing");

        _seedRange(sickle, LIQUIDITY, 0, 5, 7);
        _fileAs(safe, sickle, RANGE_ID);

        INAVCalculator.PositionBalance[] memory rows = _rows(safe);
        (uint256 e0,) = _expectedPrincipal(LIQUIDITY);
        assertEq(_amount(rows, token0, PositionKind.Supplied), e0, "the Sickle's principal counts as the Safe's");
        assertEq(meta.sickleOf(safe), sickle, "both directions agree");
    }

    /// @notice Rows come back account first, then Sickle.
    function test_rowsAreAccountFirstThenSickle() public {
        (address safe, address sickle) = _safeWithSickle("orderSafe");
        uint256[] memory sickleIds = _openRanges(key, sickle, 1, 5);
        uint256[] memory ownIds = _openRanges(key, safe, 1, 6);
        _fileMany(safe, sickle, sickleIds);
        _fileMany(safe, safe, ownIds);

        INAVCalculator.PositionBalance[] memory rows = _rows(safe);
        assertGt(rows.length, 1);
        assertEq(rows[0].positionInstanceId, bytes32(ownIds[0]), "the account's rows lead");
        assertEq(rows[rows.length - 1].positionInstanceId, bytes32(sickleIds[0]), "the Sickle's rows follow");
    }

    /// @notice A Sickle whose `owner()` names someone else is never admitted.
    function test_unattestedSickleIsNotAdmitted() public {
        address safe = makeAddr("safe2");
        MockSickle sickle = new MockSickle(makeAddr("someone else"));
        sickleFactory.setSickle(safe, address(sickle));

        _seedRange(address(sickle), LIQUIDITY, 0, 5, 7);
        _file(address(sickle), RANGE_ID);

        assertEq(meta.sickleOf(safe), address(0), "reverse attestation fails");
        assertEq(_rows(safe).length, 0, "and nothing is borrowed from it");
    }

    //
    // coverage
    //

    /// @notice {coverage} compares what is valued with what is filed and live; it cannot see an unfiled range.
    function test_coverage() public {
        (uint256 valued, uint256 filedLive, uint256 unkeyed) = meta.coverage(holder);
        assertEq(valued, 1);
        assertEq(filedLive, 1);
        assertEq(unkeyed, 0);

        // A second genuine range moves nothing until it is filed: ERC-6909 has no per-holder count to compare to.
        uint256 second = uint256(keccak256("range/B"));
        hook.setRange(second, key, TICK_LOWER, TICK_UPPER, true);
        hook.setBalance(holder, second, 1);
        (valued, filedLive,) = meta.coverage(holder);
        assertEq(filedLive, 1, "invisible until filed");

        _file(holder, second);
        (valued, filedLive,) = meta.coverage(holder);
        assertEq(valued, 2);
        assertEq(filedLive, 2);

        // An unregistered currency stops valuation while the entries stay live: the gap shows.
        nav.unregisterAssetHelper(token1);
        (valued, filedLive,) = meta.coverage(holder);
        assertEq(valued, 0, "nothing valued");
        assertEq(filedLive, 2, "both still live");
    }

    /// @notice One governed instance whose valuation reverts no longer reverts {coverage} for every instance: it
    ///         counts zero in `valued` while its filed entry still counts in `filedLive`, so the gap shows.
    function test_coverageSurvivesARevertingInstance() public {
        MockFablesHook badHook = new MockFablesHook(feeRecipient);
        PoolKey memory badKey = key;
        badKey.hooks = address(badHook);
        bytes32 badPool = keccak256(abi.encode(badKey));
        uint256 badRange = uint256(keccak256("range/bad"));
        badHook.setRange(badRange, badKey, TICK_LOWER, TICK_UPPER, true);
        badHook.setBalance(holder, badRange, LIQUIDITY);
        uint256[] memory ids = new uint256[](1);
        ids[0] = badRange;
        vm.prank(holder);
        index.file(holder, address(badHook), ids);

        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = badKey;
        meta.registerPoolKeys(keys);
        bytes32[] memory both = new bytes32[](2);
        both[0] = meta.instanceOf(badPool);
        both[1] = instance;
        nav.setMetaInstances(address(meta), both);

        badHook.setBalanceOfReverts(true);
        vm.expectRevert();
        meta.instanceValued(holder, both[0]);

        (uint256 valued, uint256 filedLive, uint256 unkeyed) = meta.coverage(holder);
        assertEq(valued, 1, "the healthy instance is still valued");
        assertEq(filedLive, 2, "the reverting instance's entry is not proven empty, so it stays in the denominator");
        assertEq(unkeyed, 0);
    }

    /// @notice A hook answering `userPosition` short is not proof of an empty range: the entry counts live in
    ///         {coverage}, where the index (which may only prune what values at nothing) reads it as dead.
    function test_shortUserPositionReplyCountsLive() public {
        hook.setBalance(holder, RANGE_ID, 0);
        hook.setUserPositionShort(true);

        (uint256 valued, uint256 filedLive,) = meta.coverage(holder);
        assertEq(valued, 0, "the walk cannot decode the reply, so nothing is valued");
        assertEq(filedLive, 1, "an unanswered read keeps the entry in the denominator");

        index.prune(holder, poolId, _oneId(RANGE_ID));
        assertFalse(index.isFiled(holder, poolId, RANGE_ID), "the index's fail-open side prunes it");
    }

    /// @notice The revival grief end to end: with a full bucket of dead ranges revived by gifted shares, the fund's
    ///         new range cannot be filed or reclaimed into, and is valued once {FablesRangeIndex.replace} swaps it in.
    function test_replacedRangeIsValuedAfterTheRevivalGrief() public {
        address fund = makeAddr("fund");
        address keeper = makeAddr("keeper");
        vm.prank(fund);
        index.setFiler(keeper, true);

        uint256[] memory old = _openRanges(key, fund, 64, 11);
        _fileMany(fund, fund, old);
        FablesUserPosition memory empty;
        for (uint256 i; i < old.length; ++i) {
            hook.setUserPosition(old[i], fund, empty);
            hook.setBalance(fund, old[i], 1); // re-centred away, then one share gifted back
        }

        uint256 fresh = _openRanges(key, fund, 1, 12)[0];
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.BucketFull.selector, fund, poolId));
        index.file(fund, address(hook), _oneId(fresh));
        assertFalse(_hasRange(_rows(fund), fresh), "the new range is not valued");

        vm.prank(keeper);
        index.replace(fund, address(hook), old[0], fresh);

        INAVCalculator.PositionBalance[] memory rows = _rows(fund);
        assertTrue(_hasRange(rows, fresh), "the new range is walked");
        assertFalse(_hasRange(rows, old[0]), "the evicted range is not");
        // `_openRanges(key, fund, 1, 12)` puts the fresh range on ticks [-12_010, 12_010].
        (uint256 e0,) = LiquidityAmounts.getAmountsForLiquidity(
            TickMath.getSqrtRatioAtTick(0),
            TickMath.getSqrtRatioAtTick(-12_010),
            TickMath.getSqrtRatioAtTick(12_010),
            LIQUIDITY
        );
        uint256 principal0;
        for (uint256 i; i < rows.length; ++i) {
            if (rows[i].positionInstanceId == bytes32(fresh) && rows[i].positionKind == PositionKind.Supplied) {
                if (rows[i].balanceAsset.asset == token0) principal0 += rows[i].amount;
            }
        }
        assertEq(principal0, e0, "valued at its full principal");
    }

    function _oneId(uint256 id) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = id;
    }

    function _hasRange(INAVCalculator.PositionBalance[] memory rows, uint256 rangeId) internal pure returns (bool) {
        for (uint256 i; i < rows.length; ++i) {
            if (rows[i].positionInstanceId == bytes32(rangeId)) return true;
        }
        return false;
    }

    //
    // the PoolKey registry marker
    //

    /// @notice A key with `currency1 == address(0)` is skipped: zero is the "no key" marker, so storing it would
    ///         record nothing while claiming a registration.
    function test_registerPoolKeysSkipsAZeroCurrency1Key() public {
        PoolKey memory bad = PoolKey({
            currency0: address(0), currency1: address(0), fee: DYNAMIC_FEE, tickSpacing: 10, hooks: address(hook)
        });
        bytes32 badInstance = meta.instanceOf(keccak256(abi.encode(bad)));
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = bad;

        vm.recordLogs();
        meta.registerPoolKeys(keys);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics[0] != FablesSickleRangesMetaBalanceAdapter.PoolKeyRegistered.selector,
                "no registration event"
            );
        }
        (, bool registered) = meta.poolKeyOf(badInstance);
        assertFalse(registered);
    }

    //
    // gas
    //

    /// @notice A full shared budget — 32 ranges in the Sickle and 32 in the account, every range on its own ticks and
    ///         its own V4 position, a claim fee in force and an unsynced backlog — read COLD.
    /// @dev Every contract the read touches is cooled first, so the figure is a first-touch NAV read, not a warm
    ///      re-read. 64 ranges x (2 principal + 2 fee legs).
    function test_coldGas_fullBudgetAcrossBothHolders() public {
        (address safe, address sickle) = _safeWithSickle("gasSafe");
        _fileMany(safe, sickle, _openRanges(key, sickle, 32, 7));
        _fileMany(safe, safe, _openRanges(key, safe, 32, 8));

        vm.cool(address(meta));
        vm.cool(address(index));
        vm.cool(address(hook));
        vm.cool(address(poolManager));
        vm.cool(address(nav));
        vm.cool(address(sickleFactory));
        vm.cool(sickle);
        vm.cool(token0);
        vm.cool(token1);

        bytes32[] memory ins = _instances(instance);
        uint256 startGas = gasleft();
        INAVCalculator.PositionBalance[] memory rows = meta.getAdapterPositionsForInstances(safe, ins, address(0));
        uint256 used = startGas - gasleft();
        emit log_named_uint("cold gas, one instance, 32 + 32 ranges", used);

        assertEq(rows.length, 64 * 4, "every range valued, four legs each");
        assertLt(used, GAS_PIN, "cold read of a full instance budget");
    }

    /// @dev Measured cold: 11,281,908 gas (~176k per range on these mocks). Pinned with ~10% headroom.
    uint256 internal constant GAS_PIN = 12_400_000;
}
