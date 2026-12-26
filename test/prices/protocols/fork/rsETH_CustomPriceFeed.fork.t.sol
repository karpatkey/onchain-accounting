// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {rsETH_CustomPriceFeed, IKelpLRTOracle} from "src/prices/protocols/rsETH_CustomPriceFeed.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";

interface IRsethRateProvider {
    function getLatestRate() external view returns (uint256);
    function rsETHPriceOracle() external view returns (address);
}

contract rsETH_CustomPriceFeedForkTest is TestEnvConfigurator {
    rsETH_CustomPriceFeed rsEthPriceOracle;

    address constant RSETH = 0xA1290d69c65A6Fe4DF752f95823fae25cB99e5A7;
    address constant RATE_PROVIDER = 0x0788906B19bA8f8d0e8a7015f0714DF3179D9aB6;
    /// @dev Kelp's LRTOracle, as `RATE_PROVIDER.rsETHPriceOracle()` resolves it.
    address constant LRT_ORACLE = 0x349A73444b1a310BAe67ef67973022020d70020d;
    address constant NAV = 0x42aC265991163Af2b0B9E59a222d31d201E39f91;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    /// @dev The feed registered for rsETH on `NAV` at FORK_BLOCK (its only primary feed).
    address constant REGISTERED_RSETH_FEED = 0xcf359A24511f6CEBE19125FE733338FCAe28Fc2E;
    uint256 constant FORK_BLOCK = 25_491_000;
    /// @dev Inside the real LRTOracle pause window (paused from <= 25_000_000 to 25_101_232; rsETHPrice frozen).
    uint256 constant PAUSED_BLOCK = 25_094_940;

    function setUp() public {
        uint256 fork = createForkWithCadence(getAlchemyUrl("eth-mainnet"));
        vm.selectFork(fork);
        vm.rollFork(FORK_BLOCK);
        _useNewNavImpl(NAV);

        rsEthPriceOracle = new rsETH_CustomPriceFeed(RSETH, RATE_PROVIDER, NAV, WETH);
    }

    function _expectedPrice() internal view returns (uint256) {
        INAVCalculator.PriceFeedData memory pd = INAVCalculator(NAV).getPriceData(WETH);
        return (IRsethRateProvider(RATE_PROVIDER).getLatestRate() * uint256(pd.price)) / 1e18;
    }

    /// @dev In-EVM ground truth: rateProvider.getLatestRate() (18 dec) * NAV base/USD (8 dec) / 1e18.
    function test_getLatestPrice() public view {
        (uint256 price, bool stale) = rsEthPriceOracle.getLatestPrice();
        assertEq(price, _expectedPrice(), "price == getLatestRate() * NAV(ETH/USD) / 1e18");
        assertEq(stale, false);
    }

    function test_liveOracleResolvesViaProviderAndIsUnpaused() public view {
        assertEq(IRsethRateProvider(RATE_PROVIDER).rsETHPriceOracle(), LRT_ORACLE, "provider -> LRTOracle");
        assertFalse(IKelpLRTOracle(LRT_ORACLE).paused(), "LRTOracle unpaused at FORK_BLOCK");
        (, int256 answer,, uint256 updatedAt,) = rsEthPriceOracle.latestRoundData();
        assertEq(uint256(answer), _expectedPrice(), "fresh answer");
        assertGt(updatedAt, 0, "base leg timestamp");
    }

    function test_mockedOraclePause_staleWithPriceUnchanged() public {
        uint256 expected = _expectedPrice();
        vm.mockCall(LRT_ORACLE, abi.encodeCall(IKelpLRTOracle.paused, ()), abi.encode(true));

        (uint256 price, bool stale) = rsEthPriceOracle.getLatestPrice();
        assertEq(price, expected, "price unchanged while paused");
        assertTrue(stale, "stale while paused");

        (, int256 answer,, uint256 updatedAt,) = rsEthPriceOracle.latestRoundData();
        assertEq(answer, 0, "latestRoundData answers 0 when stale");
        assertGt(updatedAt, 0, "base leg timestamp kept: usable-stale, not rate-only");
    }

    /// @dev The live NAV with this feed's code at its registered rsETH feed: while the oracle is paused the NAV keeps
    ///      rsETH's price and flags it stale (no fresh feed).
    function test_nav_mockedOraclePause_rsEthPriceKeptAndStale() public {
        vm.etch(REGISTERED_RSETH_FEED, address(rsEthPriceOracle).code);

        INAVCalculator.PriceFeedData memory live = INAVCalculator(NAV).getPriceData(RSETH);
        assertEq(live.priceFeed, REGISTERED_RSETH_FEED, "selected feed");
        assertEq(uint256(live.price), _expectedPrice(), "NAV price == feed price");
        assertFalse(live.stale, "fresh while unpaused");

        vm.mockCall(LRT_ORACLE, abi.encodeCall(IKelpLRTOracle.paused, ()), abi.encode(true));

        INAVCalculator.PriceFeedData memory paused = INAVCalculator(NAV).getPriceData(RSETH);
        assertEq(paused.price, live.price, "same price while paused");
        assertTrue(paused.stale, "stale while paused");
        assertEq(paused.healthyFeedCount, 0, "no fresh feed");
    }

    /// @dev Real state, no Kelp mocks: at PAUSED_BLOCK the LRTOracle was genuinely paused. The NAV under test did not
    ///      exist yet, so base/USD comes from a Mock_NAVCalculator; the pause flag is read from the live contracts.
    function test_realPauseWindow_stale() public {
        vm.rollFork(PAUSED_BLOCK);
        assertTrue(IKelpLRTOracle(LRT_ORACLE).paused(), "LRTOracle paused at PAUSED_BLOCK");

        Mock_NAVCalculator mockNav = new Mock_NAVCalculator();
        mockNav.setAssetPrice(WETH, 3000e8, 8);
        rsETH_CustomPriceFeed feed = new rsETH_CustomPriceFeed(RSETH, RATE_PROVIDER, address(mockNav), WETH);

        (uint256 price, bool stale) = feed.getLatestPrice();
        assertEq(price, (IRsethRateProvider(RATE_PROVIDER).getLatestRate() * 3000e8) / 1e18, "price kept");
        assertTrue(stale, "stale during the real pause");

        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertEq(answer, 0, "latestRoundData answers 0 when stale");
        assertGt(updatedAt, 0, "base leg timestamp");
    }

    function test_decimals() public view {
        assertEq(rsEthPriceOracle.decimals(), 8, "Decimals should match NAV base/USD (8)");
    }

    function test_underlyingAssetSupported() public view {
        assertEq(rsEthPriceOracle.underlyingAssetSupported(), RSETH, "Underlying asset should match rsETH token");
    }
}
