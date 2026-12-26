// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {SuperTest} from "test/SuperTest.sol";
import {rsETH_CustomPriceFeed} from "src/prices/protocols/rsETH_CustomPriceFeed.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";

/// @notice Kelp rate-provider stand-in. `rsETHPriceOracle()` answers a raw word (so a test can return a dirty or zero
///         address), reverts, or returns nothing.
contract Mock_KelpRsETHRateProvider {
    uint256 public constant MODE_WORD = 0;
    uint256 public constant MODE_REVERT = 1;
    uint256 public constant MODE_EMPTY = 2;

    uint256 public rate;
    uint256 public oracleWord;
    uint256 public oracleMode;

    constructor(uint256 rate_, address oracle_) {
        rate = rate_;
        oracleWord = uint256(uint160(oracle_));
    }

    function setOracleWord(uint256 word) external {
        oracleWord = word;
    }

    function setOracleMode(uint256 mode) external {
        oracleMode = mode;
    }

    function getLatestRate() external view returns (uint256) {
        return rate;
    }

    function rsETHPriceOracle() external view returns (address) {
        uint256 mode = oracleMode;
        uint256 word = oracleWord;
        if (mode == MODE_REVERT) revert("oracle read reverted");
        assembly {
            if eq(mode, 2) { return(0x00, 0x00) }
            mstore(0x00, word)
            return(0x00, 0x20)
        }
    }
}

/// @notice Kelp LRTOracle stand-in. `paused()` answers a raw word (so a test can return a dirty bool), or reverts.
contract Mock_KelpLRTOracle {
    uint256 public pausedWord;
    bool public pausedReverts;

    function setPausedWord(uint256 word) external {
        pausedWord = word;
    }

    function setPausedReverts(bool reverts) external {
        pausedReverts = reverts;
    }

    function paused() external view returns (bool) {
        if (pausedReverts) revert("paused read reverted");
        uint256 word = pausedWord;
        assembly {
            mstore(0x00, word)
            return(0x00, 0x20)
        }
    }
}

/// @title rsETH_CustomPriceFeed unit tests (no fork)
/// @dev Base/USD (ETH/USD) comes from the NAV via a Mock_NAVCalculator; the constructor takes
///      `(rsEth, rateProvider, nav, baseAsset)`. The rate provider and Kelp's LRTOracle are mocked so the oracle-pause
///      staleness can be driven directly.
contract rsETH_CustomPriceFeedTest is Test {
    uint256 constant RATE = 1.0875e18;
    uint256 constant BASE8 = 3000e8;
    uint256 constant EXPECTED_PRICE = (RATE * BASE8) / 1e18;

    Mock_ERC20 rsEth;
    Mock_ERC20 weth;
    Mock_NAVCalculator nav;
    address rateProvider;
    Mock_KelpLRTOracle lrtOracle;
    Mock_KelpRsETHRateProvider provider;
    rsETH_CustomPriceFeed feed;

    function setUp() public {
        rsEth = new Mock_ERC20("rsETH", 18);
        weth = new Mock_ERC20("WETH", 18);
        nav = new Mock_NAVCalculator();
        nav.setAssetPrice(address(weth), int256(BASE8), 8); // ETH/USD = $3000
        rateProvider = address(nav); // only checked non-zero at construction

        lrtOracle = new Mock_KelpLRTOracle();
        provider = new Mock_KelpRsETHRateProvider(RATE, address(lrtOracle));
        feed = new rsETH_CustomPriceFeed(address(rsEth), address(provider), address(nav), address(weth));
    }

    function test_constructor_valid() public {
        rsETH_CustomPriceFeed oracle =
            new rsETH_CustomPriceFeed(address(rsEth), rateProvider, address(nav), address(weth));
        assertEq(oracle.decimals(), 8, "decimals == NAV_DECIMALS");
        assertEq(oracle.underlyingAssetSupported(), address(rsEth));
    }

    function test_invalidConstructorArgs() public {
        // zero rsETH
        vm.expectRevert();
        new rsETH_CustomPriceFeed(address(0), rateProvider, address(nav), address(weth));

        // zero rateProvider
        vm.expectRevert();
        new rsETH_CustomPriceFeed(address(rsEth), address(0), address(nav), address(weth));

        // zero nav (not a contract)
        vm.expectRevert();
        new rsETH_CustomPriceFeed(address(rsEth), rateProvider, address(0), address(weth));

        // zero base asset
        vm.expectRevert();
        new rsETH_CustomPriceFeed(address(rsEth), rateProvider, address(nav), address(0));

        // base asset not an ERC20 (nav has no totalSupply)
        vm.expectRevert();
        new rsETH_CustomPriceFeed(address(rsEth), rateProvider, address(nav), address(nav));
    }

    /// @dev Asserts the feed keeps EXPECTED_PRICE on getLatestPrice with the given flag, and that latestRoundData
    ///      agrees (answer 0 when stale, else the price) while keeping the base leg's non-zero updatedAt, so
    ///      PriceFeedLib classifies a stale read as usable-stale rather than rate-only.
    function _assertFeed(bool expectedStale) internal view {
        (uint256 price, bool stale) = feed.getLatestPrice();
        assertEq(price, EXPECTED_PRICE, "price unchanged");
        assertEq(stale, expectedStale, "getLatestPrice stale flag");

        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertEq(answer, expectedStale ? int256(0) : int256(EXPECTED_PRICE), "latestRoundData answer");
        assertEq(updatedAt, block.timestamp, "updatedAt is the base leg's (non-zero)");
        assertGt(updatedAt, 0, "non-zero updatedAt: not rate-only");
    }

    function test_unpaused_notStale() public view {
        _assertFeed(false);
    }

    function test_oraclePaused_staleWithPriceUnchanged() public {
        lrtOracle.setPausedWord(1);
        _assertFeed(true);
    }

    function test_oracleUnpausedAgain_freshAgain() public {
        lrtOracle.setPausedWord(1);
        _assertFeed(true);
        lrtOracle.setPausedWord(0);
        _assertFeed(false);
    }

    function test_oracleAddressReadReverts_stale() public {
        provider.setOracleMode(provider.MODE_REVERT());
        _assertFeed(true);
    }

    function test_oracleAddressReadEmpty_stale() public {
        provider.setOracleMode(provider.MODE_EMPTY());
        _assertFeed(true);
    }

    function test_oracleAddressZero_stale() public {
        provider.setOracleWord(0);
        _assertFeed(true);
    }

    function test_oracleAddressDirtyUpperBits_stale() public {
        provider.setOracleWord((uint256(1) << 160) | uint256(uint160(address(lrtOracle))));
        _assertFeed(true);
    }

    function test_oracleCodeless_stale() public {
        provider.setOracleWord(uint256(uint160(makeAddr("eoa"))));
        _assertFeed(true);
    }

    function test_pausedReadReverts_stale() public {
        lrtOracle.setPausedReverts(true);
        _assertFeed(true);
    }

    function test_pausedDirtyWord_stale() public {
        lrtOracle.setPausedWord(2);
        _assertFeed(true);
    }

    /// @dev A stale base keeps its pre-existing behaviour: stale with the computed price, whatever the oracle says.
    function test_baseStale_unpaused_stale() public {
        nav.setAssetStale(address(weth), true);
        _assertFeed(true);
    }
}

/// @title rsETH_CustomPriceFeed on a real NAVCalculator (no fork)
/// @dev While Kelp's oracle is paused, wallet rsETH keeps the same value and is listed in `stalePriceAssets`.
contract rsETH_CustomPriceFeedNavTest is SuperTest {
    uint256 constant RATE = 1.0875e18;

    Mock_ERC20 rsEth;
    Mock_KelpLRTOracle lrtOracle;
    rsETH_CustomPriceFeed feed;

    function setUp() public {
        setupAll();
        rsEth = new Mock_ERC20("rsETH", 18);
        lrtOracle = new Mock_KelpLRTOracle();
        Mock_KelpRsETHRateProvider provider = new Mock_KelpRsETHRateProvider(RATE, address(lrtOracle));
        feed = new rsETH_CustomPriceFeed(address(rsEth), address(provider), address(nav), address(weth));

        vm.prank(navCalculatorManager);
        nav.registerAsset(address(rsEth), address(feed), IPrices.PriceType.Custom, 86_400);

        rsEth.mint(safe, 2e18);
    }

    function test_nav_oraclePaused_rsEthSameValueListedStale() public {
        INAVCalculator.NAV memory fresh = nav.getAccountNav(safe, address(0));
        (uint256 price,) = feed.getLatestPrice();
        assertGt(price, 0, "rsETH priced");
        assertEq(uint256(fresh.value), 2 * price, "2 rsETH at the feed price");
        assertEq(fresh.stalePriceAssets.length, 0, "nothing stale while the oracle is live");

        lrtOracle.setPausedWord(1);

        INAVCalculator.NAV memory paused = nav.getAccountNav(safe, address(0));
        assertEq(paused.value, fresh.value, "same NAV value while paused");
        assertEq(paused.stalePriceAssets.length, 1, "one stale asset");
        assertEq(paused.stalePriceAssets[0].asset, address(rsEth), "rsETH flagged stale");

        INAVCalculator.PriceFeedData memory pd = nav.getPriceData(address(rsEth));
        assertEq(uint256(pd.price), price, "selected price unchanged");
        assertTrue(pd.stale, "selected price stale");
        assertEq(pd.healthyFeedCount, 0, "no fresh feed");
    }
}
