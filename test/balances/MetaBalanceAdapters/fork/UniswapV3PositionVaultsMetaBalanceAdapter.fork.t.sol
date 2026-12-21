// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {
    UniswapV3PositionVaultsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/UniswapV3PositionVaultsMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @dev The UniswapV3PositionVault surface the tests drive (karpatkey/amm-vaults `src/IUniswapV3PositionVault.sol`).
interface IPositionVault {
    function INVESTOR() external view returns (bytes32);
    function name() external view returns (string memory);
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function grantRole(bytes32 role, address account) external;
    function revokeRole(bytes32 role, address account) external;
    function activeTokenId() external view returns (uint256);
    function rangedOrderId() external view returns (uint256 tokenId, bool zeroForOne);
    function createPosition(
        uint256 priceLower,
        uint256 priceUpper,
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint16 maxSlippageBps,
        uint256 deadline,
        uint256 referenceBalance0,
        uint256 referenceBalance1,
        uint128 minLiquidity
    ) external returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    function createRangedOrder(
        int24 tickLower,
        bool zeroForOne,
        uint256 amount,
        uint16 maxSlippageBps,
        uint256 deadline,
        uint256 referenceBalance
    ) external returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    function redeem(uint256 shares, uint16 maxSlippageBps, uint256 deadline)
        external
        returns (uint256 amount0, uint256 amount1);
}

/// @dev UniswapV3PositionVaultLens: only the price helpers, to size a range around spot in the vault's own units.
interface IPositionVaultLens {
    function sqrtPriceX96ToPrice(address vault, uint160 sqrtPriceX96) external view returns (uint256);
    function rangedOrderTicks(address vault) external view returns (int24 sellTickLower, int24 buyTickLower);
}

interface ISlot0 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
}

interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @dev The NonfungiblePositionManager calls the shared-range test makes as an outside LP.
interface INonfungiblePositionManagerLike {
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

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
    function collect(CollectParams calldata params) external payable returns (uint256 amount0, uint256 amount1);
    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
}

interface INAVGov {
    function addMetaBalanceAdapter(address adapter, bytes32[] calldata instances) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @dev Shared assertions: the legs against what `redeem` actually pays, and the NAV read.
abstract contract VaultAdapterForkBase is TestEnvConfigurator {
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    bytes32 internal constant MANAGER = keccak256("MANAGER");

    UniswapV3PositionVaultsMetaBalanceAdapter internal adapter;

    function _instance(address vault) internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(vault)));
    }

    function _legs(address vault, address account) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositionsForInstances(account, _instance(vault), address(0));
    }

    /// @dev Sums the legs per token and checks each leg's identity on the way.
    function _sumLegs(INAVCalculator.PositionBalance[] memory legs, address vault, address token0, address token1)
        internal
        view
        returns (uint256 supplied0, uint256 supplied1, uint256 fees0, uint256 fees1)
    {
        for (uint256 i; i < legs.length; ++i) {
            INAVCalculator.PositionBalance memory l = legs[i];
            assertEq(l.balanceAdapter, address(adapter), "balanceAdapter");
            assertEq(l.protocolBrand, ProtocolIds.KPK, "brand");
            assertEq(l.protocolId, ProtocolIds.KPK_AMM_VAULTS, "protocolId");
            assertEq(l.protocolSubId, ProtocolIds.KPK_UNISWAP_V3_POSITION_VAULTS, "protocolSubId");
            assertEq(l.positionId, abi.encode(vault), "positionId");
            assertFalse(l.isDebt, "isDebt");
            assertFalse(l.isLocked, "isLocked");
            assertGt(l.amount, 0, "zero legs are dropped");
            bool isToken0 = l.balanceAsset.asset == token0;
            assertTrue(isToken0 || l.balanceAsset.asset == token1, "leg asset is a pool token");
            if (l.positionKind == PositionKind.Supplied) {
                if (isToken0) supplied0 += l.amount;
                else supplied1 += l.amount;
            } else {
                assertEq(uint8(l.positionKind), uint8(PositionKind.Fees), "only Supplied and Fees legs");
                if (isToken0) fees0 += l.amount;
                else fees1 += l.amount;
            }
        }
    }

    /// @dev Reports `holder`'s legs, then redeems all its shares and checks the payout against them: never below,
    ///      and at most 1 wei above per token (the payout floors idle+fees once; the legs floor them separately).
    function _assertLegsMatchRedeem(address vault, address holder, address token0, address token1)
        internal
        returns (uint256 fees0, uint256 fees1)
    {
        uint256 supplied0;
        uint256 supplied1;
        (supplied0, supplied1, fees0, fees1) = _sumLegs(_legs(vault, holder), vault, token0, token1);

        uint256 shares = IPositionVault(vault).balanceOf(holder);
        vm.prank(holder);
        (uint256 paid0, uint256 paid1) = IPositionVault(vault).redeem(shares, 10_000, block.timestamp);

        emit log_named_uint("reported token0", supplied0 + fees0);
        emit log_named_uint("redeemed token0", paid0);
        emit log_named_uint("reported token1", supplied1 + fees1);
        emit log_named_uint("redeemed token1", paid1);
        assertLe(supplied0 + fees0, paid0, "token0: never above the redeem payout");
        assertLe(paid0 - (supplied0 + fees0), 1, "token0: at most 1 wei below the redeem payout");
        assertLe(supplied1 + fees1, paid1, "token1: never above the redeem payout");
        assertLe(paid1 - (supplied1 + fees1), 1, "token1: at most 1 wei below the redeem payout");
        assertEq(_legs(vault, holder).length, 0, "a fully redeemed holder reports nothing");
    }

    /// @dev `getAccountNav(account, USD).value`, read from the raw return so it does not depend on the live
    ///      implementation's struct tail.
    function _navUsd(address account) internal view returns (int256 v) {
        (bool ok, bytes memory ret) =
            NAV.staticcall(abi.encodeWithSignature("getAccountNav(address,address)", account, address(0)));
        require(ok, "getAccountNav reverted");
        assembly {
            v := mload(add(ret, 0x40))
        }
    }

    /// @dev USD value (NAV_DECIMALS = 8) of the legs at the NAV's own `latestPrice`.
    function _legsUsd(INAVCalculator.PositionBalance[] memory legs) internal view returns (uint256 usd) {
        for (uint256 i; i < legs.length; ++i) {
            (bool ok, bytes memory ret) =
                NAV.staticcall(abi.encodeWithSignature("latestPrice(address)", legs[i].balanceAsset.asset));
            require(ok, "latestPrice reverted");
            (int256 price, uint8 priceDecimals) = abi.decode(ret, (int256, uint8));
            usd += legs[i].amount * uint256(price) / 10 ** (legs[i].balanceAsset.decimals + priceDecimals - 8);
        }
    }
}

/// @notice Robinhood Chain (4663): the live WETH/USDG 0.01% vault, which holds a real position with real fees. Checks
///         the legs against an actual redemption by the real holder, and the NAV once the adapter is registered.
contract UniswapV3PositionVaultsMetaRobinhoodForkTest is VaultAdapterForkBase {
    uint256 internal constant FORK_BLOCK = 143_355_000;

    address internal constant NPM = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73; // token0
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // token1
    address internal constant VAULT_100 = 0x4019362Bf5cf0f6F480C1Ba8Da6ce1A62A89F984;
    address internal constant VAULT_500 = 0xbE824E6f4c5058a9B934f6EFbC79feb919045783;
    address internal constant VAULT_3000 = 0x7CFf9c855A2cEED2cCF4bD722B6CDc4AB6EF2f32;
    address internal constant VAULT_10000 = 0xbEe663555820d2770DA6a1604C518903C09a8d7D;
    /// @dev Holds ~99.7% of VAULT_100's shares (minted at blocks 127,453,469 and 130,636,805).
    address internal constant HOLDER = 0x51696E3250E11751Ea50E8b66D056cf578a57bFA;
    /// @dev The Robinhood NAV's admin and MANAGER (2-of-5 Safe; no timelock on 4663).
    address internal constant ROBINHOOD_SAFE = 0x2F0d561B9a8CD981e6E73069592BDeA4e48A8bec;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("robinhood-mainnet"), FORK_BLOCK);
        adapter = new UniswapV3PositionVaultsMetaBalanceAdapter(NPM, NAV);
        assertGt(IPositionVault(VAULT_100).activeTokenId(), 0, "fixture: VAULT_100 holds a position");
        assertGt(IPositionVault(VAULT_100).balanceOf(HOLDER), 0, "fixture: HOLDER holds shares");
    }

    function _allVaults() internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](4);
        ins[0] = bytes32(uint256(uint160(VAULT_100)));
        ins[1] = bytes32(uint256(uint160(VAULT_500)));
        ins[2] = bytes32(uint256(uint160(VAULT_3000)));
        ins[3] = bytes32(uint256(uint160(VAULT_10000)));
    }

    function test_fork_liveHolder_legsMatchTheRedeemPayout() public {
        (uint256 fees0, uint256 fees1) = _assertLegsMatchRedeem(VAULT_100, HOLDER, WETH, USDG);
        assertGt(fees0 + fees1, 0, "the live position has uncollected fees at this block");
    }

    function test_fork_fourVaults_onlyTheFundedOneReports() public {
        INAVCalculator.PositionBalance[] memory legs =
            adapter.getAdapterPositionsForInstances(HOLDER, _allVaults(), address(0));
        assertGt(legs.length, 0);
        for (uint256 i; i < legs.length; ++i) {
            assertEq(legs[i].positionId, abi.encode(VAULT_100), "only VAULT_100 is funded");
        }
        assertEq(adapter.getAdapterPositionsForInstances(makeAddr("nobody"), _allVaults(), address(0)).length, 0);

        address[] memory assets = adapter.underlyingAssetsSupportedForInstances(_allVaults());
        assertEq(assets.length, 8);
        for (uint256 i; i < assets.length; i += 2) {
            assertEq(assets[i], WETH);
            assertEq(assets[i + 1], USDG);
        }
    }

    function test_fork_assetFilter_keepsOneToken() public view {
        INAVCalculator.PositionBalance[] memory legs =
            adapter.getAdapterPositionsForInstances(HOLDER, _instance(VAULT_100), USDG);
        assertGt(legs.length, 0);
        for (uint256 i; i < legs.length; ++i) {
            assertEq(legs[i].balanceAsset.asset, USDG);
        }
    }

    function test_fork_labelsAndName() public view {
        string[] memory labels = adapter.positionLabels(abi.encode(VAULT_100));
        assertEq(labels.length, 2);
        assertEq(labels[0], "Vault");
        assertEq(labels[1], IPositionVault(VAULT_100).name());
        assertEq(labels[1], "KPK WETH/USDG 0.01% Position Vault");
        assertEq(adapter.protocolName(), "kpk AMM Vaults");
    }

    /// @notice What the Robinhood Safe batch would do: register the adapter with the four vaults. The holder's NAV
    ///         rises by exactly the legs' value at the NAV's own prices.
    function test_fork_liveNav_registrationAddsTheLegsValue() public {
        assertTrue(INAVGov(NAV).hasRole(MANAGER, ROBINHOOD_SAFE), "MANAGER holder rotated - update ROBINHOOD_SAFE");
        INAVCalculator.PositionBalance[] memory legs = _legs(VAULT_100, HOLDER);
        uint256 expected = _legsUsd(legs);
        int256 before = _navUsd(HOLDER);

        vm.prank(ROBINHOOD_SAFE);
        INAVGov(NAV).addMetaBalanceAdapter(address(adapter), _allVaults());

        int256 delta = _navUsd(HOLDER) - before;
        emit log_named_decimal_uint("vault value (USD)", expected, 8);
        assertGt(expected, 0);
        assertApproxEqRel(uint256(delta), expected, 1e12, "NAV delta == legs at NAV prices (1e-6)");
    }
}

/// @notice Ethereum: the four live USDC/WETH vaults are empty, so the test opens a position and a ranged order as
///         the real curator Safe, hands a third of the shares to a second investor, runs swaps through the pool so
///         both NFTs earn fees, and checks that investor's legs against its actual redemption.
contract UniswapV3PositionVaultsMetaMainnetForkTest is VaultAdapterForkBase {
    uint256 internal constant FORK_BLOCK = 26_679_000;

    address internal constant NPM = 0xC36442b4a4522E871399CD717aBDD847Ab11FE88;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48; // token0
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // token1
    /// @dev USDC/WETH 0.3% vault and its pool.
    address internal constant VAULT = 0x1dad4DDf302d77e1937F4f93ecB23f732699d33D;
    address internal constant POOL = 0x8ad599c3A0ff1De082011EFDDc58f1908eb6e6D8;
    uint24 internal constant FEE = 3000;
    address internal constant LENS = 0x415e9a0183A8acD2D7E0E10c5326dF84220A7600;
    /// @dev Holds DEFAULT_ADMIN_ROLE, CURATOR and INVESTOR on all four vaults.
    address internal constant CURATOR_SAFE = 0x22d058a5CED2c31b9a36d14b83Af0daB7ce258d7;
    address internal constant SWAP_ROUTER = 0xE592427A0AEce92De3Edee1F18E0157C05861564;

    address internal investor;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
        adapter = new UniswapV3PositionVaultsMetaBalanceAdapter(NPM, NAV);
        assertEq(IPositionVault(VAULT).totalSupply(), 0, "fixture: the vault is still empty at this block");
        investor = makeAddr("investor");
    }

    /// @dev Opens a position and a ranged order as the curator, who receives every share; with `withInvestor`, a
    ///      third of them then go to `investor`.
    function _openPositionAndOrder(bool withInvestor) internal {
        deal(USDC, VAULT, 400_000e6);
        deal(WETH, VAULT, 100 ether);

        (uint160 sqrtPriceX96,,,,,,) = ISlot0(POOL).slot0();
        uint256 price = IPositionVaultLens(LENS).sqrtPriceX96ToPrice(VAULT, sqrtPriceX96);
        vm.startPrank(CURATOR_SAFE);
        IPositionVault(VAULT)
            .createPosition(
                price * 80 / 100, price * 120 / 100, 300_000e6, 100 ether, 200, block.timestamp, 400_000e6, 100 ether, 0
            );
        // A sell of the remaining USDC from the band just above spot: a second NFT on the same pool.
        (int24 sellTickLower,) = IPositionVaultLens(LENS).rangedOrderTicks(VAULT);
        uint256 usdcLeft = IERC20(USDC).balanceOf(VAULT);
        IPositionVault(VAULT).createRangedOrder(sellTickLower, true, usdcLeft / 2, 200, block.timestamp, usdcLeft);

        if (withInvestor) {
            IPositionVault(VAULT).grantRole(IPositionVault(VAULT).INVESTOR(), investor);
            IPositionVault(VAULT).transfer(investor, IPositionVault(VAULT).totalSupply() / 3);
        }
        vm.stopPrank();
    }

    function _swap(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256 out) {
        address trader = makeAddr("trader");
        deal(tokenIn, trader, amountIn);
        vm.startPrank(trader);
        IERC20(tokenIn).approve(SWAP_ROUTER, amountIn);
        out = ISwapRouter(SWAP_ROUTER)
            .exactInputSingle(
                ISwapRouter.ExactInputSingleParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                fee: FEE,
                recipient: trader,
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
            );
        vm.stopPrank();
    }

    function test_fork_partialHolder_legsMatchTheRedeemPayout() public {
        _openPositionAndOrder(true);
        (uint256 orderId,) = IPositionVault(VAULT).rangedOrderId();
        assertGt(orderId, 0, "ranged order open");

        // Round trips through the pool, so the position (in range) earns fees in both tokens.
        for (uint256 i; i < 3; ++i) {
            uint256 usdcOut = _swap(WETH, USDC, 300 ether);
            _swap(USDC, WETH, usdcOut);
        }

        (uint256 fees0, uint256 fees1) = _assertLegsMatchRedeem(VAULT, investor, USDC, WETH);
        assertGt(fees0, 0, "USDC fees reported");
        assertGt(fees1, 0, "WETH fees reported");
    }

    /// @notice shares == supply: the redeem withdraws every unit of both NFTs' liquidity.
    function test_fork_soleHolder_legsMatchTheRedeemPayout() public {
        _openPositionAndOrder(false);
        _swap(WETH, USDC, 200 ether);
        assertEq(IPositionVault(VAULT).balanceOf(CURATOR_SAFE), IPositionVault(VAULT).totalSupply(), "sole holder");
        _assertLegsMatchRedeem(VAULT, CURATOR_SAFE, USDC, WETH);
    }

    /// @notice An outside LP's NFT on the vault position's own tick range shares its pool-level position, and the
    ///         LP's collects between swaps update that position on touches the vault's NFT never sees. The legs
    ///         still match the payout, so the cap's pool read (key, held fees, accrual over the pool position's own
    ///         liquidity) holds against a real pool. Whether the cap binds at this block is not asserted; the unit
    ///         tests `test_fees_*` pin that with exact figures.
    function test_fork_sharedTickRange_legsMatchTheRedeemPayout() public {
        _openPositionAndOrder(true);
        INonfungiblePositionManagerLike npm = INonfungiblePositionManagerLike(NPM);
        (,,,,, int24 tickLower, int24 tickUpper,,,,,) = npm.positions(IPositionVault(VAULT).activeTokenId());

        address lp = makeAddr("lp");
        deal(USDC, lp, 100_000e6);
        deal(WETH, lp, 30 ether);
        vm.startPrank(lp);
        IERC20(USDC).approve(NPM, type(uint256).max);
        IERC20(WETH).approve(NPM, type(uint256).max);
        (uint256 lpTokenId,,,) = npm.mint(
            INonfungiblePositionManagerLike.MintParams({
                token0: USDC,
                token1: WETH,
                fee: FEE,
                tickLower: tickLower,
                tickUpper: tickUpper,
                amount0Desired: 100_000e6,
                amount1Desired: 30 ether,
                amount0Min: 0,
                amount1Min: 0,
                recipient: lp,
                deadline: block.timestamp
            })
        );
        vm.stopPrank();

        INonfungiblePositionManagerLike.CollectParams memory lpCollect = INonfungiblePositionManagerLike.CollectParams({
            tokenId: lpTokenId, recipient: lp, amount0Max: type(uint128).max, amount1Max: type(uint128).max
        });
        for (uint256 i; i < 4; ++i) {
            uint256 usdcOut = _swap(WETH, USDC, 150 ether);
            _swap(USDC, WETH, usdcOut);
            vm.prank(lp);
            npm.collect(lpCollect);
        }

        (uint256 fees0, uint256 fees1) = _assertLegsMatchRedeem(VAULT, investor, USDC, WETH);
        assertGt(fees0, 0, "USDC fees reported");
        assertGt(fees1, 0, "WETH fees reported");
    }

    /// @notice Revoking INVESTOR leaves the holder unable to redeem: the same amounts are reported, locked.
    function test_fork_revokedInvestor_legsLocked() public {
        _openPositionAndOrder(true);
        INAVCalculator.PositionBalance[] memory open = _legs(VAULT, investor);
        assertGt(open.length, 0);

        bytes32 investorRole = IPositionVault(VAULT).INVESTOR();
        vm.prank(CURATOR_SAFE);
        IPositionVault(VAULT).revokeRole(investorRole, investor);
        INAVCalculator.PositionBalance[] memory locked = _legs(VAULT, investor);
        assertEq(locked.length, open.length);
        for (uint256 i; i < locked.length; ++i) {
            assertTrue(locked[i].isLocked, "locked");
            assertEq(locked[i].amount, open[i].amount, "same amount");
        }

        uint256 shares = IPositionVault(VAULT).balanceOf(investor);
        vm.prank(investor);
        vm.expectRevert(abi.encodeWithSignature("NotInvestor(address)", investor));
        IPositionVault(VAULT).redeem(shares, 10_000, block.timestamp);
    }

    function test_fork_emptyVaultsAndOutsiders_reportNothing() public {
        assertEq(_legs(VAULT, CURATOR_SAFE).length, 0, "empty vault");
        _openPositionAndOrder(true);
        assertEq(_legs(VAULT, makeAddr("outsider")).length, 0, "outsider holds no shares");
        assertGt(_legs(VAULT, investor).length, 0, "investor holds shares");
    }
}
