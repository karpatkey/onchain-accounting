// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {NAVCalculator} from "src/nav/NAVCalculator.sol";
import {
    MerklRewardsAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/MerklRewardsAttestedBalanceAdapter.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";

/// @notice kpk USDG Alpha on Arbitrum: runs the two committed Safe files (timelock schedule + execute) against the live
///         NAVCalculator and checks the fund's positions are priced and that no other account's NAV moves except by the
///         value of an asset it already held and the NAV did not count before.
contract UsdgAlphaArbitrumNavForkTest is Test, TestEnvConfigurator {
    uint256 internal constant FORK_BLOCK = 538_077_920;

    NAVCalculator internal constant NAV = NAVCalculator(0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214);
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2;
    address internal constant COUNCIL = 0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537;
    address internal constant AVATAR = 0xe86b850aE68d7b41241fb0DBa74cDBB2e63CFb40;

    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant ARB = 0x912CE59144191C1204E64559FE8253a0e49E6548;
    address internal constant WARB = 0x418716F477ac68e23A8AD74CA8e318a6D0DD7D25;
    address internal constant GAUNTLET = 0x390c1bb01F3F627144a40617e287d4cE3D5aBCfa;
    address internal constant STEAKHOUSE = 0xbeeFf72B77e7584a450E887125F25E8D8819016a;
    address internal constant MORPHO_META = 0x72a012B30b240458C3f79fd20E5c2A907d77e54f;
    address internal constant MERKL = 0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF;

    address internal constant USDG_SOURCE = 0x6c247b1F6182318877311737BaC0844bAa518F5e;
    address internal constant ARB_SOURCE = 0x54c51E3fF019C8442C35F769154B28Ec544aA08a;

    string internal constant DIR = "test/integration/usdg-arbitrum-registration/";

    struct Snapshot {
        bool ok;
        int256 value;
        uint256 stale;
        uint256 irregular;
        uint256 positions;
    }

    function setUp() public {
        vm.createSelectFork(getAlchemyUrl("arb-mainnet"), FORK_BLOCK);
    }

    function test_beforeExecution_fundCannotBeValued() public {
        vm.expectRevert();
        NAV.latestPrice(USDG);
        vm.expectRevert();
        NAV.getAccountNav(AVATAR, USDG);
    }

    function test_payload_leavesOtherAccountsAndPricesUnchanged() public {
        address[] memory accounts = _otherAccounts();
        Snapshot[] memory before_ = new Snapshot[](accounts.length);
        for (uint256 i; i < accounts.length; ++i) {
            before_[i] = _snapshot(accounts[i]);
            assertTrue(before_[i].ok, "account not readable before");
        }
        INAVCalculator.Asset[] memory assets = NAV.getRegisteredAssets();
        bytes32[] memory prices = new bytes32[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            prices[i] = _priceHash(assets[i].asset);
        }

        _runPayload();

        assertEq(NAV.getRegisteredAssets().length, assets.length + 3, "exactly three assets added");
        for (uint256 i; i < assets.length; ++i) {
            assertEq(_priceHash(assets[i].asset), prices[i], assets[i].symbol);
        }

        uint256 moved;
        for (uint256 i; i < accounts.length; ++i) {
            address a = accounts[i];
            Snapshot memory s = _snapshot(a);
            assertTrue(s.ok, "account not readable after");
            assertEq(s.stale, before_[i].stale, "stale set changed");
            assertEq(s.irregular, before_[i].irregular, "irregular set changed");

            (int256 added, uint256 legs) = _newArbLegs(a);
            assertEq(s.value - before_[i].value, added, "NAV moved by something other than new ARB legs");
            assertEq(NAV.getAccountPositions(a, USDC).length, before_[i].positions + legs, "positions");
            if (legs != 0) ++moved;
        }
        console2.log("accounts checked", accounts.length, "moved", moved);
    }

    function test_payload_valuesTheFundPositions() public {
        _runPayload();

        address[2] memory vaults = [GAUNTLET, STEAKHOUSE];
        (int256 price, uint8 dec, bool stale, bool irregular) = NAV.latestPrice(USDG);
        assertTrue(price > 0 && dec == 8 && !stale && !irregular, "USDG price");
        (price, dec, stale, irregular) = NAV.latestPrice(ARB);
        assertTrue(price > 0 && dec == 8 && !stale && !irregular, "ARB price");
        (int256 wPrice,,,) = NAV.latestPrice(WARB);
        assertEq(wPrice, price, "wrapper priced as ARB");
        assertEq(NAV.getMetaInstances(MORPHO_META).length, 4, "instances");
        assertEq(NAV.getAccountNav(AVATAR, USDG).value, 0, "empty fund");

        vm.prank(USDG_SOURCE);
        IERC20(USDG).transfer(AVATAR, 1_000e6);
        vm.prank(ARB_SOURCE);
        IERC20(ARB).transfer(AVATAR, 100e18);
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(AVATAR);
            IERC20(USDG).approve(vaults[i], 300e6);
            IERC4626(vaults[i]).deposit(300e6, AVATAR);
            vm.stopPrank();
        }

        uint256 expected = IERC20(USDG).balanceOf(AVATAR) + uint256(_arbValue(100e18, USDG));
        for (uint256 i; i < 2; ++i) {
            expected += IERC4626(vaults[i]).previewRedeem(IERC20(vaults[i]).balanceOf(AVATAR));
        }
        INAVCalculator.NAV memory n = NAV.getAccountNav(AVATAR, USDG);
        assertApproxEqAbs(uint256(n.value), expected, 2, "fund NAV");
        assertEq(n.stalePriceAssets.length, 0, "stale");
        assertEq(n.irregularPriceAssets.length, 0, "irregular");
        assertFalse(n.quoteAssetStale || n.sequencerDown, "quote/sequencer");
        console2.log("fund NAV (USDG 6 dec)", uint256(n.value), "expected", expected);

        INAVCalculator.Position[] memory p = NAV.getAccountPositions(AVATAR, USDG);
        uint256 vaultLegs;
        for (uint256 i; i < p.length; ++i) {
            if (p[i].balanceAdapter == MORPHO_META) ++vaultLegs;
        }
        assertEq(vaultLegs, 2, "one leg per USDG vault");
        assertEq(p.length, 4, "idle USDG, idle ARB, two vaults");
    }

    /// @notice The keeper grant is NOT part of the timelock payload (the keeper EOA is undecided). A throwaway address
    ///         stands in for it here, to check that the registered wrapper is what makes a proven claim count.
    function test_payload_plusKeeperGrant_countsUnclaimedWrappedArb() public {
        _runPayload();

        address holder = 0x430998C2a68BD316b24Ff783A5eEe5A04edE8F6b;
        uint256 cumulative = 5_599_791_651_593_094_908_811;
        uint256 unclaimed = 236_228_511_767_430_007_235;

        MerklRewardsAttestedBalanceAdapter merkl = MerklRewardsAttestedBalanceAdapter(MERKL);
        bytes32 role = merkl.SUBMITTER_ROLE();
        address keeper = makeAddr("keeper");
        vm.prank(COUNCIL);
        IAccessControl(MERKL).grantRole(role, keeper);

        MerklRewardsAttestedBalanceAdapter.Allocation[] memory a =
            new MerklRewardsAttestedBalanceAdapter.Allocation[](1);
        a[0].token = WARB;
        a[0].cumulativeAmount = cumulative;
        a[0].proof = vm.parseJsonBytes32Array(vm.readFile(string.concat(DIR, "merkl-proof-fixture.json")), ".proof");

        int256 before_ = NAV.getAccountNav(holder, USDG).value;
        vm.prank(keeper);
        merkl.submitProofs(holder, a);
        int256 added = NAV.getAccountNav(holder, USDG).value - before_;
        assertApproxEqAbs(added, _arbValue(unclaimed, USDG), 2, "unclaimed wARB");
        console2.log("unclaimed wARB adds USDG (6 dec)", uint256(added));
    }

    /// @dev Council schedules with the committed calldata; executeBatch is refused early and then sent by a stranger.
    ///      The clock is put back afterwards so the pinned block's feed timestamps stay fresh.
    function _runPayload() internal {
        bytes memory schedule = _payload("42161-usdg-nav-schedule.json");
        bytes memory execute = _payload("42161-usdg-nav-execute.json");
        uint256 t0 = vm.getBlockTimestamp(); // not block.timestamp: via_ir re-reads it after the warp

        vm.prank(COUNCIL);
        (bool ok,) = TIMELOCK.call(schedule);
        assertTrue(ok, "schedule");

        address anyone = makeAddr("anyone");
        vm.prank(anyone);
        (ok,) = TIMELOCK.call(execute);
        assertFalse(ok, "executed before the delay");

        vm.warp(t0 + 259_200 + 1);
        vm.prank(anyone);
        (ok,) = TIMELOCK.call(execute);
        assertTrue(ok, "execute");
        vm.warp(t0);
    }

    function _payload(string memory file) internal view returns (bytes memory) {
        string memory json = vm.readFile(string.concat(DIR, file));
        assertEq(vm.parseJsonString(json, ".chainId"), "42161", "chain");
        assertEq(vm.parseJsonAddress(json, ".transactions[0].to"), TIMELOCK, "target");
        return vm.parseJsonBytes(json, ".transactions[0].data");
    }

    function _snapshot(address account) internal view returns (Snapshot memory s) {
        try NAV.getAccountNav(account, USDC) returns (INAVCalculator.NAV memory n) {
            s = Snapshot(true, n.value, n.stalePriceAssets.length, n.irregularPriceAssets.length, 0);
            s.positions = NAV.getAccountPositions(account, USDC).length;
        } catch {}
    }

    /// @dev Positions in ARB exist only once ARB is registered, so each is new: in the wallet or inside a protocol an
    ///      adapter already reads. No account may gain a USDG or wrapper position.
    function _newArbLegs(address account) internal view returns (int256 added, uint256 legs) {
        INAVCalculator.Position[] memory p = NAV.getAccountPositions(account, USDC);
        for (uint256 i; i < p.length; ++i) {
            address asset = p[i].balanceAsset.asset;
            assertTrue(asset != USDG && asset != WARB, "new USDG/wARB position");
            if (asset != ARB) continue;
            added += p[i].value;
            ++legs;
            console2.log("NAV now counts ARB for", account);
            console2.log("  adapter", p[i].balanceAdapter, "debt", p[i].isDebt);
            console2.log("  ARB wei", p[i].amount);
            console2.logInt(p[i].value);
        }
    }

    function _priceHash(address asset) internal view returns (bytes32) {
        (bool ok, bytes memory out) = address(NAV).staticcall(abi.encodeCall(NAV.latestPrice, (asset)));
        return keccak256(abi.encode(ok, out));
    }

    function _arbValue(uint256 amount, address quote) internal view returns (int256) {
        (int256 arb,,,) = NAV.latestPrice(ARB);
        (int256 q,,,) = NAV.latestPrice(quote);
        return int256(amount) * arb / q / 1e12;
    }

    /// @dev Every Arbitrum avatar in client-configs, every address in test/integration/accounts.json and the OIV avatars.
    function _otherAccounts() internal view returns (address[] memory) {
        return vm.parseJsonAddressArray(vm.readFile(string.concat(DIR, "accounts-checked.json")), ".accounts");
    }
}
