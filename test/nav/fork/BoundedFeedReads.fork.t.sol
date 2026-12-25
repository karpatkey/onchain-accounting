// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {console2} from "forge-std/console2.sol";

/// @notice The bounded feed reads, on the LIVE NAVCalculator state: with every feed working, prices and account NAVs
///         are the same bytes as before the upgrade; with a monitor broken, the read that used to revert answers.
/// @dev Before and after are read in the same block, so every comparison is exact.
contract BoundedFeedReadsForkTest is TestEnvConfigurator {
    address constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address constant USD = address(0);

    function test_mainnet_sameReadsForWorkingFeeds() public {
        address[] memory accounts = new address[](3);
        accounts[0] = 0x4F2083f5fBede34C2714aFfb3105539775f7FE64; // ENS endowment
        accounts[1] = 0x58e6c7ab55Aa9012eAccA16d1ED4c15795669E1C; // kpk DAO
        accounts[2] = 0x8e53D04644E9ab0412a8c6bd228C84da7664cFE3; // Nexus Mutual: NXM, the most expensive feed
        _check("eth-mainnet", 26_704_416, accounts);
    }

    function test_gnosis_sameReadsForWorkingFeeds() public {
        address[] memory accounts = new address[](2);
        accounts[0] = 0x10E4597fF93cbee194F4879f8f1d54a370DB6969; // Gnosis Ltd
        accounts[1] = 0x616dE58c011F8736fa20c7Ae5352F7f6FB9F0669; // CoW DAO: sDAI
        _check("gnosis-mainnet", 49_963_321, accounts);
    }

    /// @dev Arbitrum also covers the sequencer feed.
    function test_arbitrum_sameReadsForWorkingFeeds() public {
        address[] memory accounts = new address[](1);
        accounts[0] = 0x4D1D9D7741740A3E2ffC5507aC643DbA5e81cAe5;
        _check("arb-mainnet", 536_461_644, accounts);
    }

    function test_base_sameReadsForWorkingFeeds() public {
        address[] memory accounts = new address[](1);
        accounts[0] = 0x5298ac59f2746fAce715AAc2e8aD489cA434b698;
        _check("base-mainnet", 74_877_506, accounts);
    }

    /// @dev RedStone's ETH monitor losing its code: the case reproduced against the live NAV on 2026-12-25.
    function test_mainnet_monitorWithoutCode_noLongerStopsTheNav() public {
        address redstoneEth = 0x67F6838e58859d612E4ddF04dA396d6DABB66Dc4;
        address weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
        address ens = 0x4F2083f5fBede34C2714aFfb3105539775f7FE64;
        vm.selectFork(createForkWithCadence(getAlchemyUrl("eth-mainnet"), 26_704_416));
        int256 value = INAVCalculator(NAV).getAccountNav(ens, USD).value;

        vm.etch(redstoneEth, "");
        vm.expectRevert();
        INAVCalculator(NAV).getAccountNav(ens, USD);

        _useNewNavImpl(NAV);
        INAVCalculator.NAV memory n = INAVCalculator(NAV).getAccountNav(ens, USD);
        assertEq(n.value, value, "a broken monitor must not change the NAV");
        assertEq(n.monitorsUnhealthyPriceAssets.length, 2, "ETH and WETH share that monitor");
        assertEq(INAVCalculator(NAV).getPriceData(weth).monitorFeedCount, 0);
    }

    function _check(string memory network, uint256 blockNumber, address[] memory accounts) internal {
        vm.selectFork(createForkWithCadence(getAlchemyUrl(network), blockNumber));
        INAVCalculator.Asset[] memory assets = INAVCalculator(NAV).getRegisteredAssets();
        bytes memory prices = _prices(assets);
        bytes[] memory navs = new bytes[](accounts.length);
        uint256[] memory gasBefore = new uint256[](accounts.length);
        for (uint256 i; i < accounts.length; ++i) {
            (navs[i], gasBefore[i]) = _nav(accounts[i]);
        }

        _useNewNavImpl(NAV);

        assertEq(_prices(assets), prices, "prices changed");
        for (uint256 i; i < accounts.length; ++i) {
            (bytes memory nav, uint256 gasAfter) = _nav(accounts[i]);
            assertEq(nav, navs[i], "account NAV changed");
            console2.log("getAccountNav gas before / after:", gasBefore[i], gasAfter);
        }
    }

    function _prices(INAVCalculator.Asset[] memory assets) internal view returns (bytes memory all) {
        for (uint256 i; i < assets.length; ++i) {
            (int256 price, uint8 decimals, bool stale, bool irregular) = IPrices(NAV).latestPrice(assets[i].asset);
            INAVCalculator.PriceFeedData memory data = INAVCalculator(NAV).getPriceData(assets[i].asset);
            all = abi.encode(all, price, decimals, stale, irregular, data);
        }
    }

    /// @dev Read twice and measure the second, so both sides are measured with the same warm storage.
    function _nav(address account) internal view returns (bytes memory nav, uint256 gasUsed) {
        INAVCalculator(NAV).getAccountNav(account, USD);
        gasUsed = gasleft();
        INAVCalculator.NAV memory n = INAVCalculator(NAV).getAccountNav(account, USD);
        gasUsed -= gasleft();
        nav = abi.encode(n);
    }
}
