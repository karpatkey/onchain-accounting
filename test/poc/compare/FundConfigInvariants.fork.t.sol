// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {IPositionModule, Accounting, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {WalletTokenModule} from "poc/fundconfig/modules/WalletTokenModule.sol";
import {ConditionFlat, ExecutionOptions, IModuleProxyFactory} from "poc/fundconfig/vendor/RolesV2.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {AggregatorV3Interface} from "@chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

interface INavSourcedBase {
    function BASE_ASSET() external view returns (address);
}
interface ICustomFeedRead {
    function getLatestPrice() external view returns (uint256 price, bool stale);
}

contract InvariantSafe {
    function record(address config, bytes32 moduleId, bytes32 instance) external {
        FundConfig(config).recordCoordinate(moduleId, instance);
    }
}

/// Receipt/debt token stand-in: its balance is the whole lean reading for kinds 1 and 2, so a settable balance
/// lets each test assert an exact NAV without depending on a protocol's accrual.
contract SettableToken {
    mapping(address => uint256) public balanceOf;
    function set(address account, uint256 amount) external { balanceOf[account] = amount; }
}
contract EmptyBrokenVault {
    function balanceOf(address) external pure returns (uint256) { return 0; }
    function convertToAssets(uint256) external pure returns (uint256) { revert("vault down"); }
}


contract InvariantPositionModule is IPositionModule {
    bytes32 private immutable _id;
    uint8 private immutable _kind;
    address[] private _assets;
    address[] private _receipts;
    bytes32 public canonicalNamespace;
    bool public dead;
    uint256 public value;
    address public adapter;

    constructor(bytes32 id_, uint8 kind_, address[] memory assets_, address[] memory receipts_) {
        _id = id_;
        _kind = kind_;
        _assets = assets_;
        _receipts = receipts_;
    }

    function setNamespace(bytes32 namespace) external { canonicalNamespace = namespace; }
    function setDead(bool dead_) external { dead = dead_; }
    function setValue(uint256 value_) external { value = value_; }

    function moduleId() external view returns (bytes32) { return _id; }
    function validate(bytes32) external pure {}
    function permissions(bytes32) external view returns (PermissionLeaf[] memory out) {
        if (_kind != 6) return new PermissionLeaf[](0);
        out = new PermissionLeaf[](1);
        out[0] = PermissionLeaf({
            target: address(this),
            selector: bytes4(0xdeadbeef),
            conditions: new ConditionFlat[](0),
            options: ExecutionOptions.DelegateCall
        });
    }
    function accounting(bytes32) external view returns (Accounting memory) {
        return Accounting(adapter, false, bytes32(0), address(0), LegFilter.Both);
    }
    function hasHolding(bytes32, address) external pure returns (bool) { return false; }
    function assets(bytes32) external view returns (address[] memory) { return _assets; }
    function receipts(bytes32) external view returns (address[] memory) { return _receipts; }
    function leanKind() external view returns (uint8) { return _kind; }
    function coordinateValue(bytes32, address) external view returns (uint256) { return value; }
    function coordinateIsDead(bytes32, address) external view returns (bool) { return dead; }
    function validateCoordinate(bytes32, address) external pure {}
    function leanAmount(bytes32, address) external view returns (uint256) { return value; }
}

/// Admission, identity, compaction and lean-read invariants of FundConfig. Assets are real priced tokens on the
/// fork (WETH, USDC, native ETH) so feed adoption runs against the live NAV registry; positions are mock modules
/// whose readings are set exactly, so every NAV assertion below is an exact integer.
contract FundConfigInvariantsForkTest is Test {
    uint256 internal constant FORK_BLOCK = 26_548_683;
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    /// DAI has a registered primary but zero monitor feeds at FORK_BLOCK (checked with getMonitorFeeds).
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    /// wstETH: registry primary is a NAV-sourced Custom feed at FORK_BLOCK (getPriceFeeds priceType 3).
    address internal constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    bytes32 internal constant ROLE_KEY = keccak256("fund-config-invariants");
    bytes32 internal constant WALLET_ID = keccak256("invariant-wallet");

    ModuleRegistry internal registry;
    FundConfig internal config;
    InvariantSafe internal safe;
    SettableToken internal r1;
    SettableToken internal r2;
    uint256 internal salt;

    function setUp() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), FORK_BLOCK);
        safe = new InvariantSafe();
        // The deterministic test address already holds mainnet ETH at FORK_BLOCK; zero it so NAVs are exact.
        vm.deal(address(safe), 0);
        registry = new ModuleRegistry(address(this));
        registry.register(IPositionModule(address(new WalletTokenModule(WALLET_ID))));
        config = new FundConfig(
            registry, INAVCalculator(NAV), IModuleProxyFactory(MODULE_FACTORY), ROLES_MASTERCOPY,
            address(safe), address(this), ROLE_KEY, ++salt
        );
        r1 = new SettableToken();
        r2 = new SettableToken();
    }

    // ---------------------------------------------------------------- helpers

    function _module(bytes32 id, uint8 kind, address[] memory assets_, address[] memory receipts_)
        internal returns (InvariantPositionModule module)
    {
        module = new InvariantPositionModule(id, kind, assets_, receipts_);
        registry.register(IPositionModule(address(module)));
    }

    function _one(address token) internal pure returns (address[] memory out) {
        out = new address[](1);
        out[0] = token;
    }

    function _two(address a, address b) internal pure returns (address[] memory out) {
        out = new address[](2);
        out[0] = a;
        out[1] = b;
    }

    function _wallet(address token) internal {
        config.addPosition(WALLET_ID, bytes32(uint256(uint160(token))));
    }

    function _coordinateKey(bytes32 namespace, bytes32 instance) internal pure returns (bytes32) {
        return keccak256(abi.encode("coordinate", namespace, instance));
    }

    function _navEth() internal view returns (int256) {
        return config.fundNavLean(NATIVE_ETH, 18);
    }

    // ---------------------------------------------------------------- compaction, removal, replacement

    /// Removing a two-asset position frees both asset slots; a later declaration that reuses one of them must be
    /// valued from the right slot. Exact: whole-unit amounts in the quote's own asset round-trip without loss.
    function test_removeTwoAssetPositionCompactsEachFreedAsset() public {
        bytes32 id = keccak256("two-asset-position");
        _module(id, 1, _two(WETH, USDC), _two(address(r1), address(r2)));
        config.addPosition(id, bytes32(uint256(1)));
        r1.set(address(safe), 2e18);
        assertEq(config.fundNavLean(WETH, 18), 2e18, "receipt leg 0 valued in WETH");
        r1.set(address(safe), 0);
        config.removePosition(id, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.QuoteNotDeclared.selector, WETH));
        config.fundNavLean(WETH, 18); // compaction freed WETH: it is no longer a declared asset

        bytes32 next = keccak256("usdc-after-compaction");
        _module(next, 1, _one(USDC), _one(address(r2)));
        config.addPosition(next, bytes32(uint256(2)));
        r2.set(address(safe), 1_000e6);
        assertEq(config.fundNavLean(USDC, 6), 1_000e6, "reused USDC slot valued after compaction");
    }

    /// Two debt legs on one underlying: both count, removal compacts the shared slot once.
    function test_duplicateUnderlyingDebtLegsCountAndCompactOnce() public {
        bytes32 id = keccak256("duplicate-underlying-legs");
        _module(id, 2, _two(WETH, WETH), _two(address(r1), address(r2)));
        config.addPosition(id, bytes32(uint256(1)));
        r1.set(address(safe), 1e18);
        r2.set(address(safe), 2e18);
        assertEq(config.fundNavLean(WETH, 18), -3e18, "both debt legs subtract");
        r1.set(address(safe), 0);
        r2.set(address(safe), 0);
        config.removePosition(id, bytes32(uint256(1)));
        _wallet(WETH);
        deal(WETH, address(safe), 5e18);
        assertEq(config.fundNavLean(WETH, 18), 5e18, "WETH slot reused as wallet asset");
    }

    /// Debt must not cancel cash: the variable-debt receipt is read, never the underlying wallet balance.
    function test_debtLegReadsReceiptNotWalletUnderlying() public {
        bytes32 id = keccak256("variable-debt");
        _module(id, 2, _one(WETH), _one(address(r1)));
        _wallet(WETH);
        config.addPosition(id, bytes32(uint256(1)));
        deal(WETH, address(safe), 5e18);
        r1.set(address(safe), 2e18);
        assertEq(config.fundNavLean(WETH, 18), 3e18, "cash 5 minus debt 2");
    }

    /// Replacement within one canonical exposure (v1 -> v2 of a protocol) keeps the exact NAV; replacement into a
    /// different exposure is refused, so a live debt cannot be swapped for an unrelated declaration.
    function test_replaceRequiresSameCanonicalExposureAndPreservesNav() public {
        bytes32 v1 = keccak256("lending-v1");
        bytes32 v2 = keccak256("lending-v2");
        bytes32 other = keccak256("unrelated");
        _module(v1, 1, _two(WETH, USDC), _two(address(r1), address(r2))).setNamespace(keccak256("lending"));
        _module(v2, 1, _two(WETH, USDC), _two(address(r1), address(r2))).setNamespace(keccak256("lending"));
        _module(other, 5, _one(WETH), new address[](0));
        config.addPosition(v1, bytes32(uint256(1)));
        r1.set(address(safe), 4e18);
        int256 beforeNav = config.fundNavLean(WETH, 18);
        assertEq(beforeNav, 4e18);
        r2.set(address(safe), 1_000e6);
        beforeNav = config.fundNavLean(WETH, 18);
        assertGt(beforeNav, 4e18, "second leg counted");

        vm.expectPartialRevert(FundConfig.DuplicateCanonicalPosition.selector);
        config.replacePosition(v1, bytes32(uint256(1)), other, bytes32(uint256(1)));

        config.replacePosition(v1, bytes32(uint256(1)), v2, bytes32(uint256(1)));
        FundConfig.Declared[] memory positions_ = config.positions();
        assertEq(positions_.length, 1);
        assertEq(positions_[0].moduleId, v2);
        assertEq(config.fundNavLean(WETH, 18), beforeNav, "replacement preserves NAV exactly");
    }

    /// A repeated receipt is refused on add; the same receipt moves across versions by replacement.
    function test_duplicateReceiptRejectedButAtomicReplaceWorks() public {
        bytes32 v1 = keccak256("receipt-version-one");
        bytes32 v2 = keccak256("receipt-version-two");
        _module(v1, 1, _one(WETH), _one(address(r1))).setNamespace(keccak256("receipt-protocol"));
        _module(v2, 1, _one(WETH), _one(address(r1))).setNamespace(keccak256("receipt-protocol"));
        config.addPosition(v1, bytes32(uint256(1)));
        r1.set(address(safe), 1e18);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.DuplicateReceipt.selector, address(r1)));
        config.addPosition(v2, bytes32(uint256(1)));
        config.replacePosition(v1, bytes32(uint256(1)), v2, bytes32(uint256(1)));
        assertEq(config.fundNavLean(WETH, 18), 1e18, "receipt counted once after replacement");
    }

    function test_repeatedReceiptWithinOneDeclarationRejected() public {
        bytes32 id = keccak256("repeated-receipt");
        _module(id, 1, _two(WETH, WETH), _two(address(r1), address(r1)));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.DuplicateReceipt.selector, address(r1)));
        config.addPosition(id, bytes32(uint256(1)));
    }

    // ---------------------------------------------------------------- canonical identity

    function test_coordinateIdentityDoesNotDependOnModuleVersion() public {
        bytes32 v1 = keccak256("coordinate-version-one");
        bytes32 v2 = keccak256("coordinate-version-two");
        bytes32 namespace = keccak256("request-collection");
        _module(v1, 6, _one(NATIVE_ETH), new address[](0)).setNamespace(namespace);
        InvariantPositionModule second = _module(v2, 6, _one(NATIVE_ETH), new address[](0));
        second.setNamespace(namespace);
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(v1, true);
        config.setCoordinateModule(v2, true);
        config.addPosition(v1, bytes32(uint256(42)));
        vm.expectRevert(
            abi.encodeWithSelector(FundConfig.DuplicateCanonicalPosition.selector, _coordinateKey(namespace, bytes32(uint256(42))))
        );
        config.addPosition(v2, bytes32(uint256(42)));
        second.setValue(3e18);
        config.replacePosition(v1, bytes32(uint256(42)), v2, bytes32(uint256(42)));
        assertEq(config.coordinateCount(), 1);
        assertEq(_navEth(), 3e18, "replacement ticket valued");
    }

    /// Equal ids in different collections are different exposures.
    function test_equalIdsInDifferentCollectionsAreBothAdmitted() public {
        bytes32 a = keccak256("collection-a");
        bytes32 b = keccak256("collection-b");
        _module(a, 6, _one(NATIVE_ETH), new address[](0)).setValue(1e18);
        _module(b, 6, _one(NATIVE_ETH), new address[](0)).setValue(2e18);
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(a, true);
        config.setCoordinateModule(b, true);
        config.addPosition(a, bytes32(uint256(7)));
        config.addPosition(b, bytes32(uint256(7)));
        assertEq(_navEth(), 3e18, "both tickets counted");
    }

    /// Attested caches (kind 4) are not settlement-grade: third parties can clear entries and epoch changes make them
    /// stale, so a kind-4 module cannot be declared at all.
    function test_attestedKindIsRefused() public {
        bytes32 id = keccak256("attested-reader");
        _module(id, 4, _one(WETH), new address[](0));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.InvalidPositionShape.selector, id));
        config.addPosition(id, bytes32(uint256(1)));
    }

    // ---------------------------------------------------------------- shapes and settlement eligibility

    function test_invalidLegShapesAreRejected() public {
        bytes32[7] memory ids = [
            keccak256("no-assets"),
            keccak256("short-receipts"),
            keccak256("missing-receipts"),
            keccak256("zero-receipt"),
            keccak256("kind7-two-assets"),
            keccak256("kind5-with-receipt"),
            keccak256("kind8")
        ];
        _module(ids[0], 1, new address[](0), new address[](0));
        _module(ids[1], 1, _two(WETH, USDC), _one(address(r1)));
        _module(ids[2], 3, _one(WETH), new address[](0));
        _module(ids[3], 2, _one(WETH), _one(address(0)));
        _module(ids[4], 7, _two(WETH, USDC), new address[](0));
        _module(ids[5], 5, _one(WETH), _one(address(r1)));
        _module(ids[6], 8, _one(WETH), new address[](0));
        for (uint256 i; i < ids.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(FundConfig.InvalidPositionShape.selector, ids[i]));
            config.addPosition(ids[i], bytes32(uint256(i + 1)));
        }
        bytes32 multiCoordinate = keccak256("multi-coordinate-assets");
        _module(multiCoordinate, 6, _two(NATIVE_ETH, NATIVE_ETH), new address[](0));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.InvalidPositionShape.selector, multiCoordinate));
        config.setCoordinateModule(multiCoordinate, true);
    }

    /// Modules without a lean read can be declared (Roles, reporting NAV) but block the settlement read.
    function test_kindZeroDeclarableButBlocksSettlementRead() public {
        bytes32 priced = keccak256("priced");
        bytes32 lp = keccak256("lp-without-lean-read");
        _module(priced, 1, _one(WETH), _one(address(r1)));
        _module(lp, 0, _one(USDC), new address[](0));
        config.addPosition(priced, bytes32(uint256(1)));
        r1.set(address(safe), 1e18);
        int256 beforeNav = config.fundNavLean(WETH, 18);
        config.addPosition(lp, bytes32(uint256(2)));
        vm.expectRevert(FundConfig.FundNotSettlementEligible.selector);
        config.fundNavLean(WETH, 18);
        config.removePosition(lp, bytes32(uint256(2)));
        assertEq(config.fundNavLean(WETH, 18), beforeNav, "eligible again after removal");
    }

    // ---------------------------------------------------------------- quote decimals

    function test_quoteDecimalsMustMatchStoredScale() public {
        _wallet(WETH);
        deal(WETH, address(safe), 1e18);
        assertEq(config.fundNavLean(WETH, 18), 1e18);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.QuoteDecimalsMismatch.selector, WETH, uint8(18), uint8(6)));
        config.fundNavLean(WETH, 6);
        _wallet(NATIVE_ETH);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.QuoteDecimalsMismatch.selector, NATIVE_ETH, uint8(18), uint8(6)));
        config.fundNavLean(NATIVE_ETH, 6);
    }

    // ---------------------------------------------------------------- feeds

    /// After adoption the lean read never consults the registry's feed configuration: making every registry
    /// config getter revert leaves the value unchanged. (Sequencer status stays live by design.)
    function test_leanPriceIgnoresRegistryAfterAdoption() public {
        _wallet(WETH);
        _wallet(USDC);
        deal(WETH, address(safe), 1e18);
        int256 beforeNav = config.fundNavLean(USDC, 6);
        assertGt(beforeNav, 0);
        vm.mockCallRevert(NAV, abi.encodeWithSelector(IPrices.getPriceFeeds.selector), "registry moved");
        vm.mockCallRevert(NAV, abi.encodeWithSelector(IPrices.getMonitorFeeds.selector), "registry moved");
        vm.mockCallRevert(NAV, abi.encodeWithSelector(IPrices.getAssetPricing.selector), "registry moved");
        vm.mockCallRevert(NAV, abi.encodeWithSignature("getPriceData(address)"), "registry moved");
        assertEq(config.fundNavLean(USDC, 6), beforeNav, "lean value independent of registry config");
    }

    /// Every adopted WETH monitor reports a stale round -> the read refuses rather than trusting the primary alone.
    function test_allMonitorsUnhealthyReverts() public {
        _wallet(WETH);
        deal(WETH, address(safe), 1e18);
        assertEq(config.fundNavLean(WETH, 18), 1e18);
        IPrices.PriceFeedConfig[] memory monitors = IPrices(NAV).getMonitorFeeds(WETH);
        assertGt(monitors.length, 0, "WETH has monitors at the fork block");
        for (uint256 i; i < monitors.length; ++i) {
            // Mocked: the fork cannot make a live aggregator stale; updatedAt = 1 is past every heartbeat.
            vm.mockCall(
                monitors[i].priceFeed,
                abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
                abi.encode(uint80(1), int256(1e8), uint256(1), uint256(1), uint80(1))
            );
        }
        vm.expectRevert(bytes("no healthy monitor"));
        config.fundNavLean(WETH, 18);
    }

    /// wstETH's registry primary is a NAV-sourced Custom feed (type 3 at FORK_BLOCK). Read from the adopted address,
    /// it gives exactly the registry's own selected price.
    function test_customPrimaryReadFromStoredFeedMatchesRegistry() public {
        _wallet(WSTETH);
        (int256 lean, uint8 leanDecimals, bool stale, bool irregular) = config.leanPriceData(WSTETH);
        assertFalse(stale);
        assertFalse(irregular);
        assertEq(leanDecimals, 8);
        INAVCalculator.PriceFeedData memory pd = INAVCalculator(NAV).getPriceDataNoDivergence(WSTETH);
        assertEq(pd.priceType == IPrices.PriceType.Custom, true, "fork primary is Custom");
        assertEq(pd.decimals, 8);
        assertEq(lean, pd.price, "stored Custom feed read equals the registry's selected price");
    }

    /// A NAV-sourced Custom feed prices `rate x registry base price`. Moving the registry's base price must not move
    /// the lean value: the read divides the registry base back out and uses its own adopted base price.
    function test_registryBasePriceCannotMoveCustomPrimary() public {
        _wallet(WSTETH);
        _wallet(USDC);
        deal(WSTETH, address(safe), 1e18);
        int256 beforeNav = config.fundNavLean(USDC, 6);
        assertGt(beforeNav, 0);
        address base = INavSourcedBase(_customPrimary(WSTETH)).BASE_ASSET();
        assertTrue(base != address(0), "wstETH feed is NAV-sourced");
        INAVCalculator.PriceFeedData memory pd = INAVCalculator(NAV).getPriceDataNoDivergence(base);
        (uint256 rawBefore,) = ICustomFeedRead(_customPrimary(WSTETH)).getLatestPrice();
        // Mocked: a registry whose base price is 10% high. The Custom feed itself reads this value.
        pd.price = pd.price * 11 / 10;
        vm.mockCall(NAV, abi.encodeWithSelector(INAVCalculator.getPriceDataNoDivergence.selector, base), abi.encode(pd));
        (uint256 rawAfter,) = ICustomFeedRead(_customPrimary(WSTETH)).getLatestPrice();
        assertGt(rawAfter, rawBefore * 109 / 100, "the feed's raw answer did move with the registry");
        // Bound 1 USDC unit: the feed floors rate x base to 8 decimals and the rescale floors once more, each under
        // 1e-8 USD per wstETH; the USDC conversion floors once.
        assertApproxEqAbs(config.fundNavLean(USDC, 6), beforeNav, 1, "registry base price does not move the lean value");
    }

    function _customPrimary(address asset) internal view returns (address) {
        return IPrices(NAV).getPriceFeeds(asset)[0].priceFeed;
    }

    /// Adoption failures revert the declaration instead of leaving the asset unadopted.
    function test_feedAdoptionFailuresRevert() public {
        vm.expectRevert(bytes("invalid monitors"));
        _wallet(DAI);
        vm.expectRevert(bytes("invalid monitors"));
        config.syncFeedsFromNav(DAI);
        address unpriced = address(new SettableToken());
        vm.expectRevert(bytes("no registered primary"));
        config.syncFeedsFromNav(unpriced);
    }

    // ---------------------------------------------------------------- coordinates

    function test_coordinateOptInRequiresWalletDeclarationOfItsAsset() public {
        bytes32 id = keccak256("needs-wallet");
        _module(id, 6, _one(NATIVE_ETH), new address[](0));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.WalletAssetNotDeclared.selector, NATIVE_ETH));
        config.setCoordinateModule(id, true);
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(id, true);
        assertTrue(config.coordinateModuleOptedIn(id));
    }

    /// The wallet declaration keeps claim proceeds counted: removing a dead ticket succeeds while ETH sits in the
    /// Safe, and the ETH stays in NAV; the wallet declaration itself cannot be dropped while funded.
    function test_nativeWalletCoverageSurvivesDeadTicketRemoval() public {
        bytes32 id = keccak256("native-coordinate");
        InvariantPositionModule module = _module(id, 6, _one(NATIVE_ETH), new address[](0));
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(id, true);
        config.addPosition(id, bytes32(uint256(1)));
        module.setDead(true);
        vm.deal(address(safe), 1 ether);
        config.removeDeadCoordinate(id, bytes32(uint256(1)));
        assertEq(_navEth(), 1 ether, "claim proceeds counted by the wallet declaration");
        bytes32 walletInstance = bytes32(uint256(uint160(NATIVE_ETH)));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.WalletDeclarationRequired.selector, NATIVE_ETH));
        config.removePosition(WALLET_ID, walletInstance);
    }

    function test_coordinatePermissionPersistsAfterLastTicketRemoval() public {
        bytes32 id = keccak256("permissioned-coordinate");
        InvariantPositionModule module = _module(id, 6, _one(NATIVE_ETH), new address[](0));
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(id, true);
        assertEq(config.permissionSet().length, 1);
        config.addPosition(id, bytes32(uint256(99)));
        module.setDead(true);
        config.removeDeadCoordinate(id, bytes32(uint256(99)));
        assertEq(config.coordinateCount(), 0);
        assertEq(config.permissionSet().length, 1);
    }

    /// Disabling new admissions for a module that still has a live ticket keeps the claim permission until the
    /// last ticket is gone; then the permission is uninstalled, and a later opt-in installs it exactly once.
    function test_disablingModuleWithLiveTicketKeepsClaimPermissionUntilLastTicket() public {
        bytes32 id = keccak256("disabled-with-live");
        InvariantPositionModule module = _module(id, 6, _one(NATIVE_ETH), new address[](0));
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(id, true);
        config.addPosition(id, bytes32(uint256(5)));
        config.setCoordinateModule(id, false);
        assertFalse(config.coordinateModuleOptedIn(id));
        PermissionLeaf[] memory leaves = config.permissionSet();
        assertEq(leaves.length, 1);
        assertEq(uint32(leaves[0].selector), uint32(bytes4(0xdeadbeef)));

        module.setDead(true);
        config.removeDeadCoordinate(id, bytes32(uint256(5)));
        assertEq(config.permissionSet().length, 0, "disabled module's permission removed with its last ticket");

        config.setCoordinateModule(id, true);
        assertEq(config.permissionSet().length, 1, "re-opt-in installs the leaf once");
    }


    /// A v2 module with the same namespace but fewer legs must not replace v1 while the dropped leg holds debt.
    function test_replaceRefusesToDropALeg() public {
        bytes32 v1 = keccak256("lending-v1-funded");
        bytes32 v2 = keccak256("lending-v2-funded");
        _module(v1, 2, _two(WETH, USDC), _two(address(r1), address(r2))).setNamespace(keccak256("lending-funded"));
        _module(v2, 2, _one(WETH), _one(address(r1))).setNamespace(keccak256("lending-funded"));
        config.addPosition(v1, bytes32(uint256(1)));
        r2.set(address(safe), 5_000e6);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.ReplacementDropsLeg.selector, address(r2)));
        config.replacePosition(v1, bytes32(uint256(1)), v2, bytes32(uint256(1)));
    }

    /// A funded LP declaration (kind 0, never lean-read) can move to its lean reader of the same exposure without
    /// being unwound; the read then values it exactly.
    function test_kindZeroPositionMovesToLeanReader() public {
        bytes32 v1 = keccak256("lp-kind0");
        bytes32 v2 = keccak256("lp-lean");
        _module(v1, 0, _one(WETH), new address[](0)).setNamespace(keccak256("lp-exposure"));
        InvariantPositionModule lean = _module(v2, 7, _one(WETH), new address[](0));
        lean.setNamespace(keccak256("lp-exposure"));
        lean.setValue(2e18);
        config.addPosition(v1, bytes32(uint256(1)));
        vm.expectRevert(FundConfig.FundNotSettlementEligible.selector);
        config.fundNavLean(WETH, 18);
        config.replacePosition(v1, bytes32(uint256(1)), v2, bytes32(uint256(1)));
        assertEq(config.positions()[0].moduleId, v2);
        assertEq(config.fundNavLean(WETH, 18), 2e18, "lean reader values the migrated position");
    }

    /// The kind-0 exemption covers the leg's kind, not its assets: a lean reader that drops one of the LP's assets
    /// (here the USDC side, which sits in the pool and is invisible to wallet coverage) is refused.
    function test_kindZeroReplacementCannotDropAnAsset() public {
        bytes32 v1 = keccak256("lp-kind0-two-assets");
        bytes32 v2 = keccak256("lp-lean-one-asset");
        _module(v1, 0, _two(WETH, USDC), new address[](0)).setNamespace(keccak256("lp-exposure-two"));
        _module(v2, 7, _one(WETH), new address[](0)).setNamespace(keccak256("lp-exposure-two"));
        config.addPosition(v1, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.ReplacementDropsLeg.selector, USDC));
        config.replacePosition(v1, bytes32(uint256(1)), v2, bytes32(uint256(1)));
    }

    /// Same exposure, different kind: a supply leg cannot be replaced by a debt leg on the same receipt.
    function test_replaceRefusesToChangeLegKind() public {
        bytes32 v1 = keccak256("kind-v1");
        bytes32 v2 = keccak256("kind-v2");
        _module(v1, 1, _one(WETH), _one(address(r1))).setNamespace(keccak256("kind-change"));
        _module(v2, 2, _one(WETH), _one(address(r1))).setNamespace(keccak256("kind-change"));
        config.addPosition(v1, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.ReplacementDropsLeg.selector, address(r1)));
        config.replacePosition(v1, bytes32(uint256(1)), v2, bytes32(uint256(1)));
    }

    /// kpkShares forwards the quote asset to the Safe on every approval; an undeclared quote would be priced but its
    /// balance never read.
    function test_undeclaredQuoteIsRefused() public {
        _wallet(NATIVE_ETH);
        config.syncFeedsFromNav(WETH);
        deal(WETH, address(safe), 100e18);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.QuoteNotDeclared.selector, WETH));
        config.fundNavLean(WETH, 18);
        _wallet(WETH);
        assertEq(config.fundNavLean(WETH, 18), 100e18, "declared quote cash counted");
    }

    function test_emptyVaultSkipsBrokenConversion() public {
        _wallet(WETH);
        deal(WETH, address(safe), 1e18);
        bytes32 id = keccak256("empty-broken-vault");
        EmptyBrokenVault vault = new EmptyBrokenVault();
        _module(id, 3, _one(WETH), _one(address(vault)));
        config.addPosition(id, bytes32(uint256(1)));
        assertEq(config.fundNavLean(WETH, 18), 1e18, "empty vault does not block wallet read");
    }

    /// A kind-0 declaration lists its assets without adopting feeds; a later priced declaration of the same asset
    /// must still run adoption, which refuses DAI (no monitor at the fork block).
    function test_feedAdoptionRunsWhenKindZeroListedTheAssetFirst() public {
        bytes32 lp = keccak256("lp-lists-dai-first");
        bytes32 priced = keccak256("lean-dai-second");
        _module(lp, 0, _one(DAI), new address[](0));
        _module(priced, 1, _one(DAI), _one(address(r1)));
        config.addPosition(lp, bytes32(uint256(1)));
        vm.expectRevert(bytes("invalid monitors"));
        config.addPosition(priced, bytes32(uint256(2)));
    }

    /// The wallet declaration that opt-in requires cannot be removed while the module still needs it: claim proceeds
    /// would otherwise make the last ticket's cleanup revert.
    function test_walletDeclarationRequiredByCoordinateModuleCannotBeRemoved() public {
        bytes32 id = keccak256("native-coordinate-needs-wallet");
        InvariantPositionModule module = _module(id, 6, _one(NATIVE_ETH), new address[](0));
        _wallet(NATIVE_ETH);
        config.setCoordinateModule(id, true);
        config.addPosition(id, bytes32(uint256(1)));
        bytes32 walletInstance = bytes32(uint256(uint160(NATIVE_ETH)));
        vm.expectRevert(abi.encodeWithSelector(FundConfig.WalletDeclarationRequired.selector, NATIVE_ETH));
        config.removePosition(WALLET_ID, walletInstance);
        module.setDead(true);
        vm.deal(address(safe), 1 ether);
        config.removeDeadCoordinate(id, bytes32(uint256(1)));
        assertEq(_navEth(), 1 ether, "claim proceeds counted after the last ticket is pruned");
        config.setCoordinateModule(id, false);
        vm.deal(address(safe), 0);
        config.removePosition(WALLET_ID, walletInstance);
        assertEq(config.positions().length, 0, "wallet declaration removable once no module needs it");
    }

    function test_keeperRequiresCoordinateOptIn() public {
        bytes32 id = keccak256("keeper-opt-in");
        _module(id, 6, _one(NATIVE_ETH), new address[](0));
        address keeper = makeAddr("keeper");
        config.setCoordinateSubmitter(keeper, true);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.CoordinateModuleNotOptedIn.selector, id));
        vm.prank(keeper);
        config.submitFor(id, bytes32(uint256(7)));
    }
}
