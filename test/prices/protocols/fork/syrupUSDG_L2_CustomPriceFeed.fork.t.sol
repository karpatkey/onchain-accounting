// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {syrupUSDG_L2_CustomPriceFeed} from "src/prices/protocols/syrupUSDG_L2_CustomPriceFeed.sol";
import {NAVCalculator} from "src/nav/NAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {AggregatorV3Interface} from "@chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

contract syrupUSDG_L2_CustomPriceFeedForkTest_Arbitrum is TestEnvConfigurator {
    syrupUSDG_L2_CustomPriceFeed oracle;

    address constant ASSET = 0xE1B0dC5A21b10f1634fBfbE9976fBA2Ee2e1c762;
    address constant RATE_FEED = 0x6b1aBf37cFB16deedD27D7C23168e7dF4feD8AFF;
    NAVCalculator constant NAV = NAVCalculator(0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214);
    address constant USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2;
    address constant USDG_USD = 0xE9Bd4Ca2CDacb56cd06c9C4C5231e69c33340B3c;
    uint256 constant FORK_BLOCK = 538_077_920;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("arb-mainnet"), FORK_BLOCK);
        oracle = new syrupUSDG_L2_CustomPriceFeed(ASSET, RATE_FEED, 86_400, address(NAV), USDG);
    }

    function _registerBase() internal {
        vm.prank(TIMELOCK);
        NAV.registerAsset(USDG, USDG_USD, IPrices.PriceType.Chainlink, 86_400);
    }

    function test_unregisteredBaseIsStale() public view {
        (uint256 price, bool stale) = oracle.getLatestPrice();
        assertEq(price, 0);
        assertTrue(stale);
    }

    function test_priceIsRateTimesBase() public {
        _registerBase();
        (int256 base8,,,) = NAV.latestPrice(USDG);
        (, int256 rate,,,) = AggregatorV3Interface(RATE_FEED).latestRoundData();
        assertEq(AggregatorV3Interface(RATE_FEED).description(), "SYRUPUSDG / USDG Exchange Rate");

        (uint256 price, bool stale) = oracle.getLatestPrice();
        assertEq(price, uint256(rate) * uint256(base8) / 1e18);
        assertFalse(stale);
    }
}
