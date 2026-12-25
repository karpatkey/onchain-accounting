// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {ConfigReader} from "script/utils/ConfigReader.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/// @notice Runs the backup-monitor batches of 2026-12-25 on the LIVE NAVCalculator, from the exact files the Safes are
///         asked to sign (copies in `test/integration/backup-monitor-feeds/`; see
///         `docs/operations/backup-monitor-feeds.md`). A monitor must never move a price or a fund's NAV, and each one
///         must be healthy and within its tolerance from the first block, because a false `irregular` pauses funds.
/// @dev Before and after are read in the same block, so every comparison is exact. The 3-day delay is skipped by
///      marking the scheduled operation ready in storage: warping would leave every oracle stale.
contract BackupMonitorFeedsForkTest is TestEnvConfigurator {
    INAVCalculator constant NAV = INAVCalculator(0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214);
    TimelockController constant TIMELOCK = TimelockController(payable(0xAB92EA75D07792915eB1f29259354866B880dFC2));
    address constant COUNCIL = 0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537;
    address constant ROBINHOOD_SAFE = 0x2F0d561B9a8CD981e6E73069592BDeA4e48A8bec;
    address constant USD = address(0);
    string constant DIR = "test/integration/backup-monitor-feeds/";

    struct Read {
        int256 price;
        bool stale;
        bool irregular;
        uint256 monitors;
    }

    function test_mainnet_batchChangesNoPriceAndNoNav() public {
        address[] memory accounts = new address[](4);
        accounts[0] = 0x4F2083f5fBede34C2714aFfb3105539775f7FE64; // ENS endowment: syrupUSDC, COMP, USDS
        accounts[1] = 0x58e6c7ab55Aa9012eAccA16d1ED4c15795669E1C; // kpk DAO: UNI, COMP
        accounts[2] = 0x38F6a1B46144fAEe6a6D9F79D8dE264C18e23848; // USD Alpha Fund: USDS
        accounts[3] = 0x34C0bD5877A5Ee7099D0f5688D65F4bB9158BDE2; // not a kpk account: holds 10.9M frxUSD
        _check("eth-mainnet", 1, 26_704_416, 5, accounts);
    }

    function test_gnosis_batchChangesNoPriceAndNoNav() public {
        address[] memory accounts = new address[](2);
        accounts[0] = 0x10E4597fF93cbee194F4879f8f1d54a370DB6969; // Gnosis Ltd: GNO, wstETH, xDAI, WXDAI, WETH
        accounts[1] = 0x54e191B01aA9C1F61AA5C3BCe8d00956F32D3E71; // kpk DAO: GNO
        _check("gnosis-mainnet", 100, 49_963_321, 4, accounts);
    }

    function test_base_batchChangesNoPriceAndNoNav() public {
        address[] memory accounts = new address[](1);
        accounts[0] = 0xc67489DBd11f4D980db4313890dCFE4cA3f3Ea27; // not a kpk account: holds MORPHO
        _check("base-mainnet", 8453, 74_877_506, 1, accounts);
    }

    function test_arbitrum_batchChangesNoPriceAndNoNav() public {
        address[] memory accounts = new address[](1);
        accounts[0] = 0x4D1D9D7741740A3E2ffC5507aC643DbA5e81cAe5; // Arbitrum DAO client: COMP
        _check("arb-mainnet", 42161, 536_461_644, 1, accounts);
    }

    function test_arc_batchChangesNoPriceAndNoNav() public {
        address[] memory accounts = new address[](1);
        accounts[0] = 0x9A007C9E89415900992cd69bB65A308976f0C9f7; // not a kpk account: holds native USDC
        _check("arc-mainnet", 5042, 38_145_402, 1, accounts);
    }

    function test_robinhood_batchChangesNoPriceAndNoNav() public {
        address[] memory accounts = new address[](1);
        accounts[0] = 0x01F18eadd996e41235A9155Ec9aF5878c6ED6294; // kRHUSD fund: USDG
        _check("robinhood-mainnet", 4663, 146_087_480, 1, accounts);
    }

    function _check(
        string memory network,
        uint256 chainId,
        uint256 blockNumber,
        uint256 expectedNew,
        address[] memory accounts
    ) internal {
        vm.selectFork(createForkWithCadence(getAlchemyUrl(network), blockNumber));

        INAVCalculator.Asset[] memory assets = NAV.getRegisteredAssets();
        Read[] memory before = _readAll(assets);
        bytes[] memory navs = new bytes[](accounts.length);
        for (uint256 i; i < accounts.length; ++i) {
            INAVCalculator.NAV memory n = NAV.getAccountNav(accounts[i], USD);
            assertGt(n.value, 0, "the account must hold something for the comparison to mean anything");
            navs[i] = abi.encode(n);
        }

        if (chainId == 4663) _runDirect();
        else _runThroughTimelock(chainId);

        Read[] memory afterwards = _readAll(assets);
        uint256 added;
        for (uint256 i; i < assets.length; ++i) {
            string memory symbol = assets[i].symbol;
            assertEq(afterwards[i].price, before[i].price, string.concat(symbol, ": price moved"));
            assertEq(afterwards[i].stale, before[i].stale, string.concat(symbol, ": staleness changed"));
            assertEq(afterwards[i].irregular, before[i].irregular, string.concat(symbol, ": irregular changed"));
            if (afterwards[i].monitors == before[i].monitors) continue;
            ++added;
            _checkNewMonitor(assets[i].asset, symbol, accounts);
        }
        assertEq(added, expectedNew, "assets with a new monitor");
        if (chainId != 4663) _assertMatchesConfig(chainId); // Robinhood has no config in this repo (issue #352)

        for (uint256 i; i < accounts.length; ++i) {
            // The whole struct: value, stale, irregular and monitors-unhealthy lists.
            assertEq(abi.encode(NAV.getAccountNav(accounts[i], USD)), navs[i], "account NAV changed");
        }
    }

    function _checkNewMonitor(address asset, string memory symbol, address[] memory accounts) internal view {
        INAVCalculator.PriceFeedData memory data = NAV.getPriceData(asset);
        assertEq(data.monitorFeedCount, 1, string.concat(symbol, ": the new monitor is not healthy"));
        assertLe(
            data.divergenceBps,
            IPrices(address(NAV)).getAssetPricing(asset).divergenceToleranceBps,
            string.concat(symbol, ": the new monitor disagrees")
        );
        // At least one compared account must hold the asset, or its monitor is never read by a NAV.
        bool held;
        for (uint256 i; i < accounts.length && !held; ++i) {
            address[] memory positions = NAV.getAssetsWithPositions(accounts[i]);
            for (uint256 j; j < positions.length; ++j) {
                if (positions[j] == asset) held = true;
            }
        }
        assertTrue(held, string.concat(symbol, ": no compared account holds it"));
    }

    function _runThroughTimelock(uint256 chainId) internal {
        string memory prefix = string.concat(DIR, vm.toString(chainId), "-backup-monitor-feeds-");
        (address to, bytes memory schedule) = _onlyCall(string.concat(prefix, "schedule.json"));
        assertEq(to, address(TIMELOCK), "schedule target");
        vm.prank(COUNCIL);
        (bool ok,) = to.call(schedule);
        assertTrue(ok, "the Council could not schedule");

        bytes memory execute;
        (to, execute) = _onlyCall(string.concat(prefix, "execute.json"));
        assertEq(to, address(TIMELOCK), "execute target");
        (ok,) = to.call(execute);
        assertFalse(ok, "executed before the delay");

        // hashOperationBatch hashes exactly the arguments of executeBatch.
        bytes memory args = new bytes(execute.length - 4);
        for (uint256 i; i < args.length; ++i) {
            args[i] = execute[i + 4];
        }
        bytes32 id = keccak256(args);
        assertTrue(TIMELOCK.isOperationPending(id), "the two files name different operations");
        vm.store(address(TIMELOCK), keccak256(abi.encode(id, uint256(1))), bytes32(block.timestamp)); // _timestamps[id]
        (ok,) = to.call(execute);
        assertTrue(ok && TIMELOCK.isOperationDone(id), "execution failed");
    }

    function _runDirect() internal {
        string memory json = vm.readFile(string.concat(DIR, "4663-backup-monitor-feeds.json"));
        for (uint256 i; i < 2; ++i) {
            string memory key = string.concat(".transactions[", vm.toString(i), "]");
            vm.prank(ROBINHOOD_SAFE);
            (bool ok,) = vm.parseJsonAddress(json, string.concat(key, ".to"))
                .call(vm.parseJsonBytes(json, string.concat(key, ".data")));
            assertTrue(ok, "the Robinhood Safe's call failed");
        }
    }

    function _onlyCall(string memory path) internal view returns (address to, bytes memory data) {
        string memory json = vm.readFile(path);
        assertFalse(vm.keyExistsJson(json, ".transactions[1]"), "expected one call");
        to = vm.parseJsonAddress(json, ".transactions[0].to");
        data = vm.parseJsonBytes(json, ".transactions[0].data");
    }

    /// @dev The signed bytes and the reviewed config must say the same.
    function _assertMatchesConfig(uint256 chainId) internal view {
        string[] memory symbols = ConfigReader.getAssetSymbols(vm, chainId);
        for (uint256 i; i < symbols.length; ++i) {
            string memory s = symbols[i];
            uint256 count = ConfigReader.assetMonitorFeedCount(vm, chainId, s);
            address asset = vm.parseAddress(ConfigReader.readAssetAddress(vm, chainId, s));
            IPrices.PriceFeedConfig[] memory live = IPrices(address(NAV)).getMonitorFeeds(asset);
            assertEq(live.length, count, string.concat(s, ": monitor count differs from the config"));
            if (count == 0) continue;
            assertEq(
                IPrices(address(NAV)).getAssetPricing(asset).divergenceToleranceBps,
                ConfigReader.readAssetDivergenceToleranceBps(vm, chainId, s),
                string.concat(s, ": tolerance differs from the config")
            );
            if (count != 1) continue;
            (IPrices.PriceType priceType,) = ConfigReader.readAssetMonitorFeedPriceType(vm, chainId, s, 0);
            assertEq(live[0].priceFeed, vm.parseAddress(ConfigReader.readAssetMonitorFeedAddress(vm, chainId, s, 0)), s);
            assertEq(uint8(live[0].priceType), uint8(priceType), s);
            assertEq(
                live[0].chainlinkHeartbeat,
                vm.parseUint(ConfigReader.readAssetMonitorFeedHeartbeat(vm, chainId, s, 0)),
                s
            );
        }
    }

    function _readAll(INAVCalculator.Asset[] memory assets) internal view returns (Read[] memory r) {
        r = new Read[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            (r[i].price,, r[i].stale, r[i].irregular) = IPrices(address(NAV)).latestPrice(assets[i].asset);
            r[i].monitors = IPrices(address(NAV)).getMonitorFeedCount(assets[i].asset);
        }
    }
}
