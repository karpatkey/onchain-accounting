// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

// forge-lint: disable-next-line(unaliased-plain-import)
import "test/SuperTest.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {BaseCustomPriceFeed} from "src/prices/BaseCustomPriceFeed.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {Mock_CustomPriceFeed, Mock_PriceOracleChainlink} from "test/mocks/price_oracles.sol";

/// @dev Placed over a registered feed with `vm.etch`: feeds are proxies, so one that was fine at registration can
///      start answering like this later. The mode sits in a slot no mock uses.
contract BrokenFeed {
    enum Mode {
        Revert,
        Empty,
        Short,
        BadWord,
        BurnGas,
        NoCode,
        // The rest are working feeds.
        Exact,
        Oversized,
        Huge
    }

    bytes32 internal constant MODE_SLOT = keccak256("BrokenFeed.mode");

    fallback() external {
        bytes32 slot = MODE_SLOT;
        uint256 mode;
        assembly {
            mode := sload(slot)
        }
        bool isRound = msg.sig == IRound.latestRoundData.selector;
        uint256 size = isRound ? 160 : 64;
        if (Mode(mode) == Mode.Revert) revert("broken");
        if (Mode(mode) == Mode.Empty) return;
        if (Mode(mode) == Mode.BurnGas) while (true) {}

        // Otherwise a plausible fresh answer, so only the shape can make it fail.
        bytes memory words = isRound
            ? abi.encode(uint256(1), uint256(5e8), block.timestamp, block.timestamp, uint256(1))
            : abi.encode(uint256(5e8), uint256(0));
        if (Mode(mode) == Mode.BadWord) {
            if (!isRound && msg.sig != IRound.getLatestPrice.selector) revert("no invalid word exists for two uints");
            uint256 offset = isRound ? 0x20 : 0x40; // round id wider than uint80; `stale` that is not a bool
            assembly {
                mstore(add(words, offset), not(0))
            }
        }
        if (Mode(mode) == Mode.Short) size -= 1;
        if (Mode(mode) == Mode.Oversized) size += 32;
        if (Mode(mode) == Mode.Huge) size = 400_000;
        assembly {
            return(add(words, 0x20), size)
        }
    }
}

/// @dev A working feed that spends about `COST` gas before each answer. The original mock's code sits behind it, so it
///      answers the same from the same storage.
contract SlowFeed {
    address internal immutable IMPLEMENTATION;
    uint256 internal immutable COST;

    constructor(bytes memory code, uint256 cost) {
        bytes memory init = abi.encodePacked(hex"61", uint16(code.length), hex"80600a3d393df3", code);
        address implementation;
        assembly {
            implementation := create(0, add(init, 0x20), mload(init))
        }
        require(implementation.code.length == code.length, "copy failed");
        IMPLEMENTATION = implementation;
        COST = cost;
    }

    fallback() external {
        uint256 start = gasleft();
        while (start - gasleft() < COST) {}
        (bool ok, bytes memory ret) = IMPLEMENTATION.delegatecall(msg.data);
        assembly {
            if iszero(ok) { revert(add(ret, 0x20), mload(ret)) }
            return(add(ret, 0x20), mload(ret))
        }
    }
}

/// @dev The production NAV-sourced feed with a rate of 1. It catches a failed base read and answers stale.
contract NavSourcedFeed is BaseCustomPriceFeed {
    constructor(address asset, address nav, address base) BaseCustomPriceFeed(asset, nav, base) {}

    function _rate() internal pure override returns (uint256) {
        return 1e18;
    }
}

interface IRound {
    function getLatestPrice() external view returns (uint256, bool);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @title A broken feed must count as failed, never revert the price or NAV read
/// @notice Every way a feed can break must read exactly like a plain revert, which was always contained: a broken
///         primary is unusable, a broken monitor is not counted, a broken sequencer feed means the sequencer is down.
///         One test per way of breaking, each over every feed type in every role.
contract BrokenFeedReadsTest is SuperTest {
    address internal constant USD = address(0);
    /// @dev Enough for every feed a read touches to burn its whole allowance.
    uint256 internal constant READ_GAS = 30_000_000;

    struct Placement {
        string name;
        address asset;
        address feed;
    }

    Placement[] internal placements;

    function setUp() public {
        setupAll();
        weth.mint(address(safe), 1 ether);
        dai.mint(address(safe), 1000 ether);

        address chainlink = address(new Mock_PriceOracleChainlink("Chainlink monitor", 100_000_000, 8));
        address redstone = address(new Mock_PriceOracleChainlink("Redstone monitor", 100_000_000, 8));
        address api3 = address(new Mock_PriceOracleChainlink("API3 monitor", 1 ether, 18));
        address custom = address(new Mock_CustomPriceFeed("Custom monitor", address(weth), 324_057_000_000, 8));
        vm.startPrank(navCalculatorManager);
        nav.setDivergenceTolerance(address(dai), 250);
        nav.setDivergenceTolerance(address(weth), 250);
        nav.addMonitorFeed(address(dai), chainlink, IPrices.PriceType.Chainlink, 1 days);
        nav.addMonitorFeed(address(dai), redstone, IPrices.PriceType.Redstone, 1 days);
        nav.addMonitorFeed(address(dai), api3, IPrices.PriceType.API3, 1 days);
        nav.addMonitorFeed(address(weth), custom, IPrices.PriceType.Custom, 1 days);
        vm.stopPrank();

        placements.push(Placement("Chainlink primary", address(dai), address(daiAdapter)));
        placements.push(Placement("Custom primary", address(weth), address(wethAdapter)));
        placements.push(Placement("Chainlink monitor", address(dai), chainlink));
        placements.push(Placement("Redstone monitor", address(dai), redstone));
        placements.push(Placement("API3 monitor", address(dai), api3));
        placements.push(Placement("Custom monitor", address(weth), custom));
        placements.push(Placement("sequencer feed", address(dai), address(sequencerUptimeFeed)));
    }

    // -------------------------------------------------------------------------
    // The reference: what a reverting feed does
    // -------------------------------------------------------------------------

    function test_revertingPrimary_isUnusable() public {
        for (uint256 i; i < 2; ++i) {
            uint256 snapshot = vm.snapshotState();
            _break(placements[i].feed, BrokenFeed.Mode.Revert);
            (int256 price,, bool stale,) = nav.latestPrice(placements[i].asset);
            assertEq(price, 0, placements[i].name);
            assertTrue(stale, placements[i].name);
            INAVCalculator.NAV memory n = nav.getAccountNav(address(safe), USD);
            assertEq(n.stalePriceAssets.length, 1);
            assertEq(n.stalePriceAssets[0].asset, placements[i].asset);
            vm.revertToState(snapshot);
        }
    }

    function test_revertingMonitor_changesOnlyTheMonitorCount() public {
        int256 value = nav.getAccountNav(address(safe), USD).value;
        for (uint256 i = 2; i < 6; ++i) {
            uint256 snapshot = vm.snapshotState();
            INAVCalculator.PriceFeedData memory healthy = nav.getPriceData(placements[i].asset);
            _break(placements[i].feed, BrokenFeed.Mode.Revert);
            INAVCalculator.PriceFeedData memory broken = nav.getPriceData(placements[i].asset);
            assertEq(broken.monitorFeedCount, healthy.monitorFeedCount - 1, placements[i].name);
            broken.monitorFeedCount = healthy.monitorFeedCount;
            assertEq(abi.encode(broken), abi.encode(healthy), placements[i].name);
            INAVCalculator.NAV memory n = nav.getAccountNav(address(safe), USD);
            assertEq(n.value, value, placements[i].name);
            // DAI keeps two working monitors; WETH loses its only one.
            assertEq(n.monitorsUnhealthyPriceAssets.length, placements[i].asset == address(weth) ? 1 : 0);
            vm.revertToState(snapshot);
        }
    }

    function test_revertingSequencerFeed_meansDown() public {
        assertFalse(nav.checkL2SequencerUptime(), "premise");
        _break(address(sequencerUptimeFeed), BrokenFeed.Mode.Revert);
        assertTrue(nav.checkL2SequencerUptime());
    }

    // -------------------------------------------------------------------------
    // Every other way of breaking reads the same
    // -------------------------------------------------------------------------

    function test_emptyReply_primaryReadsLikeARevert() public {
        _assertPrimaryReadsLikeARevert(BrokenFeed.Mode.Empty);
    }

    function test_shortReply_primaryReadsLikeARevert() public {
        _assertPrimaryReadsLikeARevert(BrokenFeed.Mode.Short);
    }

    function test_outOfRangeWord_primaryReadsLikeARevert() public {
        _assertPrimaryReadsLikeARevert(BrokenFeed.Mode.BadWord);
    }

    function test_noCode_primaryReadsLikeARevert() public {
        _assertPrimaryReadsLikeARevert(BrokenFeed.Mode.NoCode);
    }

    function test_burningGas_primaryReadsLikeARevert() public {
        _assertPrimaryReadsLikeARevert(BrokenFeed.Mode.BurnGas);
    }

    function test_emptyReply_monitorReadsLikeARevert() public {
        _assertMonitorReadsLikeARevert(BrokenFeed.Mode.Empty);
    }

    function test_shortReply_monitorReadsLikeARevert() public {
        _assertMonitorReadsLikeARevert(BrokenFeed.Mode.Short);
    }

    function test_outOfRangeWord_monitorReadsLikeARevert() public {
        _assertMonitorReadsLikeARevert(BrokenFeed.Mode.BadWord);
    }

    function test_noCode_monitorReadsLikeARevert() public {
        _assertMonitorReadsLikeARevert(BrokenFeed.Mode.NoCode);
    }

    function test_burningGas_monitorReadsLikeARevert() public {
        _assertMonitorReadsLikeARevert(BrokenFeed.Mode.BurnGas);
    }

    function test_brokenSequencerFeed_readsLikeARevert() public {
        for (uint256 mode = 1; mode <= uint256(BrokenFeed.Mode.NoCode); ++mode) {
            _assertReadsLikeARevert(placements[6], BrokenFeed.Mode(mode));
        }
    }

    /// @dev Uncapped, one burning feed left the rest of the read 1/64 of its gas.
    function test_burningFeed_costsABoundedAmount() public {
        for (uint256 i; i < placements.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            _break(placements[i].feed, BrokenFeed.Mode.BurnGas);
            uint256 gasBefore = gasleft();
            nav.latestPrice(placements[i].asset);
            assertLt(gasBefore - gasleft(), 4_000_000, placements[i].name);
            vm.revertToState(snapshot);
        }
    }

    /// @dev Only the timestamp read of a Custom feed breaks. Like a revert there, it leaves a feed with a price and no
    ///      timestamp, which is still used.
    function test_brokenTimestampOfCustomFeed_keepsThePrice() public {
        (int256 before,,,) = nav.latestPrice(address(weth));
        vm.mockCall(address(wethAdapter), abi.encodeCall(IRound.latestRoundData, ()), hex"01");
        (int256 price,, bool stale,) = nav.latestPrice(address(weth));
        assertEq(price, before);
        assertFalse(stale);
    }

    // -------------------------------------------------------------------------
    // Working feeds that must keep working
    // -------------------------------------------------------------------------

    /// @dev ABI replies may carry extra data. It is ignored, and never copied into the NAV's memory.
    function test_longerReply_readsLikeAnExactOne() public {
        for (uint256 i; i < placements.length; ++i) {
            bytes memory exact = _readsWhenBroken(placements[i], BrokenFeed.Mode.Exact);
            assertEq(_readsWhenBroken(placements[i], BrokenFeed.Mode.Oversized), exact, placements[i].name);
            assertEq(_readsWhenBroken(placements[i], BrokenFeed.Mode.Huge), exact, placements[i].name);
        }
        _break(address(daiAdapter), BrokenFeed.Mode.Huge);
        uint256 gasBefore = gasleft();
        (int256 price,, bool stale,) = nav.latestPrice(address(dai));
        // The feed itself spends about 340k building 400 KB; copying it would cost the NAV as much again.
        assertLt(gasBefore - gasleft(), 500_000, "the extra data was copied");
        assertEq(price, 5e8);
        assertFalse(stale);
    }

    /// @dev Too little gas is the caller's fault, not the feed's: a read must revert, never answer with price 0 or
    ///      without a monitor. The feed is about as expensive as the costliest live one (NXM), so the 1/64 of gas left
    ///      after starving it is enough to finish the read with a wrong answer.
    function test_tooLittleGas_revertsInsteadOfDroppingTheFeed() public {
        for (uint256 i; i < placements.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            Placement memory p = placements[i];
            vm.etch(p.feed, address(new SlowFeed(p.feed.code, 500_000)).code);
            bytes memory full = _priceData(p.asset, gasleft());
            uint256 answered;
            uint256 refused;
            for (uint256 gasLimit = 200_000; gasLimit < 2_000_000; gasLimit += 25_000) {
                try this.priceData(p.asset, gasLimit) returns (bytes memory data) {
                    assertEq(data, full, string.concat(p.name, ": starved read gave another answer"));
                    ++answered;
                } catch (bytes memory err) {
                    // Empty data is a plain out-of-gas just after the feed answered: also a refusal, only unnamed.
                    if (err.length == 0) continue;
                    assertEq(err, abi.encodeWithSelector(IPrices.FeedReadOutOfGas.selector, p.feed), p.name);
                    ++refused;
                }
            }
            assertGt(answered, 0, p.name);
            assertGt(refused, 0, p.name);
            vm.revertToState(snapshot);
        }
    }

    // A NAV-sourced feed catches its own starved read of the base price and answers "stale, 0", so its call succeeds.
    // The base is read twice per inner read, so each base feed costs half.

    function test_tooLittleGas_navSourcedFeed_150kInnerRead() public {
        _assertNavSourcedNeverStarvesSilently(150_000);
    }

    function test_tooLittleGas_navSourcedFeed_500kInnerRead() public {
        _assertNavSourcedNeverStarvesSilently(500_000);
    }

    function test_tooLittleGas_navSourcedFeed_2500kInnerRead() public {
        _assertNavSourcedNeverStarvesSilently(2_500_000);
    }

    /// @dev One asset has a NAV-sourced primary, the other a NAV-sourced monitor that disagrees beside one that agrees.
    function _assertNavSourcedNeverStarvesSilently(uint256 innerCost) internal {
        Mock_ERC20 priced = new Mock_ERC20("PRICED", 18);
        Mock_ERC20 monitored = new Mock_ERC20("MONITORED", 18);
        priced.mint(address(safe), 1 ether);
        monitored.mint(address(safe), 1 ether);
        address priceFeed = address(new NavSourcedFeed(address(priced), address(nav), address(dai)));
        address monitor = address(new NavSourcedFeed(address(monitored), address(nav), address(dai)));
        address two = address(new Mock_PriceOracleChainlink("Two dollars", 200_000_000, 8));
        address alsoTwo = address(new Mock_PriceOracleChainlink("Also two dollars", 200_000_000, 8));
        vm.startPrank(navCalculatorManager);
        nav.registerAsset(address(priced), priceFeed, IPrices.PriceType.Custom, 1 days);
        nav.registerAsset(address(monitored), two, IPrices.PriceType.Chainlink, 1 days);
        nav.setDivergenceTolerance(address(monitored), 1000);
        nav.addMonitorFeed(address(monitored), alsoTwo, IPrices.PriceType.Chainlink, 1 days);
        nav.addMonitorFeed(address(monitored), monitor, IPrices.PriceType.Custom, 1 days);
        vm.stopPrank();
        vm.etch(address(daiAdapter), address(new SlowFeed(address(daiAdapter).code, innerCost / 2)).code);

        (int256 price,, bool stale,) = nav.latestPrice(address(priced));
        assertEq(price, 1e8, "premise: priced from the base");
        assertFalse(stale, "premise: fresh");
        assertTrue(nav.getPriceData(address(monitored)).irregular, "premise: the monitor disagrees");

        _sweep("latestPrice", abi.encodeCall(nav.latestPrice, (address(priced))));
        _sweep("getPriceData", abi.encodeCall(nav.getPriceData, (address(monitored))));
        _sweep("getAccountNav", abi.encodeCall(nav.getAccountNav, (address(safe), USD)));
    }

    /// @dev Every gas limit in 4% steps up to past the full cost: the full answer or a revert.
    function _sweep(string memory name, bytes memory call) internal view {
        uint256 cost = gasleft();
        (, bytes memory full) = address(nav).staticcall(call);
        cost -= gasleft();
        uint256 wrong;
        uint256 named;
        bool ok;
        for (uint256 gasLimit = 60_000; gasLimit < cost * 5 / 4; gasLimit += gasLimit / 25) {
            bytes memory ret;
            (ok, ret) = address(nav).staticcall{gas: gasLimit}(call);
            if (ok && keccak256(ret) != keccak256(full)) ++wrong;
            if (!ok && bytes4(ret) == IPrices.FeedReadOutOfGas.selector) ++named;
        }
        assertEq(wrong, 0, string.concat(name, ": gas limits that gave a wrong answer"));
        assertGt(named, 0, name);
        assertTrue(ok, string.concat(name, ": enough gas must answer"));
    }

    // -------------------------------------------------------------------------
    // Registration refuses what the reads would fail
    // -------------------------------------------------------------------------

    function test_registrationRefusesAFeedTheReadsWouldFail() public {
        for (uint256 i = 2; i < 6; ++i) {
            Placement memory p = placements[i];
            IPrices.PriceFeedConfig[] memory monitors = nav.getMonitorFeeds(p.asset);
            IPrices.PriceType priceType = monitors[p.asset == address(weth) ? 0 : i - 2].priceType;
            BrokenFeed.Mode[4] memory modes =
                [BrokenFeed.Mode.Revert, BrokenFeed.Mode.Short, BrokenFeed.Mode.BadWord, BrokenFeed.Mode.BurnGas];
            nav.checkPriceOracleSupport(p.asset, p.feed, priceType);
            for (uint256 j; j < modes.length; ++j) {
                // Both reads of a Custom feed, one at a time; the other types have only the round.
                for (uint256 k = priceType == IPrices.PriceType.Custom ? 0 : 1; k < 2; ++k) {
                    uint256 snapshot = vm.snapshotState();
                    bytes4 selector = k == 0 ? IRound.getLatestPrice.selector : IRound.latestRoundData.selector;
                    address broken = address(new BrokenFeed());
                    vm.mockFunction(p.feed, broken, abi.encodeWithSelector(selector));
                    vm.store(p.feed, keccak256("BrokenFeed.mode"), bytes32(uint256(modes[j])));
                    vm.expectRevert(IPrices.InvalidPriceOracle.selector);
                    nav.checkPriceOracleSupport(p.asset, p.feed, priceType);
                    vm.clearMockedCalls();
                    vm.revertToState(snapshot);
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    /// @dev External so a starved read can be caught. Everything `getPriceData` says, monitor count included.
    function priceData(address asset, uint256 gasLimit) external view returns (bytes memory) {
        return _priceData(asset, gasLimit);
    }

    function _priceData(address asset, uint256 gasLimit) internal view returns (bytes memory) {
        return abi.encode(nav.getPriceData{gas: gasLimit}(asset));
    }

    function _break(address feed, BrokenFeed.Mode mode) internal {
        if (mode == BrokenFeed.Mode.NoCode) {
            vm.etch(feed, "");
            return;
        }
        vm.etch(feed, address(new BrokenFeed()).code);
        vm.store(feed, keccak256("BrokenFeed.mode"), bytes32(uint256(mode)));
    }

    /// @dev Everything a consumer reads for `asset`.
    function _reads(address asset) internal view returns (bytes memory) {
        INAVCalculator.PriceFeedData memory data = nav.getPriceData{gas: READ_GAS}(asset);
        (int256 price, uint8 decimals, bool stale, bool irregular) = nav.latestPrice{gas: READ_GAS}(asset);
        INAVCalculator.NAV memory n = nav.getAccountNav{gas: READ_GAS}(address(safe), USD);
        return abi.encode(data, price, decimals, stale, irregular, n);
    }

    function _readsWhenBroken(Placement memory p, BrokenFeed.Mode mode) internal returns (bytes memory result) {
        uint256 snapshot = vm.snapshotState();
        _break(p.feed, mode);
        result = _reads(p.asset);
        vm.revertToState(snapshot);
    }

    function _assertPrimaryReadsLikeARevert(BrokenFeed.Mode mode) internal {
        for (uint256 i; i < 2; ++i) {
            _assertReadsLikeARevert(placements[i], mode);
        }
    }

    function _assertMonitorReadsLikeARevert(BrokenFeed.Mode mode) internal {
        for (uint256 i = 2; i < 6; ++i) {
            _assertReadsLikeARevert(placements[i], mode);
        }
    }

    function _assertReadsLikeARevert(Placement memory p, BrokenFeed.Mode mode) internal {
        assertEq(_readsWhenBroken(p, mode), _readsWhenBroken(p, BrokenFeed.Mode.Revert), p.name);
    }
}
