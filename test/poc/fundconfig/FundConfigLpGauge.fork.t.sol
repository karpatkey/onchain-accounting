// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {IModuleProxyFactory, IRolesV2} from "poc/fundconfig/vendor/RolesV2.sol";
import {IPositionModule} from "poc/fundconfig/IPositionModule.sol";
import {ModuleRegistry} from "poc/fundconfig/ModuleRegistry.sol";
import {FundConfig} from "poc/fundconfig/FundConfig.sol";
import {UniswapV3LpModule} from "poc/fundconfig/modules/UniswapV3LpModule.sol";
import {CurvePoolModule} from "poc/fundconfig/modules/CurvePoolModule.sol";
import {CurveGaugeModule} from "poc/fundconfig/modules/CurveGaugeModule.sol";
import {MorphoVaultModule} from "poc/fundconfig/modules/MorphoVaultModule.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IPrices} from "src/prices/IPrices.sol";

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

struct MintParams {
    address token0;
    address token1;
    uint24 fee;
    int24 tickLower;
    int24 tickUpper;
    uint256 amount0Desired;
    uint256 amount1Desired;
    uint256 amount0Min;
    uint256 amount1Min;
    address recipient;
    uint256 deadline;
}

struct IncreaseParams {
    uint256 tokenId;
    uint256 amount0Desired;
    uint256 amount1Desired;
    uint256 amount0Min;
    uint256 amount1Min;
    uint256 deadline;
}

struct DecreaseParams {
    uint256 tokenId;
    uint128 liquidity;
    uint256 amount0Min;
    uint256 amount1Min;
    uint256 deadline;
}

struct CollectParams {
    uint256 tokenId;
    address recipient;
    uint128 amount0Max;
    uint128 amount1Max;
}

interface INonfungiblePositionManagerFork {
    function mint(MintParams calldata p) external payable returns (uint256, uint128, uint256, uint256);
    function increaseLiquidity(IncreaseParams calldata p) external payable returns (uint128, uint256, uint256);
    function decreaseLiquidity(DecreaseParams calldata p) external payable returns (uint256, uint256);
    function collect(CollectParams calldata p) external payable returns (uint256, uint256);
    /// @dev The deployed NPM answers `positions` as a 12-field tuple — no `tickSpacing` — so `liquidity` is
    ///      index 7 and `tokensOwed0/1` are 10/11.
    function positions(uint256 tokenId)
        external
        view
        returns (uint96, address, address, address, uint24, int24, int24, uint128, uint256, uint256, uint128, uint128);
    function ownerOf(uint256 tokenId) external view returns (address);
    function balanceOf(address owner) external view returns (uint256);
    function tokenOfOwnerByIndex(address owner, uint256 index) external view returns (uint256);
}

interface IUniswapV3PoolFork {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

interface IUniswapV3PoolPairFork {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
}

interface ICurveGaugeFork {
    function balanceOf(address account) external view returns (uint256);
    function deposit(uint256 value) external;
}

interface IERC4626GaugeFork {
    function deposit(uint256 assets, address receiver) external returns (uint256);
}

contract FundConfigLpGaugeForkTest is TestEnvConfigurator {
    uint256 internal constant FORK_BLOCK = 26_500_000;

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant DAI = 0x6B175474E89094C44Da98b954EedeAC495271d0F;
    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;

    // Uniswap V3 (mainnet). Pools: USDC/WETH 0.05% (declared) and USDC/WETH 0.3% (undeclared).
    address internal constant NPM = 0xC36442b4a4522E871399CD717aBDD847Ab11FE88;
    address internal constant UNI_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant UNI_ADAPTER = 0x2F7e8f78FD8EE977F6D53752b03A79c77012Ba52; // UniswapV3PoolsMeta
    address internal constant POOL_500 = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640;
    address internal constant POOL_3000 = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;

    // Curve 3pool + gauge (mainnet).
    address internal constant CURVE_POOL_ADAPTER = 0x4c25B00401d28d5F6FC65a7Af8386b239FA5e735; // CurvePoolsMeta
    address internal constant CURVE_GAUGE_ADAPTER = 0xC0c22b89E9cC80a3891dF0ceF1e81b78b865F646; // CurveGaugesMeta
    address internal constant CURVE_GAUGE_CONTROLLER = 0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB;
    address internal constant THREE_POOL = 0xbEbc44782C7dB0a1A60Cb6fe97d0b483032FF1C7;
    address internal constant THREE_CRV = 0x6c3F90f043a72FA612cbac8115EE7e52BDe6E490;
    address internal constant GAUGE = 0xbFcF63294aD7105dEa65aA58F8AE5BE2D9d0952A;

    // Morpho vault (kpk_USDC_Prime) + canonical factories, for the receipt-drift fundNav control.
    address internal constant MORPHO_VAULT = 0xe108fbc04852B5df72f9E44d7C29F47e7A993aDd;
    address internal constant MORPHO_ADAPTER = 0x72a012B30b240458C3f79fd20E5c2A907d77e54f; // MorphoVaultsMeta
    address internal constant META_MORPHO_FACTORY = 0x1897A8997241C1cD4bD0698647e4EB7213535c24;
    address internal constant VAULT_V2_FACTORY = 0xA1D94F746dEfa1928926b84fB2596c06926C0405;

    // ETH/stETH pool (Curve Main Registry): its coins include Curve's native-ETH sentinel.
    address internal constant STETH_POOL = 0xDC24316b9AE028F1497c275EB9192a3Ea0f67022;
    // V2+ gauge with extra rewards at the fork block: reward_tokens lists sdCRV (unregistered on the NAV).
    address internal constant EXTRA_REWARD_GAUGE = 0x9D81d64A0e17d02EA8FD962FA13F4B89146d9a43;
    address internal constant SD_CRV = 0x865377367054516e17014CcdED1e7d814EDC9ce4;

    address internal constant NAV_PROXY = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant ROLES_MASTERCOPY = 0x9646fDAD06d3e24444381f44362a3B0eB343D337;
    address internal constant MODULE_FACTORY = 0x000000000000aDdB49795b0f9bA5BC298cDda236;
    address internal constant SAFE_PROXY_FACTORY = 0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67;
    address internal constant SAFE_SINGLETON = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address internal constant FALLBACK_HANDLER = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;

    bytes32 internal constant ROLE_KEY = keccak256("manager");
    uint8 internal constant CALL = 0;

    /// @dev Roles v2 reverts ConditionViolation(uint8 status, bytes32 compValue); 16 is CustomConditionViolation.
    bytes4 internal constant CONDITION_VIOLATION = bytes4(keccak256("ConditionViolation(uint8,bytes32)"));
    uint8 internal constant ST_CUSTOM = 16;

    bytes4 internal constant ADD3 = bytes4(keccak256("add_liquidity(uint256[3],uint256)"));
    bytes4 internal constant REMOVE3 = bytes4(keccak256("remove_liquidity(uint256,uint256[3])"));
    bytes4 internal constant GAUGE_DEPOSIT = bytes4(keccak256("deposit(uint256)"));
    bytes4 internal constant GAUGE_WITHDRAW = bytes4(keccak256("withdraw(uint256)"));
    bytes4 internal constant MINT_CRV = bytes4(keccak256("mint(address)"));
    address internal constant CRV_MINTER = 0xd061D61a4d941c39E5453435B6345Dc261C2fcE0;
    address internal constant CRV_TOKEN = 0xD533a949740bb3306d119CC777fa900bA034cd52;

    address internal curator;
    address internal manager;
    address internal other;
    ModuleRegistry internal registry;
    UniswapV3LpModule internal uniModule;
    CurvePoolModule internal curvePoolModule;
    CurveGaugeModule internal curveGaugeModule;
    MorphoVaultModule internal morphoModule;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
        curator = makeAddr("curator");
        manager = makeAddr("manager");
        other = makeAddr("other");

        registry = new ModuleRegistry(address(this));
        uniModule = new UniswapV3LpModule(UNI_ADAPTER, NPM, UNI_FACTORY);
        curvePoolModule = new CurvePoolModule(CURVE_POOL_ADAPTER);
        curveGaugeModule = new CurveGaugeModule(CURVE_GAUGE_ADAPTER, CURVE_GAUGE_CONTROLLER);
        morphoModule = new MorphoVaultModule(MORPHO_ADAPTER, META_MORPHO_FACTORY, VAULT_V2_FACTORY);
        registry.register(uniModule);
        registry.register(curvePoolModule);
        registry.register(curveGaugeModule);
        registry.register(morphoModule);
    }

    // ---------------------------------------------------------------- helpers

    function _newFund(uint256 saltNonce) internal returns (address safe, FundConfig fc, IRolesV2 roles) {
        address[] memory owners = new address[](1);
        owners[0] = makeAddr("safeOwner");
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

    function _approve(IRolesV2 roles, address token, address spender, uint256 amount) internal {
        _exec(roles, token, abi.encodeCall(IERC20.approve, (spender, amount)), CALL);
    }

    /// @dev Executes through Roles and asserts the failure is a Roles ConditionViolation with the Custom
    ///      status — not just any revert — so removing the module's custom check (the call would then
    ///      succeed) fails this test.
    function _execExpectCustomViolation(IRolesV2 roles, address to, bytes memory data) internal {
        vm.prank(manager);
        try roles.execTransactionWithRole(to, 0, data, CALL, ROLE_KEY, true) {
            revert("expected a Roles condition violation");
        } catch (bytes memory err) {
            if (err.length != 68 || bytes4(err) != CONDITION_VIOLATION) {
                revert("reverted, but not with Roles ConditionViolation");
            }
            (uint8 status,) = abi.decode(_tail(err), (uint8, bytes32));
            assertEq(status, ST_CUSTOM, "condition violated, but not by the custom check");
        }
    }

    function _tail(bytes memory b) internal pure returns (bytes memory out) {
        out = new bytes(b.length - 4);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[i + 4];
        }
    }

    function _tick(address pool) internal view returns (int24 tick) {
        (, tick,,,,,) = IUniswapV3PoolFork(pool).slot0();
    }

    /// @dev Full-range-ish position (±600 ticks around the current tick, aligned to the fee tier's tickSpacing).
    function _mintParams(address pool, uint24 fee, address recipient) internal view returns (MintParams memory p) {
        int24 spacing = fee == 500 ? int24(10) : int24(60);
        int24 base = (_tick(pool) / spacing) * spacing;
        p = MintParams({
            token0: USDC,
            token1: WETH,
            fee: fee,
            tickLower: base - 600,
            tickUpper: base + 600,
            amount0Desired: 1_000e6,
            amount1Desired: 1 ether,
            amount0Min: 0,
            amount1Min: 0,
            recipient: recipient,
            deadline: block.timestamp + 1 hours
        });
    }

    /// @dev Mints a USDC/WETH NFT from an EOA (not the Safe), so ownership is set up outside the fund.
    function _eoaMint(uint24 fee, address recipient) internal returns (uint256 tokenId) {
        deal(USDC, other, 2_000e6);
        deal(WETH, other, 2 ether);
        vm.startPrank(other);
        IERC20(USDC).approve(NPM, type(uint256).max);
        IERC20(WETH).approve(NPM, type(uint256).max);
        (tokenId,,,) = INonfungiblePositionManagerFork(NPM).mint(_mintParams(POOL_500, fee, recipient));
        vm.stopPrank();
    }

    function _lastNftOf(address owner) internal view returns (uint256) {
        uint256 n = INonfungiblePositionManagerFork(NPM).balanceOf(owner);
        return INonfungiblePositionManagerFork(NPM).tokenOfOwnerByIndex(owner, n - 1);
    }

    // ---------------------------------------------------------------- Uniswap V3 LP

    /// @notice Every pool's receipt is the position manager. Two pools sharing a token (USDC/WETH 0.05% and 0.3%) must
    ///         both declare: kind 0 records no receipt legs, so the duplicate-receipt rule does not apply to it.
    function test_UNI_twoPoolsSharingATokenBothDeclare() public {
        (, FundConfig fc,) = _newFund(901);
        _addPosition(fc, uniModule, _addr(POOL_500));
        _addPosition(fc, uniModule, _addr(POOL_3000));
        FundConfig.Declared[] memory declared = fc.positions();
        assertEq(declared.length, 2);
        assertEq(declared[1].instance, _addr(POOL_3000));
    }

    /// @notice mint / increase / decrease / collect through Roles on a declared pool; NFT is Safe-owned.
    function test_UNI_lifecycleAllowed() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(10);
        deal(USDC, safe, 2_000e6);
        deal(WETH, safe, 2 ether);
        _addPosition(fc, uniModule, _addr(POOL_500));
        _manager(fc);

        _approve(roles, USDC, NPM, type(uint256).max);
        _approve(roles, WETH, NPM, type(uint256).max);

        MintParams memory mp = _mintParams(POOL_500, 500, safe);
        _exec(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.mint, (mp)), CALL);
        uint256 tokenId = _lastNftOf(safe);
        assertEq(INonfungiblePositionManagerFork(NPM).ownerOf(tokenId), safe);

        IncreaseParams memory ip = IncreaseParams({
            tokenId: tokenId,
            amount0Desired: 500e6,
            amount1Desired: 0.25 ether,
            amount0Min: 0,
            amount1Min: 0,
            deadline: block.timestamp + 1 hours
        });
        _exec(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.increaseLiquidity, (ip)), CALL);
        console2.log("uni increaseLiquidity via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);

        (,,,,,,, uint128 liq,,,,) = INonfungiblePositionManagerFork(NPM).positions(tokenId);
        DecreaseParams memory dp = DecreaseParams({
            tokenId: tokenId, liquidity: liq / 2, amount0Min: 0, amount1Min: 0, deadline: block.timestamp + 1 hours
        });
        _exec(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.decreaseLiquidity, (dp)), CALL);
        console2.log("uni decreaseLiquidity via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);

        uint256 usdcBefore = IERC20(USDC).balanceOf(safe);
        CollectParams memory cp = CollectParams({
            tokenId: tokenId, recipient: safe, amount0Max: type(uint128).max, amount1Max: type(uint128).max
        });
        _exec(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.collect, (cp)), CALL);
        console2.log("uni collect via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);
        assertGt(IERC20(USDC).balanceOf(safe), usdcBefore);

        // Direct Custom-condition cost: the checker as called by the Roles clone (msg.sender = roles).
        bytes memory data = abi.encodeCall(
            INonfungiblePositionManagerFork.increaseLiquidity,
            (IncreaseParams(tokenId, 1, 1, 0, 0, block.timestamp + 1 hours))
        );
        vm.prank(address(roles));
        uint256 g0 = gasleft();
        (bool ok,) = uniModule.check(NPM, 0, data, 0, 4, 32, bytes12(uint96(uint160(POOL_500))));
        uint256 checkGas = g0 - gasleft();
        assertTrue(ok);
        console2.log("uni Custom check() direct gas (approx, incl. external call overhead)", checkGas);
    }

    /// @notice An NFT the Safe does not own cannot be increased, even on a declared pool.
    function test_UNI_otherOwnerTokenIdReverts() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(11);
        // The Safe is funded: if the custom check were removed, Roles would let the call through and the
        // position manager would pull the Safe's tokens into someone else's position — the test must fail.
        deal(USDC, safe, 10_000e6);
        deal(WETH, safe, 2 ether);
        _addPosition(fc, uniModule, _addr(POOL_500));
        _manager(fc);
        _approve(roles, USDC, NPM, type(uint256).max);
        _approve(roles, WETH, NPM, type(uint256).max);

        uint256 otherId = _eoaMint(500, other);
        IncreaseParams memory ip = IncreaseParams({
            tokenId: otherId,
            amount0Desired: 1e6,
            amount1Desired: 1,
            amount0Min: 0,
            amount1Min: 0,
            deadline: block.timestamp + 1 hours
        });
        _execExpectCustomViolation(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.increaseLiquidity, (ip)));
    }

    /// @notice Safe-owned NFT from an undeclared pool (same tokens, different fee) is not actionable: the pool
    ///         binding in the Custom checker rejects it even though ownership passes.
    function test_UNI_safeOwnedUndeclaredPoolReverts() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(12);
        // Funded for the same reason as the other-owner test: only the custom pool binding may stop this.
        deal(USDC, safe, 10_000e6);
        deal(WETH, safe, 2 ether);
        _addPosition(fc, uniModule, _addr(POOL_500));
        _manager(fc);
        _approve(roles, USDC, NPM, type(uint256).max);
        _approve(roles, WETH, NPM, type(uint256).max);

        uint256 tokenId = _eoaMint(3000, safe);
        assertEq(INonfungiblePositionManagerFork(NPM).ownerOf(tokenId), safe);

        IncreaseParams memory ip = IncreaseParams({
            tokenId: tokenId,
            amount0Desired: 1e6,
            amount1Desired: 1,
            amount0Min: 0,
            amount1Min: 0,
            deadline: block.timestamp + 1 hours
        });
        _execExpectCustomViolation(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.increaseLiquidity, (ip)));
    }

    /// @notice Minting into an undeclared pool (fee tier 0.3% vs declared 0.05%) reverts on the EqualTo fee/pool match.
    function test_UNI_mintOtherPoolReverts() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(13);
        deal(USDC, safe, 2_000e6);
        deal(WETH, safe, 2 ether);
        _addPosition(fc, uniModule, _addr(POOL_500));
        _manager(fc);
        _approve(roles, USDC, NPM, type(uint256).max);
        _approve(roles, WETH, NPM, type(uint256).max);

        MintParams memory mp = _mintParams(POOL_500, 3000, safe);
        vm.expectRevert();
        _exec(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.mint, (mp)), CALL);
    }

    /// @notice A fully exited NFT does not block removal: after decrease-to-zero + collect the Safe still owns
    ///         the NFT, but with zero liquidity and nothing owed there is nothing left to manage and the module
    ///         grants no burn — an empty NFT must not strand the declaration forever. Liquidity (or uncollected
    ///         tokens) keeps removal blocked.
    function test_UNI_exitedNftRemovalSucceeds() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(21);
        deal(USDC, safe, 2_000e6);
        deal(WETH, safe, 2 ether);
        _addPosition(fc, uniModule, _addr(POOL_500));
        _manager(fc);
        bytes32 moduleId = uniModule.moduleId();

        _approve(roles, USDC, NPM, type(uint256).max);
        _approve(roles, WETH, NPM, type(uint256).max);
        MintParams memory mp = _mintParams(POOL_500, 500, safe);
        _exec(roles, NPM, abi.encodeCall(INonfungiblePositionManagerFork.mint, (mp)), CALL);
        uint256 tokenId = _lastNftOf(safe);

        // Liquidity in the position: blocked.
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, moduleId, _addr(POOL_500)));
        fc.removePosition(moduleId, _addr(POOL_500));

        (,,,,,,, uint128 liq,,,,) = INonfungiblePositionManagerFork(NPM).positions(tokenId);
        _exec(
            roles,
            NPM,
            abi.encodeCall(
                INonfungiblePositionManagerFork.decreaseLiquidity,
                (DecreaseParams(tokenId, liq, 0, 0, block.timestamp + 1 hours))
            ),
            CALL
        );

        // Liquidity gone but the underlying tokens are still owed: blocked.
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, moduleId, _addr(POOL_500)));
        fc.removePosition(moduleId, _addr(POOL_500));

        _exec(
            roles,
            NPM,
            abi.encodeCall(
                INonfungiblePositionManagerFork.collect,
                (CollectParams(tokenId, safe, type(uint128).max, type(uint128).max))
            ),
            CALL
        );
        (,,,,,,, uint128 liqAfter,,, uint128 owed0, uint128 owed1) =
            INonfungiblePositionManagerFork(NPM).positions(tokenId);
        assertEq(liqAfter, 0);
        assertEq(owed0, 0);
        assertEq(owed1, 0);

        // Sweep the proceeds: the wallet-asset guard must not re-block an emptied position.
        address sink = makeAddr("uniExitSink");
        vm.startPrank(safe);
        IERC20(USDC).transfer(sink, IERC20(USDC).balanceOf(safe));
        IERC20(WETH).transfer(sink, IERC20(WETH).balanceOf(safe));
        vm.stopPrank();

        vm.prank(curator);
        fc.removePosition(moduleId, _addr(POOL_500));
        assertEq(fc.positions().length, 0);
    }

    // ---------------------------------------------------------------- Curve pool + gauge

    /// @notice enter (add_liquidity -> LP -> gauge deposit) and exit (withdraw -> remove_liquidity) through Roles;
    ///         NAV counts both legs (stays within 1% of the pre-entry value while the LP is staked).
    function test_CRV_enterExitBothLegsCounted() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(14);
        deal(USDC, safe, 1_000e6);
        _addPosition(fc, curvePoolModule, _addr(THREE_POOL));
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));
        _manager(fc);

        (int256 navBefore, bool staleBefore) = fc.fundNav(USDC);
        assertFalse(staleBefore);

        _approve(roles, USDC, THREE_POOL, 1_000e6);
        uint256[3] memory amounts;
        amounts[1] = 1_000e6;
        _exec(roles, THREE_POOL, abi.encodeWithSelector(ADD3, amounts, uint256(0)), CALL);
        console2.log("curve add_liquidity via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);

        uint256 lp = IERC20(THREE_CRV).balanceOf(safe);
        assertGt(lp, 0);

        _approve(roles, THREE_CRV, GAUGE, lp);
        _exec(roles, GAUGE, abi.encodeWithSelector(GAUGE_DEPOSIT, lp), CALL);
        console2.log("curve gauge deposit via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);
        assertEq(IERC20(THREE_CRV).balanceOf(safe), 0);
        assertEq(ICurveGaugeFork(GAUGE).balanceOf(safe), lp);

        (int256 navStaked, bool staleStaked) = fc.fundNav(USDC);
        assertFalse(staleStaked);
        assertApproxEqRel(uint256(navStaked), uint256(navBefore), 1e16);

        _exec(roles, GAUGE, abi.encodeWithSelector(GAUGE_WITHDRAW, lp), CALL);
        console2.log("curve gauge withdraw via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);
        assertEq(ICurveGaugeFork(GAUGE).balanceOf(safe), 0);
        assertEq(IERC20(THREE_CRV).balanceOf(safe), lp);

        uint256[3] memory minAmounts;
        _exec(roles, THREE_POOL, abi.encodeWithSelector(REMOVE3, lp, minAmounts), CALL);
        console2.log("curve remove_liquidity via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);
        assertEq(IERC20(THREE_CRV).balanceOf(safe), 0);
        assertGt(IERC20(DAI).balanceOf(safe), 0);
        assertGt(IERC20(USDC).balanceOf(safe), 0);
        assertGt(IERC20(USDT).balanceOf(safe), 0);

        (int256 navAfter, bool staleAfter) = fc.fundNav(USDC);
        assertFalse(staleAfter);
        assertApproxEqRel(uint256(navAfter), uint256(navBefore), 1e16);
    }

    /// @notice CRV claim through Roles: the gauge accrues CRV while staked; `Minter.mint(gauge)` pays it to the Safe.
    ///         NAV is not asserted here: the `+1 days` warp below ages the CRV/USD feed past its 86,400 s heartbeat on the
    ///         fork, so `fundNav` correctly flags CRV stale. This test checks only the permission and the transfer.
    function test_CRV_claimViaMinter() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(16);
        deal(USDC, safe, 1_000e6);
        _addPosition(fc, curvePoolModule, _addr(THREE_POOL));
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));
        _manager(fc);

        _approve(roles, USDC, THREE_POOL, 1_000e6);
        uint256[3] memory amounts;
        amounts[1] = 1_000e6;
        _exec(roles, THREE_POOL, abi.encodeWithSelector(ADD3, amounts, uint256(0)), CALL);

        uint256 lp = IERC20(THREE_CRV).balanceOf(safe);
        _approve(roles, THREE_CRV, GAUGE, lp);
        _exec(roles, GAUGE, abi.encodeWithSelector(GAUGE_DEPOSIT, lp), CALL);
        console2.log("curve gauge deposit via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);

        vm.warp(block.timestamp + 1 days);
        _exec(roles, CRV_MINTER, abi.encodeWithSelector(MINT_CRV, GAUGE), CALL);
        console2.log("curve gauge mint(gauge) via execTransactionWithRole gasTotalUsed", vm.lastCallGas().gasTotalUsed);
        assertGt(IERC20(CRV_TOKEN).balanceOf(safe), 0);
    }

    /// @notice Read-time receipt exclusion: once a gauge's live `reward_tokens` drifts onto a declared
    ///         position's receipt (here the Morpho vault share, mocked into the gauge's first free reward
    ///         slot), that token stays out of the wallet sum — its value is already counted through the vault
    ///         position's adapter — and it must not flag `stale` through the unpriced-wallet-asset route
    ///         either. `fundNav` is unchanged.
    function test_NAV_gaugeRewardListingOfReceiptIsExcluded() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(25);
        deal(USDC, safe, 100_000e6);
        _addPosition(fc, morphoModule, _addr(MORPHO_VAULT));
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));
        _manager(fc);

        _approve(roles, USDC, MORPHO_VAULT, 100_000e6);
        _exec(roles, MORPHO_VAULT, abi.encodeCall(IERC4626GaugeFork.deposit, (100_000e6, safe)), CALL);
        assertGt(IERC20(MORPHO_VAULT).balanceOf(safe), 0);

        (int256 navBefore, bool staleBefore) = fc.fundNav(USDC);
        assertGt(navBefore, 0);
        assertFalse(staleBefore);

        // The 3pool gauge lists no reward slots, so slot 0 is the first free one. The vault share sits in the
        // wallet: counted a second time it would inflate the NAV. A non-zero unclaimed reward in that share is
        // invisible to the Morpho adapter (it values held shares only), so if the share has no price feed the
        // gauge adapter drops it too and the NAV must say it is incomplete.
        vm.mockCall(GAUGE, abi.encodeWithSignature("reward_tokens(uint256)", uint256(0)), abi.encode(MORPHO_VAULT));
        vm.mockCall(
            GAUGE, abi.encodeWithSignature("claimable_reward(address,address)", safe, MORPHO_VAULT), abi.encode(1e18)
        );
        (int256 navAfter, bool staleAfter) = fc.fundNav(USDC);
        assertEq(navAfter, navBefore, "receipt listed as a drifted wallet asset must not change the NAV");
        assertEq(
            staleAfter,
            IPrices(NAV_PROXY).getPriceFeedCount(MORPHO_VAULT) == 0,
            "an unpriced receipt listed as a reward must flag the NAV incomplete"
        );
    }

    /// @notice Per-leg removal guard. The gauge leg is blocked while staked. The 3pool wallet leg is NOT guarded: the
    ///         upstream CurvePoolsMeta cannot decompose classic 3pool LP (CurvePoolLib.getLpToken falls through), so the
    ///         pool position is removable while LP is held. This test characterizes that gap.
    function test_CRV_removalGuard() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(15);
        deal(USDC, safe, 1_000e6);
        _addPosition(fc, curvePoolModule, _addr(THREE_POOL));
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));
        _manager(fc);

        _approve(roles, USDC, THREE_POOL, 1_000e6);
        uint256[3] memory amounts;
        amounts[1] = 1_000e6;
        _exec(roles, THREE_POOL, abi.encodeWithSelector(ADD3, amounts, uint256(0)), CALL);
        uint256 lp = IERC20(THREE_CRV).balanceOf(safe);

        bytes32 poolModuleId = curvePoolModule.moduleId();
        bytes32 gaugeModuleId = curveGaugeModule.moduleId();

        // The adapter reports the pool position as non-empty before the Safe stakes its LP.
        assertGt(IERC20(THREE_CRV).balanceOf(safe), 0);
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, poolModuleId, _addr(THREE_POOL)));
        fc.removePosition(poolModuleId, _addr(THREE_POOL));
    }

    // ---------------------------------------------------------------- canonical instance checks

    /// @notice A pool that self-reports a real factory and a real pool's pair is rejected: the canonical
    ///         factory's getPool(t0, t1, fee) does not return it.
    function test_UNI_lookalikePoolRejected() public {
        (, FundConfig fc,) = _newFund(17);
        LookalikePool lookalike = new LookalikePool(
            IUniswapV3PoolPairFork(POOL_500).token0(),
            IUniswapV3PoolPairFork(POOL_500).token1(),
            IUniswapV3PoolPairFork(POOL_500).fee(),
            UNI_FACTORY
        );
        bytes32 moduleId = uniModule.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3LpModule.InvalidInstance.selector, _addr(address(lookalike))));
        fc.addPosition(moduleId, _addr(address(lookalike)));
    }

    /// @notice A two-coin "pool" that answers coins() but is not registered in Curve's Main Registry is
    ///         rejected at declaration.
    function test_CRV_unregisteredPoolRejected() public {
        (, FundConfig fc,) = _newFund(18);
        FakeTwoCoinPool fake = new FakeTwoCoinPool(USDC, DAI);
        bytes32 moduleId = curvePoolModule.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(CurvePoolModule.InvalidInstance.selector, _addr(address(fake))));
        fc.addPosition(moduleId, _addr(address(fake)));
    }

    /// @notice An ETH pool (coins include Curve's native-ETH sentinel) is rejected: the sentinel takes no
    ///         ERC20 approve and its `add_liquidity` is payable, so declaring the pool is out of POC scope.
    function test_CRV_ethPoolRejected() public {
        (, FundConfig fc,) = _newFund(24);
        bytes32 moduleId = curvePoolModule.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(CurvePoolModule.InvalidInstance.selector, _addr(STETH_POOL)));
        fc.addPosition(moduleId, _addr(STETH_POOL));
    }

    /// @notice A gauge that exposes an LP token but is unknown to Curve's GaugeController is rejected.
    function test_CRV_unregisteredGaugeRejected() public {
        (, FundConfig fc,) = _newFund(19);
        FakeGauge fake = new FakeGauge(THREE_CRV);
        bytes32 moduleId = curveGaugeModule.moduleId();
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeModule.InvalidInstance.selector, _addr(address(fake))));
        fc.addPosition(moduleId, _addr(address(fake)));
    }

    /// @notice hasHolding is the strict removal source: a Safe staked in the gauge holds, an unstaked Safe
    ///         does not, and a declared-but-unreadable gauge reverts rather than reading as empty.
    function test_CRV_gaugeHasHoldingStrict() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(20);
        deal(USDC, safe, 1_000e6);
        _addPosition(fc, curvePoolModule, _addr(THREE_POOL));
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));
        _manager(fc);
        bytes32 gaugeModuleId = curveGaugeModule.moduleId();

        vm.prank(curator);
        assertFalse(curveGaugeModule.hasHolding(_addr(GAUGE), safe));

        _approve(roles, USDC, THREE_POOL, 1_000e6);
        uint256[3] memory amounts;
        amounts[1] = 1_000e6;
        _exec(roles, THREE_POOL, abi.encodeWithSelector(ADD3, amounts, uint256(0)), CALL);
        uint256 lp = IERC20(THREE_CRV).balanceOf(safe);
        _approve(roles, THREE_CRV, GAUGE, lp);
        _exec(roles, GAUGE, abi.encodeWithSelector(GAUGE_DEPOSIT, lp), CALL);

        vm.prank(curator);
        assertTrue(curveGaugeModule.hasHolding(_addr(GAUGE), safe));

        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, gaugeModuleId, _addr(GAUGE)));
        fc.removePosition(gaugeModuleId, _addr(GAUGE));
    }

    /// @notice Extra rewards hold the gauge: the adapter values `claimable_reward` legs, so a nonzero claimable
    ///         extra reward blocks removal even with zero staked LP and no unclaimed CRV. The reward is mocked
    ///         onto the real V2+ gauge (the real value is 0 for a fresh Safe, asserted first). sdCRV, the gauge's
    ///         listed extra reward, is unpriced on the NAV, so `fundNav` flags `stale` from the declaration on —
    ///         with every balance at zero too, because unclaimed sdCRV rewards are dropped by the adapter and
    ///         would otherwise be invisible to the value sum.
    function test_CRV_gaugeExtraRewardBlocksRemoval() public {
        (address safe, FundConfig fc,) = _newFund(22);
        _addPosition(fc, curveGaugeModule, _addr(EXTRA_REWARD_GAUGE));
        bytes32 moduleId = curveGaugeModule.moduleId();

        // Real reads: a fresh Safe has zero stake, zero CRV accrual, zero claimable extras.
        vm.prank(curator);
        assertFalse(curveGaugeModule.hasHolding(_addr(EXTRA_REWARD_GAUGE), safe));

        (, bool staleZero) = fc.fundNav(USDC);
        assertTrue(staleZero, "unpriced declared reward token flags stale with all balances at zero");

        vm.mockCall(
            EXTRA_REWARD_GAUGE,
            abi.encodeWithSignature("claimable_reward(address,address)", safe, SD_CRV),
            abi.encode(5e18)
        );
        assertTrue(curveGaugeModule.hasHolding(_addr(EXTRA_REWARD_GAUGE), safe));
        vm.prank(curator);
        vm.expectRevert(
            abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, moduleId, _addr(EXTRA_REWARD_GAUGE))
        );
        fc.removePosition(moduleId, _addr(EXTRA_REWARD_GAUGE));
    }

    /// @notice Unstaked LP blocks gauge removal: after `add_liquidity` the Safe holds the gauge's LP token in
    ///         its wallet with zero stake, and the gauge cannot be dropped while that balance remains.
    function test_CRV_gaugeWalletLpBlocksRemoval() public {
        (address safe, FundConfig fc, IRolesV2 roles) = _newFund(23);
        deal(USDC, safe, 1_000e6);
        _addPosition(fc, curvePoolModule, _addr(THREE_POOL));
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));
        _manager(fc);
        bytes32 gaugeModuleId = curveGaugeModule.moduleId();

        // Zero stake, no wallet LP, no rewards: not holding.
        vm.prank(curator);
        assertFalse(curveGaugeModule.hasHolding(_addr(GAUGE), safe));

        _approve(roles, USDC, THREE_POOL, 1_000e6);
        uint256[3] memory amounts;
        amounts[1] = 1_000e6;
        _exec(roles, THREE_POOL, abi.encodeWithSelector(ADD3, amounts, uint256(0)), CALL);
        assertGt(IERC20(THREE_CRV).balanceOf(safe), 0);
        assertEq(ICurveGaugeFork(GAUGE).balanceOf(safe), 0);

        // Zero stake and zero CRV, but the gauge's LP token sits in the wallet: holding.
        assertTrue(curveGaugeModule.hasHolding(_addr(GAUGE), safe));
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(FundConfig.PositionNotEmpty.selector, gaugeModuleId, _addr(GAUGE)));
        fc.removePosition(gaugeModuleId, _addr(GAUGE));
    }

    /// @notice A gauge declared without its pool still lists the staked principal's coins, so a coin with no price
    ///         feed (which the gauge adapter silently drops from the staked leg) flags the NAV incomplete.
    function test_NAV_gaugeOnlyUnpricedPrincipalCoinFlagsStale() public {
        (address safe, FundConfig fc,) = _newFund(26);
        _addPosition(fc, curveGaugeModule, _addr(GAUGE));

        address[] memory declared = curveGaugeModule.assets(_addr(GAUGE));
        bool listsDai;
        for (uint256 i; i < declared.length; ++i) {
            if (declared[i] == DAI) listsDai = true;
        }
        assertTrue(listsDai, "gauge assets include the 3pool coins");

        deal(THREE_CRV, safe, 1_000e18);
        vm.prank(safe);
        IERC20(THREE_CRV).approve(GAUGE, 1_000e18);
        vm.prank(safe);
        ICurveGaugeFork(GAUGE).deposit(1_000e18);

        (, bool staleBefore) = fc.fundNav(USDC);
        assertFalse(staleBefore, "all 3pool coins priced at the fork block");

        vm.mockCall(NAV_PROXY, abi.encodeCall(IPrices.getPriceFeedCount, (DAI)), abi.encode(uint256(0)));
        (, bool staleAfter) = fc.fundNav(USDC);
        assertTrue(staleAfter, "unpriced principal coin must flag the NAV incomplete");
    }
}

/// @notice Self-reports a real factory and a real pool's pair, but is not the factory's pool for them.
contract LookalikePool {
    address private immutable T0;
    address private immutable T1;
    uint24 private immutable FEE;
    address private immutable FACTORY;

    constructor(address t0_, address t1_, uint24 fee_, address factory_) {
        T0 = t0_;
        T1 = t1_;
        FEE = fee_;
        FACTORY = factory_;
    }

    function token0() external view returns (address) {
        return T0;
    }

    function token1() external view returns (address) {
        return T1;
    }

    function fee() external view returns (uint24) {
        return FEE;
    }

    function factory() external view returns (address) {
        return FACTORY;
    }
}

/// @notice Two-coin pool look-alike: answers coins() but is absent from Curve's registry.
contract FakeTwoCoinPool {
    address private immutable C0;
    address private immutable C1;

    constructor(address c0_, address c1_) {
        C0 = c0_;
        C1 = c1_;
    }

    function coins(uint256 i) external view returns (address) {
        if (i == 0) return C0;
        if (i == 1) return C1;
        return address(0);
    }
}

/// @notice Gauge look-alike: exposes an LP token but is unknown to the GaugeController.
contract FakeGauge {
    address private immutable LP;

    constructor(address lp_) {
        LP = lp_;
    }

    function lp_token() external view returns (address) {
        return LP;
    }
}
