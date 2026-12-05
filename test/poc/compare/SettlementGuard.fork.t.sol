// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {AaveV3Module} from "poc/fundconfig/modules/AaveV3Module.sol";
import {ExecutionOptions, IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {SettlementGuard} from "poc/settlement/SettlementGuard.sol";

interface ISafeModulesSettlement {
    function enableModule(address module) external;
}
interface IFundNavLeanSettlementTest {
    function AVATAR() external view returns (address);
    function fundNavLean(address quoteAsset, uint8 quoteDecimals) external view returns (int256);
}

interface IERC20MintSettlement is IERC20 {
    function decimals() external view returns (uint8);
}

interface IShareRolesSettlement {
    struct UserRequest {
        uint8 requestType;
        uint8 requestStatus;
        address asset;
        uint256 assetAmount;
        uint256 sharesAmount;
        address investor;
        address receiver;
        uint64 timestamp;
        uint64 expiryAt;
    }

    function OPERATOR() external view returns (bytes32);
    function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function grantRole(bytes32 role, address account) external;
    function totalSupply() external view returns (uint256);
    function assetDecimals(address asset) external view returns (uint8);
    function isApprovedAsset(address asset) external view returns (bool);
    function portfolioSafe() external view returns (address);
    function requestId() external view returns (uint256);
    function requestSubscription(uint256 assetsIn, uint256 minSharesOut, address asset, address receiver)
        external returns (uint256);
    function processRequests(uint256[] calldata approve, uint256[] calldata reject, address asset, uint256 price)
        external;
    function getRequest(uint256 id) external view returns (UserRequest memory);
}

contract SettlementGuardForkTest is Test {
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant AAVE_DP = 0x7B4EB56E7CD4b454BA8ff71E4518426369a138a3;
    address internal constant AAVE_ADAPTER = 0xa1b3c695A768A6Ce571fF699F463224CB32260C1;
    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address internal constant ETH_SAFE = 0x99b9F5F24205Cb88E33b1CC72008f644Fc23768b;
    address internal constant MANAGER_SAFE = 0x933eAA3F9b237bE3F8bd88BeEee643e7ae72595d;
    address internal constant ETH_SHARES = 0xED01a1Fe4e020Ca901F43E17B6203A7e0cEa818C;
    bytes32 internal constant ROLE_KEY = keccak256("settlement-guard-test");
    uint256 internal constant DEVIATION_BPS = 50;

    ModuleRegistry internal registry;
    AaveV3Module internal aaveSupply;
    FundConfig internal config;
    SettlementGuard internal guard;
    IShareRolesSettlement internal shares;
    IRolesV2 internal roles;
    address internal member;
    uint256 internal cloneSalt;

    function setUp() public {
        vm.createSelectFork(vm.envString("ETH_RPC_URL"), 26_548_683);
        shares = IShareRolesSettlement(ETH_SHARES);
        member = makeAddr("settlement member");

        registry = new ModuleRegistry(address(this));
        aaveSupply = new AaveV3Module(keccak256("aave-v3-core-supply"), AAVE_DP, AAVE_ADAPTER);
        registry.register(aaveSupply);
        config = new FundConfig(
            registry,
            INAVCalculator(NAV),
            IModuleProxyFactory(MODULE_FACTORY),
            ROLES_MASTERCOPY,
            ETH_SAFE,
            address(this),
            ROLE_KEY,
            ++cloneSalt
        );
        address configRoles = address(config.ROLES());
        vm.prank(ETH_SAFE);
        ISafeModulesSettlement(ETH_SAFE).enableModule(configRoles);
        // The test contract is the curator; no prank (an argument call would consume it anyway).
        config.addPosition(aaveSupply.moduleId(), bytes32(uint256(uint160(WETH))));

        guard = new SettlementGuard(ETH_SHARES, address(config), MANAGER_SAFE, DEVIATION_BPS);
        _grantOperator();
        _deployGuardRoles();
    }

    function test_honestNavPriceSettlesOneRequest() public {
        uint256[] memory ids = _requestBatch(1);
        _execute(ids, _referencePrice());
        assertEq(shares.getRequest(ids[0]).requestStatus, 1, "subscription was processed");
        assertEq(uint256(shares.requestId()), ids[0]);
    }

    function test_wrongCallerReverts() public {
        uint256 price = _referencePrice();
        vm.expectRevert(SettlementGuard.OnlyOperatorSafe.selector);
        guard.processRequests(new uint256[](0), new uint256[](0), WETH, price);
    }

    function test_constructorRejectsMismatchedSafe() public {
        address fakeConfig = makeAddr("mismatched fund config");
        address otherSafe = makeAddr("other safe");
        address portfolio = shares.portfolioSafe();
        vm.mockCall(fakeConfig, IFundNavLeanSettlementTest.AVATAR.selector, abi.encode(otherSafe));
        vm.expectRevert(abi.encodeWithSelector(SettlementGuard.FundSafeMismatch.selector, otherSafe, portfolio));
        new SettlementGuard(ETH_SHARES, fakeConfig, MANAGER_SAFE, DEVIATION_BPS);
    }

    function test_constructorRejectsDeviationLimitAboveCap() public {
        uint256 requestedBps = guard.MAX_DEVIATION_BPS() + 1;
        vm.expectRevert(
            abi.encodeWithSelector(SettlementGuard.DeviationLimitTooHigh.selector, requestedBps)
        );
        new SettlementGuard(ETH_SHARES, address(config), MANAGER_SAFE, requestedBps);
    }

    function test_negativeFundNavReverts() public {
        uint8 quoteDecimals = shares.assetDecimals(WETH);
        bytes memory navCall =
            abi.encodeWithSelector(IFundNavLeanSettlementTest.fundNavLean.selector, WETH, quoteDecimals);
        // Mocked: a declared debt leg larger than the assets gives a negative read, but building that fund on the fork
        // is out of scope for a guard test, which only needs the guard's refusal.
        vm.mockCall(address(config), navCall, abi.encode(int256(-1)));
        uint256[] memory none = new uint256[](0);
        vm.expectRevert(abi.encodeWithSelector(SettlementGuard.NegativeFundNav.selector, int256(-1)));
        vm.prank(MANAGER_SAFE);
        guard.processRequests(none, none, WETH, 1);
    }


    function test_zeroNavSupplyAndPricesRevert() public {
        uint256[] memory none = new uint256[](0);
        vm.mockCall(address(config), abi.encodeWithSelector(IFundNavLeanSettlementTest.fundNavLean.selector, WETH, uint8(18)), abi.encode(int256(0)));
        vm.prank(MANAGER_SAFE);
        vm.expectRevert(SettlementGuard.ZeroFundNav.selector);
        guard.processRequests(none, none, WETH, 1);
        vm.clearMockedCalls();

        vm.mockCall(ETH_SHARES, abi.encodeWithSelector(IShareRolesSettlement.totalSupply.selector), abi.encode(uint256(0)));
        vm.prank(MANAGER_SAFE);
        vm.expectRevert(SettlementGuard.EmptyShareSupply.selector);
        guard.processRequests(none, none, WETH, 1);
        vm.clearMockedCalls();

        vm.prank(MANAGER_SAFE);
        vm.expectRevert(SettlementGuard.ZeroSubmittedPrice.selector);
        guard.processRequests(none, none, WETH, 0);

        vm.mockCall(ETH_SHARES, abi.encodeWithSelector(IShareRolesSettlement.assetDecimals.selector, WETH), abi.encode(uint8(36)));
        vm.mockCall(address(config), abi.encodeWithSelector(IFundNavLeanSettlementTest.fundNavLean.selector, WETH, uint8(36)), abi.encode(int256(1)));
        vm.prank(MANAGER_SAFE);
        vm.expectRevert(SettlementGuard.ZeroReferencePrice.selector);
        guard.processRequests(none, none, WETH, 1);
    }

    function test_unapprovedQuoteRejectsBeforeNavRead() public {
        address unapproved = makeAddr("unapproved quote");
        vm.mockCall(ETH_SHARES, abi.encodeWithSelector(IShareRolesSettlement.isApprovedAsset.selector, unapproved), abi.encode(false));
        // No NAV mock: the real read reverts `QuoteNotDeclared` for this asset, so a guard that read NAV before the
        // approval check would fail this test with the wrong error.
        vm.prank(MANAGER_SAFE);
        vm.expectRevert(abi.encodeWithSelector(SettlementGuard.UnapprovedQuoteAsset.selector, unapproved));
        guard.processRequests(new uint256[](0), new uint256[](0), unapproved, 1);
    }

    /// WETH is a declared lean asset (Aave supply underlying) whose live decimals are 18. If kpkShares' stored
    /// scale disagrees, the guard must not price against either scale: the reader rejects the mismatch.
    function test_storedQuoteDecimalsMismatchReverts() public {
        vm.mockCall(ETH_SHARES, abi.encodeWithSelector(IShareRolesSettlement.assetDecimals.selector, WETH), abi.encode(uint8(6)));
        vm.prank(MANAGER_SAFE);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.QuoteDecimalsMismatch.selector, WETH, uint8(18), uint8(6)));
        guard.processRequests(new uint256[](0), new uint256[](0), WETH, 1);
    }

    function test_exactToleranceBoundaryBothSides() public {
        uint256[] memory none = new uint256[](0);
        uint256 referencePrice = _referencePrice();
        uint256 tolerance = referencePrice * DEVIATION_BPS / 10_000;
        vm.startPrank(MANAGER_SAFE);
        guard.processRequests(none, none, WETH, referencePrice + tolerance);
        referencePrice = _referencePrice();
        tolerance = referencePrice * DEVIATION_BPS / 10_000;
        guard.processRequests(none, none, WETH, referencePrice - tolerance);
        referencePrice = _referencePrice();
        tolerance = referencePrice * DEVIATION_BPS / 10_000;
        uint256 above = referencePrice + tolerance + 1;
        uint256 below = referencePrice - tolerance - 1;
        vm.expectRevert(
            abi.encodeWithSelector(SettlementGuard.PriceOutsideNavTolerance.selector, above, referencePrice, tolerance)
        );
        guard.processRequests(none, none, WETH, above);
        vm.expectRevert(
            abi.encodeWithSelector(SettlementGuard.PriceOutsideNavTolerance.selector, below, referencePrice, tolerance)
        );
        guard.processRequests(none, none, WETH, below);
        vm.stopPrank();
    }

    function test_gasForBatches1_10_50() public {
        _measureBatch(1);
        _measureBatch(10);
        _measureBatch(50);
    }

    function _execute(uint256[] memory ids, uint256 price) internal {
        bytes memory data = abi.encodeCall(guard.processRequests, (ids, new uint256[](0), WETH, price));
        vm.prank(member);
        roles.execTransactionWithRole(address(guard), 0, data, 0, ROLE_KEY, true);
    }

    /// Figures are gasleft() deltas around calls inside the test, not transaction receipts: they exclude intrinsic and
    /// calldata gas. NAV and processRequests are measured in separate calls from the same pre-settlement state; the
    /// overhead line is the Roles-call delta minus those two.
    function _measureBatch(uint256 n) internal {
        uint256[] memory ids = _requestBatch(n);
        uint256 price = _referencePrice();

        uint256 g = gasleft();
        config.fundNavLean(WETH, 18);
        uint256 navGas = g - gasleft();

        // Both probes start from the identical state (all n requests pending) and are reverted afterwards.
        uint256 snapshot = vm.snapshotState();
        uint256[] memory first = new uint256[](1);
        first[0] = ids[0];
        g = gasleft();
        vm.prank(address(guard));
        shares.processRequests(first, new uint256[](0), WETH, price);
        uint256 singleGas = g - gasleft();
        assertTrue(vm.revertToState(snapshot), "revert single-request gas probe");

        snapshot = vm.snapshotState();
        g = gasleft();
        vm.prank(address(guard));
        shares.processRequests(ids, new uint256[](0), WETH, price);
        uint256 processGas = g - gasleft();
        assertTrue(vm.revertToState(snapshot), "revert processRequests gas probe");

        bytes memory data = abi.encodeCall(guard.processRequests, (ids, new uint256[](0), WETH, price));
        g = gasleft();
        vm.prank(member);
        roles.execTransactionWithRole(address(guard), 0, data, 0, ROLE_KEY, true);
        uint256 totalGas = g - gasleft();
        for (uint256 i; i < ids.length; ++i) {
            assertEq(shares.getRequest(ids[i]).requestStatus, 1, "measured request was processed");
        }
        console2.log("SettlementGuard ETH Alpha batch size", n);
        console2.log("  Roles call gas delta (Roles -> Safe -> guard)", totalGas);
        console2.log("  fundNavLean call gas (separate call)", navGas);
        console2.log("  kpkShares.processRequests call gas (separate call)", processGas);
        console2.log("  overhead by subtraction", totalGas > navGas + processGas ? totalGas - navGas - processGas : 0);
        if (n > 1) console2.log("  processRequests marginal gas/request (same state)", (processGas - singleGas) / (n - 1));
    }

    function _requestBatch(uint256 n) internal returns (uint256[] memory ids) {
        ids = new uint256[](n);
        uint256 firstId = shares.requestId();
        uint256 amount = 1e15;
        for (uint256 i; i < n; ++i) {
            address depositor = makeAddr(string(abi.encodePacked("depositor-", vm.toString(i), "-", vm.toString(firstId))));
            deal(WETH, depositor, amount);
            vm.startPrank(depositor);
            IERC20(WETH).approve(ETH_SHARES, amount);
            uint256 id = shares.requestSubscription(amount, 1, WETH, depositor);
            vm.stopPrank();
            ids[i] = id;
        }
    }

    function _referencePrice() internal view returns (uint256) {
        uint256 nav = uint256(config.fundNavLean(WETH, shares.assetDecimals(WETH)));
        uint256 shareScale = 10 ** IERC20MintSettlement(ETH_SHARES).decimals();
        uint256 assetScale = 10 ** shares.assetDecimals(WETH);
        return nav * 1e8 * shareScale / (shares.totalSupply() * assetScale);
    }

    function _grantOperator() internal {
        bytes32 adminRole = shares.DEFAULT_ADMIN_ROLE();
        bytes32 operatorRole = shares.OPERATOR();
        address[] memory candidates = new address[](3);
        candidates[0] = 0x08a120CDce3A07c437cc46c5772A498ddC9b680C;
        candidates[1] = 0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537;
        candidates[2] = 0xAa5A7C7Ea51F276301f881F9CCB501a1dFeF4F72;
        for (uint256 i; i < candidates.length; ++i) {
            if (shares.hasRole(adminRole, candidates[i])) {
                vm.prank(candidates[i]);
                shares.grantRole(operatorRole, address(guard));
                return;
            }
        }
        revert("No known kpkShares DEFAULT_ADMIN_ROLE holder");
    }

    function _deployGuardRoles() internal {
        roles = IRolesV2(
            IModuleProxyFactory(MODULE_FACTORY).deployModule(
                ROLES_MASTERCOPY,
                abi.encodeCall(IRolesV2.setUp, (abi.encode(address(this), MANAGER_SAFE, MANAGER_SAFE))),
                ++cloneSalt
            )
        );
        vm.prank(MANAGER_SAFE);
        ISafeModulesSettlement(MANAGER_SAFE).enableModule(address(roles));
        roles.scopeTarget(ROLE_KEY, address(guard));
        roles.allowFunction(ROLE_KEY, address(guard), SettlementGuard.processRequests.selector, ExecutionOptions.Send);
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = ROLE_KEY;
        bool[] memory membership = new bool[](1);
        membership[0] = true;
        roles.assignRoles(member, keys, membership);
    }
}
