// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {ConditionFlat, ExecutionOptions, IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {MorphoVaultModule} from "poc/fundconfig/modules/MorphoVaultModule.sol";
import {AaveV3Module} from "poc/fundconfig/modules/AaveV3Module.sol";
import {AaveV3BorrowModule} from "poc/fundconfig/modules/AaveV3BorrowModule.sol";
import {EtherFiAssistedModule} from "poc/fundconfig/modules/EtherFiAssistedModule.sol";
import {SwapModule} from "poc/fundconfig/modules/SwapModule.sol";
import {NoPositionAdapter} from "poc/fundconfig/modules/swap/NoPositionAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";

interface ISafeFork {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function enableModule(address module) external;
}

interface ISafeProxyFactoryFork {
    function createProxyWithNonce(address singleton, bytes memory initializer, uint256 saltNonce)
        external
        returns (address proxy);
}

interface IERC4626Fork {
    function deposit(uint256 assets, address receiver) external returns (uint256);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
    function balanceOf(address account) external view returns (uint256);
}

interface IAavePoolFork {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function borrow(address asset, uint256 amount, uint256 interestRateMode, uint16 referralCode, address onBehalfOf)
        external
        returns (uint256);
    function repay(address asset, uint256 amount, uint256 interestRateMode, address onBehalfOf)
        external
        returns (uint256);
}

interface IAaveDataProviderFork {
    function ADDRESSES_PROVIDER() external view returns (address);
}

interface IAavePoolAddressesProviderFork {
    function getPool() external view returns (address);
}

interface IEtherFiAssistantFork {
    function requestWithdraw(uint256 amount) external returns (uint256 requestId);
}

/// @notice T1-T7 for the FundConfig POC, on a mainnet fork at a pinned block.
/// @dev Every test deploys a fresh Safe (Safe 1.4.1) and a fresh FundConfig, so no state leaks across tests.
contract FundConfigForkTest is TestEnvConfigurator {
    uint256 internal constant FORK_BLOCK = 26_500_000;

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant MORPHO_VAULT = 0xe108fbc04852B5df72f9E44d7C29F47e7A993aDd; // kpk_USDC_Prime
    address internal constant AAVE_DATA_PROVIDER = 0x7B4EB56E7CD4b454BA8ff71E4518426369a138a3;
    address internal constant MORPHO_ADAPTER = 0x72a012B30b240458C3f79fd20E5c2A907d77e54f; // MorphoVaultsMeta
    address internal constant META_MORPHO_FACTORY = 0x1897A8997241C1cD4bD0698647e4EB7213535c24;
    address internal constant VAULT_V2_FACTORY = 0xA1D94F746dEfa1928926b84fB2596c06926C0405;
    address internal constant AAVE_ADAPTER = 0xa1b3c695A768A6Ce571fF699F463224CB32260C1; // AaveV3InstancesMeta
    address internal constant ETHERFI_ADAPTER = 0xd074FAf8D8f2909BE3E6D51c219916065c5d870A; // EtherFiWithdrawalQueueAssisted
    address internal constant ETHERFI_ASSISTANT = 0xD2EA372e6c1bA08cE3d20F4Ce69d68f13E1F92c4;
    address internal constant LIQUIDITY_POOL = 0x308861A430be4cce5502d0A12724771Fc6DaF216;
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    address internal constant EETH = 0x35fA164735182de50811E8e2E824cFb9B6118ac2;
    address internal constant EETH_WHALE = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    // Curve 3pool LP: a real ERC20 the NAV has no price feed for at the fork block.
    address internal constant THREE_CRV = 0x6c3F90f043a72FA612cbac8115EE7e52BDe6E490;
    address internal constant NAV_PROXY = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;

    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address internal constant SAFE_PROXY_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address internal constant SAFE_SINGLETON = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address internal constant FALLBACK_HANDLER = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;

    bytes32 internal constant ROLE_KEY = keccak256("manager");
    uint8 internal constant CALL = 0;
    uint8 internal constant DELEGATECALL = 1;

    address internal safeOwner;
    address internal curator;
    address internal manager;
    ModuleRegistry internal registry;
    MorphoVaultModule internal morpho;
    AaveV3Module internal aave;
    AaveV3BorrowModule internal aaveBorrow;
    EtherFiAssistedModule internal etherfi;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
        safeOwner = makeAddr("safeOwner");
        curator = makeAddr("curator");
        manager = makeAddr("manager");

        registry = new ModuleRegistry(address(this));
        morpho = new MorphoVaultModule(MORPHO_ADAPTER, META_MORPHO_FACTORY, VAULT_V2_FACTORY);
        aave = new AaveV3Module(keccak256("aave-v3-supply"), AAVE_DATA_PROVIDER, AAVE_ADAPTER);
        aaveBorrow = new AaveV3BorrowModule(keccak256("aave-v3-borrow"), AAVE_DATA_PROVIDER, AAVE_ADAPTER);
        etherfi = new EtherFiAssistedModule(ETHERFI_ASSISTANT, ETHERFI_ADAPTER);
        registry.register(morpho);
        registry.register(aave);
        registry.register(aaveBorrow);
        registry.register(etherfi);
    }

    // ---------------------------------------------------------------- helpers

    function _newFund(uint256 saltNonce) internal returns (address safe, FundConfig fc, IRolesV2 roles) {
        address[] memory owners = new address[](1);
        owners[0] = safeOwner;
        bytes memory init = abi.encodeCall(
            ISafeFork.setup, (owners, 1, address(0), "", FALLBACK_HANDLER, address(0), 0, payable(address(0)))
        );
        safe = ISafeProxyFactoryFork(SAFE_PROXY_FACTORY).createProxyWithNonce(SAFE_SINGLETON, init, saltNonce);

        fc = new FundConfig(
            registry,
            INAVCalculator(NAV_PROXY),
            IModuleProxyFactory(MODULE_FACTORY),
            ROLES_MASTERCOPY,
            safe,
            curator,
            ROLE_KEY,
            saltNonce
        );
        roles = fc.ROLES();

        vm.prank(safe);
        ISafeFork(safe).enableModule(address(roles));
    }

    function _addr(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function _addPosition(FundConfig fc, IPositionModule module, bytes32 instance) internal {
        bytes32 moduleId = module.moduleId();
        vm.prank(curator);
        fc.addPosition(moduleId, instance);
    }

    function _manager(FundConfig fc) internal {
        vm.prank(curator);
        fc.assignManager(manager, true);
    }

    function _exec(IRolesV2 roles, address to, bytes memory data, uint8 op) internal {
        vm.prank(manager);
        roles.execTransactionWithRole(to, 0, data, op, ROLE_KEY, true);
    }

    function _aavePool() internal view returns (address) {
        return IAavePoolAddressesProviderFork(IAaveDataProviderFork(AAVE_DATA_PROVIDER).ADDRESSES_PROVIDER()).getPool();
    }

    // ---------------------------------------------------------------- T1

    /// @notice T1: declared Morpho vault + Aave USDC; the manager deposits through Roles and NAV tracks the funded value.
    function test_T1_allowedPath_fundNavTracksDeposits() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(1);
        deal(USDC, safe, 200_000e6);

        _addPosition(fc, morpho, _addr(MORPHO_VAULT));
        _addPosition(fc, aave, _addr(USDC));
        _manager(fc);

        (int256 navBefore, bool staleBefore) = fc.fundNav(USDC);
        assertFalse(staleBefore);
        assertGt(navBefore, 0);

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (MORPHO_VAULT, 100_000e6)), CALL);
        _exec(roles, MORPHO_VAULT, abi.encodeCall(IERC4626Fork.deposit, (100_000e6, safe)), CALL);

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (_aavePool(), 100_000e6)), CALL);
        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.supply, (USDC, 100_000e6, safe, 0)), CALL);

        assertEq(IERC20(USDC).balanceOf(safe), 0);
        assertGt(IERC4626Fork(MORPHO_VAULT).balanceOf(safe), 0);

        (int256 navAfter, bool staleAfter) = fc.fundNav(USDC);
        assertFalse(staleAfter);
        assertApproxEqRel(uint256(navAfter), uint256(navBefore), 1e15);
    }

    // ---------------------------------------------------------------- T2

    /// @notice T2: undeclared target, undeclared spender, and a receiver other than the Safe all revert.
    function test_T2_denied() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(2);
        deal(USDC, safe, 1_000e6);

        _addPosition(fc, morpho, _addr(MORPHO_VAULT));
        _addPosition(fc, aave, _addr(USDC));
        _manager(fc);

        address undeclaredVault = makeAddr("undeclaredVault");
        vm.expectRevert();
        _exec(roles, undeclaredVault, abi.encodeCall(IERC4626Fork.deposit, (1e6, safe)), CALL);

        vm.expectRevert();
        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (makeAddr("undeclaredSpender"), 1e6)), CALL);

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (MORPHO_VAULT, 1_000e6)), CALL);
        vm.expectRevert();
        _exec(roles, MORPHO_VAULT, abi.encodeCall(IERC4626Fork.deposit, (1e6, manager)), CALL);
    }

    // ---------------------------------------------------------------- T3

    /// @notice T3: the shared approve(USDC) is merged across Morpho and Aave; removing one spender leaves the other.
    function test_T3_mergeAndRemoval() public {
        (, FundConfig fc, IRolesV2 roles) = _newFund(3);
        _addPosition(fc, morpho, _addr(MORPHO_VAULT));
        _addPosition(fc, aave, _addr(USDC));
        _manager(fc);

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (MORPHO_VAULT, 1e6)), CALL);
        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (_aavePool(), 1e6)), CALL);

        bytes32 moduleId = morpho.moduleId();
        vm.prank(curator);
        fc.removePosition(moduleId, _addr(MORPHO_VAULT));

        vm.expectRevert();
        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (MORPHO_VAULT, 1e6)), CALL);

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (_aavePool(), 2e6)), CALL);
    }

    // ---------------------------------------------------------------- T4

    /// @notice T4: removePosition reverts while the position holds value and succeeds after full withdrawal.
    function test_T4_removalGuard() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(4);
        deal(USDC, safe, 50_000e6);
        _addPosition(fc, aave, _addr(USDC));
        _manager(fc);

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (_aavePool(), 50_000e6)), CALL);
        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.supply, (USDC, 50_000e6, safe, 0)), CALL);

        bytes32 instance = _addr(USDC);
        bytes32 moduleId = aave.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, moduleId, instance));
        fc.removePosition(moduleId, instance);

        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.withdraw, (USDC, type(uint256).max, safe)), CALL);
        assertGt(IERC20(USDC).balanceOf(safe), 49_999e6);

        // The wallet rule blocks removal while the Safe holds an asset losing its last declaration; sweep first.
        address sink = makeAddr("t4sink");
        uint256 balanceToSweep = IERC20(USDC).balanceOf(safe);
        vm.prank(safe);
        IERC20(USDC).transfer(sink, balanceToSweep);

        vm.prank(curator);
        fc.removePosition(moduleId, instance);

        address pool = _aavePool();
        vm.expectRevert();
        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (pool, 1e6)), CALL);
    }

    // ---------------------------------------------------------------- T5

    /// @notice T5: the EtherFi module lets the manager delegatecall the assistant; the direct LiquidityPool call is denied.
    function test_T5_assistedCompleteness() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(5);
        _addPosition(fc, etherfi, _addr(ETHERFI_ASSISTANT));
        _manager(fc);

        // eETH itself is a declared wallet asset: `requestWithdraw` consumes it, so undeclared it would
        // silently drop out of NAV at declaration time.
        address[] memory etherfiAssets = etherfi.assets(_addr(ETHERFI_ASSISTANT));
        assertEq(etherfiAssets.length, 2);
        assertEq(etherfiAssets[0], NATIVE_ETH);
        assertEq(etherfiAssets[1], EETH);

        vm.prank(EETH_WHALE);
        IERC20(EETH).transfer(safe, 10 ether);
        (int256 navWallet,) = fc.fundNav(USDC);

        _exec(roles, ETHERFI_ASSISTANT, abi.encodeCall(IEtherFiAssistantFork.requestWithdraw, (5 ether)), DELEGATECALL);
        assertApproxEqRel(IERC20(EETH).balanceOf(safe), 5 ether, 1e15);

        // The queued half moves onto the assisted adapter, so NAV stays continuous across the transition.
        (int256 navQueued,) = fc.fundNav(USDC);
        assertApproxEqRel(uint256(navQueued), uint256(navWallet), 1e15);

        vm.expectRevert();
        _exec(
            roles, LIQUIDITY_POOL, abi.encodeWithSignature("requestWithdraw(address,uint256)", manager, 1 ether), CALL
        );
    }

    // ---------------------------------------------------------------- T6

    /// @notice T6: identical config in two funds; the second fund's setup is cheaper because condition buffers dedupe.
    function test_T6_gasDedupe() public {
        uint256 totalA;
        uint256 totalB;

        (, FundConfig fcA,) = _newFund(60);
        _addPosition(fcA, morpho, _addr(MORPHO_VAULT));
        uint256 gasA1 = vm.lastCallGas().gasTotalUsed;
        _addPosition(fcA, aave, _addr(USDC));
        uint256 gasA2 = vm.lastCallGas().gasTotalUsed;

        (, FundConfig fcB,) = _newFund(61);
        _addPosition(fcB, morpho, _addr(MORPHO_VAULT));
        uint256 gasB1 = vm.lastCallGas().gasTotalUsed;
        _addPosition(fcB, aave, _addr(USDC));
        uint256 gasB2 = vm.lastCallGas().gasTotalUsed;

        totalA = gasA1 + gasA2;
        totalB = gasB1 + gasB2;

        console2.log("T6 fund A addPosition(morpho) gas", gasA1);
        console2.log("T6 fund A addPosition(aave) gas", gasA2);
        console2.log("T6 fund B addPosition(morpho) gas", gasB1);
        console2.log("T6 fund B addPosition(aave) gas", gasB2);
        console2.log("T6 fund A total gas", totalA);
        console2.log("T6 fund B total gas", totalB);

        assertLt(totalB, totalA);
    }

    // ---------------------------------------------------------------- T7

    /// @notice T7: FundConfig owns Roles; owner-only Roles calls and direct Safe calls are not reachable by anyone else.
    function test_T7_noBypass() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(7);
        _addPosition(fc, morpho, _addr(MORPHO_VAULT));
        _manager(fc);

        assertEq(roles.owner(), address(fc));

        vm.prank(curator);
        vm.expectRevert();
        roles.allowFunction(ROLE_KEY, USDC, IERC20.approve.selector, ExecutionOptions.None);

        vm.prank(curator);
        (bool ok,) = address(fc)
            .call(
                abi.encodeWithSignature(
                    "allowFunction(bytes32,address,bytes4,uint8)", ROLE_KEY, USDC, IERC20.approve.selector, 0
                )
            );
        assertFalse(ok);

        vm.prank(curator);
        (ok,) = address(fc).call(abi.encodeWithSignature("scopeTarget(bytes32,address)", ROLE_KEY, USDC));
        assertFalse(ok);

        vm.expectRevert();
        _exec(roles, safe, abi.encodeCall(ISafeFork.enableModule, (makeAddr("attacker"))), CALL);
    }

    // ---------------------------------------------------------------- T8-T11 (review fixes)

    /// @notice T8: co-declared supply and borrow on one reserve count each leg once in fundNav, and each
    ///         removal guard is per leg (borrow removal is not blocked by the supply leg, and vice versa).
    function test_T8_aaveLegFilter() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(80);
        deal(WETH, safe, 1 ether);
        _addPosition(fc, aave, _addr(WETH));
        _addPosition(fc, aaveBorrow, _addr(USDC));
        _manager(fc);

        _exec(roles, WETH, abi.encodeCall(IERC20.approve, (_aavePool(), 1 ether)), CALL);
        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.supply, (WETH, 1 ether, safe, 0)), CALL);
        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.borrow, (USDC, 100e6, 2, 0, safe)), CALL);
        assertEq(IERC20(USDC).balanceOf(safe), 100e6);

        // Independent leg values, priced through the same NAV calculator.
        uint256 aUsd = uint256(_calcValue(WETH, 1 ether));
        uint256 dUsd = uint256(_calcValue(USDC, 100e6));

        // Sweep the borrowed cash: NAV must be exactly +aToken - debt (each leg once).
        address sink = makeAddr("t8sink");
        vm.prank(safe);
        IERC20(USDC).transfer(sink, 100e6);
        (int256 nav, bool stale) = fc.fundNav(USDC);
        assertFalse(stale);
        assertApproxEqAbs(uint256(nav), aUsd - dUsd, aUsd / 10_000);

        // Debt outstanding: the borrow position cannot be removed.
        bytes32 supplyId = aave.moduleId();
        bytes32 borrowId = aaveBorrow.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, borrowId, _addr(USDC)));
        fc.removePosition(borrowId, _addr(USDC));

        // Repay, then the borrow position is removable WHILE the supply leg still holds its aToken.
        deal(USDC, safe, 101e6);
        vm.startPrank(safe);
        IERC20(USDC).approve(_aavePool(), type(uint256).max);
        IAavePoolFork(_aavePool()).repay(USDC, type(uint256).max, 2, safe);
        vm.stopPrank();
        uint256 repaymentDust = IERC20(USDC).balanceOf(safe);
        if (repaymentDust != 0) {
            address sink = makeAddr("t8repaySink");
            vm.prank(safe);
            IERC20(USDC).transfer(sink, repaymentDust);
        }
        vm.prank(curator);
        fc.removePosition(borrowId, _addr(USDC));

        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, supplyId, _addr(WETH)));
        fc.removePosition(supplyId, _addr(WETH));
    }

    /// @notice T9: a stale debt-asset feed with a fresh quote makes fundNav report stale (the asset's own
    ///         stale flag, which calculateValue drops, is surfaced).
    function test_T9_staleDebtAssetFlagged() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(81);
        deal(WETH, safe, 1 ether);
        _addPosition(fc, aave, _addr(WETH));
        _addPosition(fc, aaveBorrow, _addr(USDC));
        _manager(fc);

        _exec(roles, WETH, abi.encodeCall(IERC20.approve, (_aavePool(), 1 ether)), CALL);
        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.supply, (WETH, 1 ether, safe, 0)), CALL);
        _exec(roles, _aavePool(), abi.encodeCall(IAavePoolFork.borrow, (USDC, 100e6, 2, 0, safe)), CALL);

        // Quote = USD (address(0)): its "feed" is the native token, so a fresh flag on the debt asset is the
        // only staleness source. Sweep the borrowed cash so the debt leg is the only USDC exposure.
        address sink = makeAddr("t9sink");
        uint256 borrowedBalance = IERC20(USDC).balanceOf(safe);
        vm.prank(safe);
        IERC20(USDC).transfer(sink, borrowedBalance);

        (, bool staleBefore) = fc.fundNav(address(0));
        assertFalse(staleBefore, "fresh at fork block");

        vm.warp(block.timestamp + 30 days);
        (, bool staleAfter) = fc.fundNav(address(0));
        assertTrue(staleAfter, "stale debt asset must flag");
    }

    /// @notice T10: removal merges and revokes the leaves INSTALLED at declaration, not a fresh module
    ///         derivation. The mock module changes its answer after the declaration; the old target must be
    ///         revoked and the new one never scoped.
    function test_T10_removalUsesPersistedLeaves() public {
        NoPositionAdapter noPosition = new NoPositionAdapter();
        MutablePermissionModule mutableModule = new MutablePermissionModule(address(noPosition));
        registry.register(mutableModule);
        (, FundConfig fc, IRolesV2 roles) = _newFund(82);
        address tokenA = address(new MockPermissionToken());
        address tokenB = address(new MockPermissionToken());
        mutableModule.setTarget(tokenA);

        bytes32 mutableId = mutableModule.moduleId();
        vm.prank(curator);
        fc.addPosition(mutableId, bytes32(uint256(1)));
        _manager(fc);

        _exec(roles, tokenA, abi.encodeCall(IERC20.approve, (address(this), 1)), CALL);

        // The module's CURRENT answer now points elsewhere; removal must still unwind the installed set.
        mutableModule.setTarget(tokenB);
        vm.prank(curator);
        fc.removePosition(mutableId, bytes32(uint256(1)));

        assertEq(fc.permissionSet().length, 0);
        vm.expectRevert();
        _exec(roles, tokenA, abi.encodeCall(IERC20.approve, (address(this), 1)), CALL);
        vm.expectRevert();
        _exec(roles, tokenB, abi.encodeCall(IERC20.approve, (address(this), 1)), CALL);
    }

    /// @notice T11: a contract that merely answers `asset()` (and would pass a self-reported factory check) is
    ///         rejected: neither canonical Morpho factory claims it.
    function test_T11_morphoLookalikeRejected() public {
        (, FundConfig fc,) = _newFund(83);
        MockAssetVault lookalike = new MockAssetVault(USDC);
        bytes32 moduleId = morpho.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(MorphoVaultModule.InvalidInstance.selector, _addr(address(lookalike))));
        fc.addPosition(moduleId, _addr(address(lookalike)));
    }

    /// @notice T12: fundNav survives a declared but unpriced wallet asset. A mock module lists 3CRV (a real
    ///         token the NAV has no feed for); the declaration flags `stale` immediately — at a zero wallet
    ///         balance too, since unclaimed rewards in the token are dropped by the adapter and would otherwise
    ///         be invisible — and holding 1 wei of it still leaves the value unchanged, instead of reverting
    ///         `calculateValue`/`latestPrice` for every reader.
    function test_T12_unregisteredWalletAssetFlagsStale() public {
        (address safe, FundConfig fc,) = _newFund(84);
        NoPositionAdapter noPosition = new NoPositionAdapter();
        MutablePermissionModule mock = new MutablePermissionModule(address(noPosition));
        mock.setTarget(THREE_CRV);
        registry.register(mock);
        _addPosition(fc, mock, bytes32(uint256(1)));
        _addPosition(fc, aave, _addr(USDC));

        deal(USDC, safe, 100e6);
        (int256 navBefore, bool staleBefore) = fc.fundNav(USDC);
        assertTrue(staleBefore, "declared-but-unpriced asset flags stale even at a zero wallet balance");
        assertEq(navBefore, _calcValue(USDC, 100e6));

        deal(THREE_CRV, safe, 1);
        (int256 navAfter, bool staleAfter) = fc.fundNav(USDC);
        assertTrue(staleAfter);
        assertEq(navAfter, navBefore);
    }

    /// @notice The Morpho vault share is a receipt; a Swap over the vault token as its wallet asset must not be
    ///         declared while the vault is, or the same balance would be valued twice.
    function test_T13_receiptOverlap_receiptDeclaredFirst() public {
        (, FundConfig fc,) = _newFund(85);
        _addPosition(fc, morpho, _addr(MORPHO_VAULT));
        (SwapModule swap, bytes32 instance) = _vaultSwap();
        bytes32 swapId = swap.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.ReceiptOverlap.selector, MORPHO_VAULT));
        fc.addPosition(swapId, instance);
    }

    /// @notice Reverse order: the vault cannot be declared while a Swap already lists the vault token as an asset.
    function test_T14_receiptOverlap_assetDeclaredFirst() public {
        (, FundConfig fc,) = _newFund(86);
        (SwapModule swap, bytes32 instance) = _vaultSwap();
        _addPosition(fc, swap, instance);
        bytes32 vaultId = morpho.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.ReceiptOverlap.selector, MORPHO_VAULT));
        fc.addPosition(vaultId, _addr(MORPHO_VAULT));
    }

    /// @dev A Swap over the pair `(MORPHO_VAULT, USDC)` at a mocked pool. `validate` and `permissions` read the
    ///      pool's `token0/token1/fee` and the factory's `getPool`, so both are mocked; the pool needs no code.
    function _vaultSwap() internal returns (SwapModule swap, bytes32 instance) {
        address factory = makeAddr("uniV3Factory");
        address pool = makeAddr("vaultUsdcPool");
        swap = new SwapModule(
            keccak256("uniswap-v3-swap"), makeAddr("swapRouter"), factory, address(new NoPositionAdapter())
        );
        vm.mockCall(pool, abi.encodeWithSignature("token0()"), abi.encode(MORPHO_VAULT));
        vm.mockCall(pool, abi.encodeWithSignature("token1()"), abi.encode(USDC));
        vm.mockCall(pool, abi.encodeWithSignature("fee()"), abi.encode(uint24(3000)));
        vm.mockCall(
            factory,
            abi.encodeWithSignature("getPool(address,address,uint24)", MORPHO_VAULT, USDC, uint24(3000)),
            abi.encode(pool)
        );
        registry.register(swap);
        instance = _addr(pool);
    }

    /// @dev Single-leg USD value through the same NAV calculator fundNav prices with.
    function _calcValue(address asset, uint256 amount) internal view returns (int256 value) {
        address[] memory assets = new address[](1);
        assets[0] = asset;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        (value,) = INAVCalculator(NAV_PROXY).calculateValue(assets, amounts, USDC);
    }

    /// @notice The lean read values only Aave variable debt, so Roles must refuse a stable-rate (mode 1) borrow and
    ///         repay. Aave itself rejects mode 1 on mainnet, so the expected error is Roles' own `ConditionViolation`,
    ///         raised before the call reaches Aave; the mode-2 calls show the leaves still admit variable debt.
    function test_T15_aaveBorrowAndRepayPinnedToVariableRate() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(150);
        deal(WETH, safe, 1 ether);
        _addPosition(fc, aave, _addr(WETH));
        _addPosition(fc, aaveBorrow, _addr(USDC));
        _manager(fc);
        // Resolved once: `_aavePool()` is an external call and must not sit between `expectPartialRevert` and the call.
        address pool = _aavePool();
        _exec(roles, WETH, abi.encodeCall(IERC20.approve, (pool, 1 ether)), CALL);
        _exec(roles, pool, abi.encodeCall(IAavePoolFork.supply, (WETH, 1 ether, safe, 0)), CALL);

        vm.expectPartialRevert(CONDITION_VIOLATION);
        _exec(roles, pool, abi.encodeCall(IAavePoolFork.borrow, (USDC, 100e6, 1, 0, safe)), CALL);
        _exec(roles, pool, abi.encodeCall(IAavePoolFork.borrow, (USDC, 100e6, 2, 0, safe)), CALL);
        assertEq(IERC20(USDC).balanceOf(safe), 100e6, "variable-rate borrow went through");

        _exec(roles, USDC, abi.encodeCall(IERC20.approve, (pool, 100e6)), CALL);
        vm.expectPartialRevert(CONDITION_VIOLATION);
        _exec(roles, pool, abi.encodeWithSignature("repay(address,uint256,uint256,address)", USDC, 1e6, 1, safe), CALL);
        _exec(roles, pool, abi.encodeWithSignature("repay(address,uint256,uint256,address)", USDC, 1e6, 2, safe), CALL);
        assertEq(IERC20(USDC).balanceOf(safe), 99e6, "variable-rate repay went through");
    }

    bytes4 internal constant CONDITION_VIOLATION = bytes4(keccak256("ConditionViolation(uint8,bytes32)"));
}

/// @notice ERC4626-shaped contract that answers `asset()` but is claimed by no canonical Morpho factory.
contract MockAssetVault {
    address public immutable asset;

    constructor(address asset_) {
        asset = asset_;
    }
}

/// @notice Test-only module whose permissions/assets answer can drift after a declaration; FundConfig must
///         unwind the installed set, not the current answer.
contract MutablePermissionModule is IPositionModule {
    address public target;
    address public immutable ADAPTER;

    constructor(address adapter_) {
        ADAPTER = adapter_;
    }

    function setTarget(address t) external {
        target = t;
    }

    function moduleId() external pure returns (bytes32) {
        return keccak256("mutable-mock");
    }

    function validate(bytes32) external view {
        if (target == address(0)) revert("no target");
    }

    function permissions(bytes32) external view returns (PermissionLeaf[] memory leaves) {
        leaves = new PermissionLeaf[](1);
        leaves[0] = PermissionLeaf({
            target: target,
            selector: IERC20.approve.selector,
            conditions: new ConditionFlat[](0),
            options: ExecutionOptions.None
        });
    }

    function accounting(bytes32) external view returns (Accounting memory) {
        return Accounting({
            adapter: ADAPTER, isMeta: false, coordinate: bytes32(0), assetFilter: address(0), legFilter: LegFilter.Both
        });
    }

    function hasHolding(bytes32, address) external pure returns (bool) {
        return false;
    }

    function assets(bytes32) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = target;
    }

    function receipts(bytes32) external pure returns (address[] memory out) {
        out = new address[](0);
    }
    function leanKind() external pure returns (uint8) {
        return 0;
    }
}

contract MockPermissionToken {
    function approve(address, uint256) external pure returns (bool) {
        return true;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

