// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {UnsafeUpgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {LibraryPins} from "script/utils/LibraryPins.sol";
import {SickleWalletBalanceAdapter} from "src/balances/BalanceAdapters/SickleWalletBalanceAdapter.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {IComputedLabelSegments} from "src/balances/IComputedLabelSegments.sol";
import {NAVCalculator} from "src/nav/NAVCalculator.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {Mock_CustomPriceFeed} from "test/mocks/price_oracles.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/constants.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

/// @dev vfat SickleFactory forward map, settable per owner.
contract WalletTestSickleFactory {
    mapping(address => address) public sickles;

    function set(address owner, address sickle) external {
        sickles[owner] = sickle;
    }
}

/// @dev A Sickle: a contract that attests its owner and can hold native ether.
contract WalletTestSickle {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function setOwner(address owner_) external {
        owner = owner_;
    }

    receive() external payable {}
}

/// @title SickleWalletBalanceAdapterTest
/// @notice Unit tests against a real NAVCalculator (registry + pricing) and mock vfat contracts.
contract SickleWalletBalanceAdapterTest is Test {
    address internal constant NATIVE = address(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);

    NAVCalculator internal nav;
    address internal navImpl;
    SickleWalletBalanceAdapter internal adapter;
    WalletTestSickleFactory internal factory;
    WalletTestSickle internal sickle;

    Mock_ERC20 internal usdc;
    Mock_ERC20 internal dai;
    Mock_ERC20 internal weth;
    Mock_ERC20 internal unregistered;

    address internal admin = makeAddr("admin");
    address internal manager = makeAddr("manager");
    address internal account = makeAddr("account");

    function setUp() public {
        vm.etch(LibraryPins.PRICE_FEED_LIB, vm.deployCode("PriceFeedLib.sol:PriceFeedLib").code);
        vm.etch(LibraryPins.NAV_REGISTRY_LIB, vm.deployCode("NAVRegistryLib.sol:NAVRegistryLib").code);

        usdc = new Mock_ERC20("USDC", 6);
        dai = new Mock_ERC20("DAI", 18);
        weth = new Mock_ERC20("WETH", 18);
        unregistered = new Mock_ERC20("UNREG", 18);

        vm.startPrank(admin);
        navImpl = address(new NAVCalculator());
        nav = NAVCalculator(
            UnsafeUpgrades.deployUUPSProxy(
                navImpl, abi.encodeCall(NAVCalculator.initialize, (admin, address(0), "ETH"))
            )
        );
        nav.grantRole(MANAGER, manager);
        vm.stopPrank();

        vm.startPrank(manager);
        nav.addOrModifyPriceFeed(
            NATIVE,
            address(new Mock_CustomPriceFeed("ETH", NATIVE, 2000e8, 8)),
            IPrices.PriceType.Custom,
            type(uint256).max
        );
        _register(address(usdc), 1e8);
        _register(address(dai), 1e8);
        _register(address(weth), 2000e8);
        vm.stopPrank();

        factory = new WalletTestSickleFactory();
        sickle = new WalletTestSickle(account);
        factory.set(account, address(sickle));

        adapter = new SickleWalletBalanceAdapter(address(nav), address(factory));
    }

    function _register(address token, uint256 price) internal {
        nav.registerAsset(
            token, address(new Mock_CustomPriceFeed("X", token, price, 8)), IPrices.PriceType.Custom, type(uint256).max
        );
    }

    function _positions(address who) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositions(who, address(0));
    }

    // ── constructor / surface ─────────────────────────────────────────────────────────────────────────────────

    function test_constructor_pinsDependencies() public view {
        assertEq(address(adapter.NAV_CALCULATOR()), address(nav));
        assertEq(address(adapter.SICKLE_FACTORY()), address(factory));
    }

    function test_constructor_rejectsCodelessDependencies() public {
        address eoa = makeAddr("eoa");
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "NAVCalculator"));
        new SickleWalletBalanceAdapter(eoa, address(factory));
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "SickleFactory"));
        new SickleWalletBalanceAdapter(address(nav), eoa);
    }

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(adapter.supportsInterface(type(IComputedLabelSegments).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
        assertFalse(adapter.supportsInterface(0x12345678));
        assertEq(adapter.computedLabelSegments(), 1, "the only segment is the computed symbol");
    }

    function test_protocolName_isWallet() public view {
        assertEq(adapter.protocolName(), ProtocolNames.WALLET);
    }

    function test_underlyingAssetsSupported_isTheWholeRegistry() public view {
        address[] memory assets = adapter.underlyingAssetsSupported();
        assertEq(assets.length, 4, "native + three registered tokens");
        assertEq(assets[0], NATIVE);
        assertEq(assets[1], address(usdc));
        assertEq(assets[2], address(dai));
        assertEq(assets[3], address(weth));
    }

    // ── holder resolution ─────────────────────────────────────────────────────────────────────────────────────

    function test_noSickle_reportsNothing() public {
        address loner = makeAddr("loner");
        usdc.mint(loner, 5e6);
        assertEq(_positions(loner).length, 0);
        (address[] memory a,,) = adapter.getAdapterBalances(loner);
        assertEq(a.length, 0);
    }

    /// @notice The adapter reads the Sickle, never the account: the account's own wallet is the default adapter's.
    function test_admittedSickle_reportsOnlyTheSicklesBalances() public {
        usdc.mint(address(sickle), 100e6);
        weth.mint(address(sickle), 3e18);
        usdc.mint(account, 7e6);
        dai.mint(account, 9e18);

        INAVCalculator.PositionBalance[] memory p = _positions(account);
        assertEq(p.length, 2, "USDC + WETH from the Sickle; the account's DAI is not read");
        assertEq(p[0].balanceAsset.asset, address(usdc));
        assertEq(p[0].amount, 100e6, "the Sickle's USDC alone, not 107");
        assertEq(p[0].balanceAsset.decimals, 6);
        assertEq(p[1].balanceAsset.asset, address(weth));
        assertEq(p[1].amount, 3e18);
    }

    function test_accountWithEmptySickle_reportsNothingEvenWhenTheAccountHolds() public {
        usdc.mint(account, 7e6);
        vm.deal(account, 1 ether);
        assertEq(_positions(account).length, 0);
    }

    /// @notice The reverse attestation is load-bearing: a factory entry the Sickle does not confirm admits nothing.
    function test_sickleNamingAnotherOwner_reportsNothing() public {
        usdc.mint(address(sickle), 100e6);
        sickle.setOwner(makeAddr("someoneElse"));
        assertEq(_positions(account).length, 0);
        assertEq(adapter.sickleOf(account), address(0));
    }

    /// @notice The forward map is load-bearing too: a Sickle claiming an owner the factory does not map admits nothing.
    function test_sickleNotInTheFactory_reportsNothing() public {
        address stranger = makeAddr("stranger");
        WalletTestSickle squatter = new WalletTestSickle(stranger);
        usdc.mint(address(squatter), 100e6);
        assertEq(_positions(stranger).length, 0);
    }

    function test_unresponsiveFactory_failsOpenToNothing() public {
        usdc.mint(address(sickle), 100e6);
        vm.mockCallRevert(address(factory), abi.encodeWithSignature("sickles(address)", account), "down");
        assertEq(_positions(account).length, 0);
    }

    /// @notice Querying the Sickle itself yields nothing: it has no Sickle, and its own wallet is the default's.
    function test_querySickleDirectly_reportsNothing() public {
        usdc.mint(address(sickle), 100e6);
        assertEq(_positions(address(sickle)).length, 0);
    }

    // ── rows ──────────────────────────────────────────────────────────────────────────────────────────────────

    function test_rowsCarryTheWalletIdentity() public {
        usdc.mint(address(sickle), 100e6);
        INAVCalculator.PositionBalance[] memory p = _positions(account);
        assertEq(p.length, 1);
        assertEq(p[0].balanceAdapter, address(adapter));
        assertFalse(p[0].isDebt);
        assertFalse(p[0].isLocked);
        assertEq(p[0].protocolBrand, ProtocolIds.WALLET);
        assertEq(p[0].protocolId, ProtocolIds.WALLET);
        assertEq(p[0].protocolSubId, ProtocolIds.WALLET);
        assertEq(p[0].positionId, abi.encode(address(usdc)));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Wallet));
        assertEq(p[0].positionInstanceId, bytes32(0));
        assertEq(p[0].balanceAsset.symbol, "USDC", "metadata comes from the NAV registry");
    }

    function test_nativeBalance_reportedUnderTheSentinel() public {
        vm.deal(address(sickle), 2 ether);
        vm.deal(account, 5 ether);
        INAVCalculator.PositionBalance[] memory p = _positions(account);
        assertEq(p.length, 1);
        assertEq(p[0].balanceAsset.asset, NATIVE);
        assertEq(p[0].amount, 2 ether, "the Sickle's ether, not the account's");
        assertEq(p[0].positionId, abi.encode(NATIVE));
    }

    function test_unregisteredTokenHeldBySickle_isIgnored() public {
        unregistered.mint(address(sickle), 1e18);
        assertEq(_positions(account).length, 0);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(account, address(unregistered));
        assertEq(amount, 0);
    }

    /// @notice A token whose `balanceOf` reverts contributes nothing; the other assets are still reported.
    function test_revertingBalanceOf_failsOpenForThatAssetOnly() public {
        usdc.mint(address(sickle), 100e6);
        dai.mint(address(sickle), 4e18);
        vm.mockCallRevert(address(dai), abi.encodeCall(IERC20.balanceOf, (address(sickle))), "boom");
        INAVCalculator.PositionBalance[] memory p = _positions(account);
        assertEq(p.length, 1);
        assertEq(p[0].balanceAsset.asset, address(usdc));
    }

    // ── assetFilter ───────────────────────────────────────────────────────────────────────────────────────────

    function test_assetFilter() public {
        usdc.mint(address(sickle), 100e6);
        weth.mint(address(sickle), 3e18);
        vm.deal(address(sickle), 1 ether);

        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(account, address(weth));
        assertEq(p.length, 1);
        assertEq(p[0].balanceAsset.asset, address(weth));
        assertEq(p[0].amount, 3e18);

        p = adapter.getAdapterPositions(account, NATIVE);
        assertEq(p.length, 1);
        assertEq(p[0].amount, 1 ether);

        assertEq(adapter.getAdapterPositions(account, address(dai)).length, 0, "registered, zero balance");
        unregistered.mint(address(sickle), 1e18);
        assertEq(adapter.getAdapterPositions(account, address(unregistered)).length, 0, "unregistered");
        assertEq(adapter.getAdapterPositions(makeAddr("loner"), address(usdc)).length, 0, "no Sickle");
    }

    // ── getAdapterBalances / getAdapterBalanceForAsset ────────────────────────────────────────────────────────

    function test_getAdapterBalances() public {
        usdc.mint(address(sickle), 100e6);
        vm.deal(address(sickle), 1 ether);
        usdc.mint(account, 7e6);

        (address[] memory a, uint256[] memory amt, bool[] memory debt) = adapter.getAdapterBalances(account);
        assertEq(a.length, 2);
        assertEq(a[0], NATIVE);
        assertEq(amt[0], 1 ether);
        assertEq(a[1], address(usdc));
        assertEq(amt[1], 100e6);
        assertFalse(debt[0]);
        assertFalse(debt[1]);
    }

    function test_getAdapterBalanceForAsset() public {
        usdc.mint(address(sickle), 100e6);
        usdc.mint(account, 7e6);
        (uint256 amount, bool isDebt) = adapter.getAdapterBalanceForAsset(account, address(usdc));
        assertEq(amount, 100e6);
        assertFalse(isDebt);
        (amount,) = adapter.getAdapterBalanceForAsset(account, address(0));
        assertEq(amount, 0);
        (amount,) = adapter.getAdapterBalanceForAsset(makeAddr("loner"), address(usdc));
        assertEq(amount, 0);
    }

    // ── labels ────────────────────────────────────────────────────────────────────────────────────────────────

    function test_positionLabels_emptyProbe_returnsEmptyForThePerTokenLeaf() public view {
        assertEq(adapter.positionLabels("").length, 0);
        string[] memory labels = adapter.positionLabels(abi.encode(address(usdc)));
        assertEq(labels.length, 1);
        assertEq(labels[0], "USDC");
        labels = adapter.positionLabels(abi.encode(NATIVE));
        assertEq(labels.length, 1);
        assertEq(labels[0], "native");
    }

    function test_positionLabels_malformedIdsDegradeToEmpty() public view {
        assertEq(adapter.positionLabels(hex"1234").length, 0, "truncated");
        bytes32 dirty = bytes32(uint256(uint160(address(usdc))) | (uint256(1) << 200));
        assertEq(adapter.positionLabels(abi.encode(dirty)).length, 0, "dirty upper bits");
        assertEq(adapter.positionLabels(abi.encode(address(usdc), uint256(1))).length, 0, "multi-word");
    }

    // ── NAV integration ───────────────────────────────────────────────────────────────────────────────────────

    /// @notice Registered next to the default adapter, the Sickle's idle tokens add to the account's NAV, and the
    ///         two rows for one asset share a reconciliation key (same subId, positionId, asset and kind).
    function test_nav_sumsSickleIdleBalancesWithTheAccountsWallet() public {
        usdc.mint(account, 7e6);
        usdc.mint(address(sickle), 100e6);

        int256 before = nav.getAccountNav(account, address(0)).value;
        assertGt(before, 0);

        address[] memory one = new address[](1);
        one[0] = address(adapter);
        vm.prank(manager);
        nav.addBalanceAdapters(one);

        int256 afterValue = nav.getAccountNav(account, address(0)).value;
        assertEq(afterValue * 7, before * 107, "NAV covers 7 + 100 USDC");

        INAVCalculator.Position[] memory p = nav.getAccountPositions(account, address(0));
        assertEq(p.length, 2);
        address def = nav.erc20DefaultBalanceAdapter();
        bool sawDefault;
        bool sawSickle;
        for (uint256 i; i < 2; ++i) {
            assertEq(p[i].protocolSubId, ProtocolIds.WALLET);
            assertEq(p[i].positionId, abi.encode(address(usdc)));
            assertEq(uint8(p[i].positionKind), uint8(PositionKind.Wallet));
            if (p[i].balanceAdapter == def) sawDefault = p[i].amount == 7e6;
            if (p[i].balanceAdapter == address(adapter)) sawSickle = p[i].amount == 100e6;
        }
        assertTrue(sawDefault && sawSickle, "one row per holder, provenance by balanceAdapter");
    }

    // ── gas ───────────────────────────────────────────────────────────────────────────────────────────────────

    /// @notice Cold read with 24 registered assets, all held by BOTH the Sickle and the account (only the Sickle's
    ///         are read). Every contract the read touches is cooled first.
    function test_gas_coldReadAllAssetsHeld() public {
        uint256 extra = 20;
        Mock_ERC20[] memory toks = new Mock_ERC20[](extra);
        vm.startPrank(manager);
        for (uint256 i; i < extra; ++i) {
            toks[i] = new Mock_ERC20("T", 18);
            _register(address(toks[i]), 1e8);
        }
        vm.stopPrank();
        for (uint256 i; i < extra; ++i) {
            toks[i].mint(address(sickle), 1e18 + i);
            toks[i].mint(account, 1e18);
        }
        usdc.mint(address(sickle), 1e6);
        dai.mint(address(sickle), 1e18);
        weth.mint(address(sickle), 1e18);
        vm.deal(address(sickle), 1 ether);
        usdc.mint(account, 1e6);

        vm.cool(address(adapter));
        vm.cool(address(nav));
        vm.cool(navImpl);
        vm.cool(address(factory));
        vm.cool(address(sickle));
        vm.cool(address(usdc));
        vm.cool(address(dai));
        vm.cool(address(weth));
        for (uint256 i; i < extra; ++i) {
            vm.cool(address(toks[i]));
        }

        uint256 g = gasleft();
        INAVCalculator.PositionBalance[] memory p = adapter.getAdapterPositions(account, address(0));
        uint256 used = g - gasleft();

        assertEq(p.length, 24, "native + 23 tokens");
        emit log_named_uint("SickleWallet cold read, 24 assets held", used);
        assertLt(used, 450_000, "cold read budget");
    }
}
