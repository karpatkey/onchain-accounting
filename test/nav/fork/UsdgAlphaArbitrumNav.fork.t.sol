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
import {syrupUSDG_L2_CustomPriceFeed} from "src/prices/protocols/syrupUSDG_L2_CustomPriceFeed.sol";
import {IMorpho, MarketParams, Market, Position as MorphoPosition, Id} from "morpho-blue/src/interfaces/IMorpho.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";

interface IOraclePrice {
    function price() external view returns (uint256);
}

/// @notice kpk USDG Alpha on Arbitrum: runs the two committed Safe files (timelock schedule + execute) against the live
///         NAVCalculator (after the price feed deploy) and checks the fund's positions are priced and that no other account's NAV moves except by the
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

    address internal constant SYRUP = 0xE1B0dC5A21b10f1634fBfbE9976fBA2Ee2e1c762;
    address internal constant SYRUP_RATE = 0x6b1aBf37cFB16deedD27D7C23168e7dF4feD8AFF;
    address internal constant MARKETS_META = 0xCFf47e28B51a7f4599150f73c348E1a155A93437;
    address internal constant SYRUP_WALLET_META = 0xDeE2BcC847DFc113ec70296C5D31e055a6cd902b;
    IMorpho internal constant MORPHO = IMorpho(USDG_SOURCE);
    bytes32 internal constant MARKET = 0xfc2a80cb390c45e7e79ad24792123fbf5a96d4653db44e29646fa7af159dda7c;
    address internal constant KEEPER = 0x9922B19e1d625D74026c8b824CDC5e00fd044dD2; // pending confirmation
    address internal constant FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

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

        assertEq(NAV.getRegisteredAssets().length, assets.length + 4, "exactly four assets added");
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

    function test_payload_deploysTheReviewedFeed() public {
        (bytes memory data, address feed) = _feed();
        assertEq(_payload("42161-usdg-nav-0-deploy-feed.json", 0, FACTORY), data, "deploy bytes");
        assertEq(feed.code.length, 0, "not yet deployed");
        _runPayload();
        assertGt(feed.code.length, 0, "deployed");
        (int256 price,, bool stale,) = NAV.latestPrice(SYRUP);
        (uint256 feedPrice,) = syrupUSDG_L2_CustomPriceFeed(feed).getLatestPrice();
        assertEq(uint256(price), feedPrice, "NAV reads this feed");
        assertFalse(stale);
    }

    /// @notice A looped syrupUSDG/USDG position: NAV must be idle + wallet + collateral - debt.
    function test_payload_valuesLoopedSyrupPosition() public {
        _runPayload();
        assertEq(NAV.getMetaInstances(MARKETS_META).length, 3, "market instances");
        assertEq(NAV.getMetaInstances(SYRUP_WALLET_META).length, 2, "wallet instances");

        MarketParams memory m = MORPHO.idToMarketParams(Id.wrap(MARKET));
        assertEq(m.loanToken, USDG);
        assertEq(m.collateralToken, SYRUP);

        vm.startPrank(USDG_SOURCE); // Morpho holds both tokens; used here as the funder and swap counterparty
        IERC20(SYRUP).transfer(AVATAR, 1_000e6);
        vm.stopPrank();

        vm.startPrank(AVATAR);
        IERC20(SYRUP).approve(address(MORPHO), type(uint256).max);
        MORPHO.supplyCollateral(m, 1_000e6, AVATAR, "");
        MORPHO.borrow(m, 800e6, 0, AVATAR, AVATAR);
        // loop: USDG out, syrupUSDG of about the same value in, supplied again
        IERC20(USDG).transfer(USDG_SOURCE, 700e6);
        vm.stopPrank();
        vm.prank(USDG_SOURCE);
        IERC20(SYRUP).transfer(AVATAR, 700e6);
        vm.prank(AVATAR);
        MORPHO.supplyCollateral(m, 680e6, AVATAR, "");
        // left in the Safe: 100 idle USDG and 20 idle syrupUSDG

        MORPHO.accrueInterest(m);
        MorphoPosition memory pos = MORPHO.position(Id.wrap(MARKET), AVATAR);
        Market memory mk = MORPHO.market(Id.wrap(MARKET));
        (uint256 shares, uint256 collateral) = (pos.borrowShares, pos.collateral);
        (uint256 assets, uint256 totalShares) = (mk.totalBorrowAssets, mk.totalBorrowShares);
        uint256 debt = (shares * (assets + 1) + totalShares + 1e6 - 1) / (totalShares + 1e6); // toAssetsUp
        assertEq(collateral, 1_680e6);
        assertEq(IERC20(USDG).balanceOf(AVATAR), 100e6);
        assertEq(IERC20(SYRUP).balanceOf(AVATAR), 20e6);

        (int256 pSyrup,,,) = NAV.latestPrice(SYRUP);
        (int256 pUsdg,,,) = NAV.latestPrice(USDG);
        uint256 expected = 100e6 + (20e6 + collateral) * uint256(pSyrup) / uint256(pUsdg) - debt;
        INAVCalculator.NAV memory n = NAV.getAccountNav(AVATAR, USDG);
        assertApproxEqAbs(uint256(n.value), expected, 3, "looped NAV");
        assertEq(n.stalePriceAssets.length, 0, "stale");
        assertEq(n.irregularPriceAssets.length, 0, "irregular");
        console2.log("looped NAV (USDG 6 dec)", uint256(n.value), "debt", debt);

        INAVCalculator.Position[] memory p = NAV.getAccountPositions(AVATAR, USDG);
        assertEq(p.length, 4, "idle USDG, idle syrupUSDG, collateral, debt");
        for (uint256 i; i < p.length; ++i) {
            if (p[i].isDebt) assertApproxEqAbs(p[i].amount, debt, 1, "debt leg");
            if (p[i].balanceAdapter == SYRUP_WALLET_META) assertEq(p[i].amount, 20e6, "wallet leg");
        }

        // The market's own oracle values the collateral the same way (same Chainlink rate feed).
        uint256 byOracle = collateral * IOraclePrice(m.oracle).price() / 1e36;
        assertApproxEqRel(collateral * uint256(pSyrup) / uint256(pUsdg), byOracle, 1e13, "vs oracle");
    }

    /// @notice The keeper grant is the second, non-timelocked transaction of the Council's schedule file.
    function test_payload_keeperGrant_countsUnclaimedWrappedArb() public {
        _runPayload();

        address holder = 0x430998C2a68BD316b24Ff783A5eEe5A04edE8F6b;
        uint256 cumulative = 5_599_791_651_593_094_908_811;
        uint256 unclaimed = 236_228_511_767_430_007_235;

        MerklRewardsAttestedBalanceAdapter merkl = MerklRewardsAttestedBalanceAdapter(MERKL);
        assertTrue(IAccessControl(MERKL).hasRole(merkl.SUBMITTER_ROLE(), KEEPER), "keeper role");

        MerklRewardsAttestedBalanceAdapter.Allocation[] memory a =
            new MerklRewardsAttestedBalanceAdapter.Allocation[](1);
        a[0].token = WARB;
        a[0].cumulativeAmount = cumulative;
        a[0].proof = vm.parseJsonBytes32Array(vm.readFile(string.concat(DIR, "merkl-proof-fixture.json")), ".proof");

        int256 before_ = NAV.getAccountNav(holder, USDG).value;
        vm.prank(KEEPER);
        merkl.submitProofs(holder, a);
        int256 added = NAV.getAccountNav(holder, USDG).value - before_;
        assertApproxEqAbs(added, _arbValue(unclaimed, USDG), 2, "unclaimed wARB");
        console2.log("unclaimed wARB adds USDG (6 dec)", uint256(added));
    }

    /// @dev Anyone deploys the feed, the Council sends every transaction of its schedule file, and executeBatch is
    ///      refused early and then sent by a stranger. The clock is put back so the pinned block's feeds stay fresh.
    function _runPayload() internal {
        address anyone = makeAddr("anyone");
        uint256 t0 = vm.getBlockTimestamp(); // not block.timestamp: via_ir re-reads it after the warp

        bytes memory deploy = _payload("42161-usdg-nav-0-deploy-feed.json", 0, FACTORY);
        vm.prank(anyone);
        (bool ok,) = FACTORY.call(deploy);
        assertTrue(ok, "deploy");

        vm.prank(COUNCIL);
        (ok,) = TIMELOCK.call(_payload("42161-usdg-nav-schedule.json", 0, TIMELOCK));
        assertTrue(ok, "schedule");
        vm.prank(COUNCIL);
        (ok,) = MERKL.call(_payload("42161-usdg-nav-schedule.json", 1, MERKL));
        assertTrue(ok, "grantRole");

        bytes memory execute = _payload("42161-usdg-nav-execute.json", 0, TIMELOCK);
        vm.prank(anyone);
        (ok,) = TIMELOCK.call(execute);
        assertFalse(ok, "executed before the delay");

        vm.warp(t0 + 259_200 + 1);
        vm.prank(anyone);
        (ok,) = TIMELOCK.call(execute);
        assertTrue(ok, "execute");
        vm.warp(t0);
    }

    function _payload(string memory file, uint256 index, address target) internal view returns (bytes memory) {
        string memory json = vm.readFile(string.concat(DIR, file));
        string memory tx_ = string.concat(".transactions[", vm.toString(index), "]");
        assertEq(vm.parseJsonString(json, ".chainId"), "42161", "chain");
        assertEq(vm.parseJsonAddress(json, string.concat(tx_, ".to")), target, "target");
        return vm.parseJsonBytes(json, string.concat(tx_, ".data"));
    }

    /// @dev The address the batch registers is the CREATE2 address of this tree's bytecode and the reviewed arguments.
    function _feed() internal pure returns (bytes memory data, address feed) {
        bytes memory init = abi.encodePacked(
            type(syrupUSDG_L2_CustomPriceFeed).creationCode,
            abi.encode(SYRUP, SYRUP_RATE, uint256(86_400), address(NAV), USDG)
        );
        bytes32 salt = keccak256("syrupUSDG_L2");
        data = abi.encodePacked(salt, init);
        feed = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), FACTORY, salt, keccak256(init))))));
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
            assertTrue(asset != USDG && asset != WARB && asset != SYRUP, "new USDG/wARB/syrupUSDG position");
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
