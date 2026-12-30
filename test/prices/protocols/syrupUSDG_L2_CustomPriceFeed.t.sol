// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {syrupUSDG_L2_CustomPriceFeed} from "src/prices/protocols/syrupUSDG_L2_CustomPriceFeed.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {Mock_PriceOracleChainlink} from "test/mocks/price_oracles.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";

/// @title syrupUSDG_L2_CustomPriceFeed unit tests (no fork)
/// @dev Base/USD (USDG/USD) now comes from the NAV via a Mock_NAVCalculator; the constructor takes
///      `(syrupUsdg, syrupUsdgToUsdcFeed, heartbeat, nav, baseAsset)`. Price math is exercised in the fork test.
contract syrupUSDG_L2_CustomPriceFeedTest is Test {
    Mock_ERC20 syrupUsdg;
    Mock_PriceOracleChainlink syrupToUsdg;
    Mock_ERC20 usdg;
    Mock_NAVCalculator nav;
    uint256 constant HEARTBEAT = 86_400;

    function setUp() public {
        syrupUsdg = new Mock_ERC20("syrupUSDG", 6);
        syrupToUsdg = new Mock_PriceOracleChainlink("syrupUSDG/USDG", 1.025e18, 18);
        usdg = new Mock_ERC20("USDG", 6);
        nav = new Mock_NAVCalculator();
        nav.setAssetPrice(address(usdg), 1e8, 8); // USDG/USD = $1
    }

    function test_constructor_valid() public {
        syrupUSDG_L2_CustomPriceFeed oracle = new syrupUSDG_L2_CustomPriceFeed(
            address(syrupUsdg), address(syrupToUsdg), HEARTBEAT, address(nav), address(usdg)
        );
        assertEq(oracle.decimals(), 8, "decimals == NAV_DECIMALS");
        assertEq(oracle.underlyingAssetSupported(), address(syrupUsdg));
    }

    function test_invalidConstructorArgs() public {
        // zero underlying
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(address(0), address(syrupToUsdg), HEARTBEAT, address(nav), address(usdg));

        // zero rate feed
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(address(syrupUsdg), address(0), HEARTBEAT, address(nav), address(usdg));

        // rate feed not a Chainlink aggregator
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(address(syrupUsdg), address(syrupUsdg), HEARTBEAT, address(nav), address(usdg));

        // zero rate heartbeat
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(address(syrupUsdg), address(syrupToUsdg), 0, address(nav), address(usdg));

        // zero nav (not a contract)
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(address(syrupUsdg), address(syrupToUsdg), HEARTBEAT, address(0), address(usdg));

        // zero base asset
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(address(syrupUsdg), address(syrupToUsdg), HEARTBEAT, address(nav), address(0));

        // base asset not an ERC20 (nav has no totalSupply)
        vm.expectRevert();
        new syrupUSDG_L2_CustomPriceFeed(
            address(syrupUsdg), address(syrupToUsdg), HEARTBEAT, address(nav), address(nav)
        );
    }
}
