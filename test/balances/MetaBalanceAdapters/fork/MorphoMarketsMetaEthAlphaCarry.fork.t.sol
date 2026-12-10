// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";

interface IMorphoBlueCarry {
    struct MarketParams {
        address loanToken;
        address collateralToken;
        address oracle;
        address irm;
        uint256 lltv;
    }

    function idToMarketParams(bytes32 id) external view returns (MarketParams memory);
    function supplyCollateral(MarketParams calldata mp, uint256 assets, address onBehalf, bytes calldata data) external;
    function borrow(MarketParams calldata mp, uint256 assets, uint256 shares, address onBehalf, address receiver)
        external
        returns (uint256, uint256);
}

interface INavCarry {
    function addMetaInstances(address adapter, bytes32[] calldata instances) external;
    function getMetaInstances(address adapter) external view returns (bytes32[] memory);
    function isAssetRegistered(address asset) external view returns (bool);
    function hasRole(bytes32 role, address account) external view returns (bool);
}

interface IMetaInstancesReader {
    function getAdapterPositionsForInstances(address account, bytes32[] calldata instances, address assetFilter)
        external
        view
        returns (INAVCalculator.PositionBalance[] memory);
}

/// @notice Mainnet fork: the two Morpho Blue markets ETH Alpha Fund V2's carry trade manager may borrow on
///         (wstETH/USDC 86% and weETH/USDC 86%), added to the LIVE MorphoMarketsMeta instance set through the
///         timelock. Asserts the configured ids are the markets they claim to be, that a real borrow is reported
///         as collateral plus a USDC debt leg, and that the borrower's NAV stays flat across the borrow once
///         registered, while before registration the same borrow inflates NAV by the borrowed USDC.
contract MorphoMarketsMetaEthAlphaCarryForkTest is BalanceAdapterTestBase {
    uint256 internal constant FORK_BLOCK = 26_599_500;

    address internal constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant MORPHO_MARKETS_META = 0x08e590BcFc753fC6383aFE327253558C962D3EB6;
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2; // MANAGER on the NAV
    address internal constant ADAPTIVE_CURVE_IRM = 0x870aC11D48B15DB9a138Cf899d20F13F79Ba00BC;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address internal constant WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    bytes32 internal constant MANAGER = keccak256("MANAGER");

    bytes32 internal constant WSTETH_USDC_86 = 0x7e585a933ffe8443c371b4f8cfeb4430f5f6a14c2f32a898c26662c67a1cb8b8;
    bytes32 internal constant WEETH_USDC_86 = 0x85252bb8485c99bba46fe149c7dd2aad83672640f53c630890673cf1848ba16e;

    uint256 internal constant COLLATERAL = 10 ether;
    uint256 internal constant BORROW = 5_000e6;
    /// @dev Relative NAV tolerance across a borrow: price reads are unchanged within the block, so only share rounding.
    uint256 internal constant NAV_FLAT_REL = 1e10;

    IMorphoBlueCarry internal morpho = IMorphoBlueCarry(MORPHO);
    address internal holder;

    function _setupFork() internal override {
        fork = createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
    }

    function setUp() public override {
        super.setUp();
        assertTrue(INavCarry(NAV).hasRole(MANAGER, TIMELOCK), "MANAGER holder rotated - update TIMELOCK");
        assertTrue(INavCarry(NAV).isAssetRegistered(USDC), "USDC must be priced");
        assertTrue(INavCarry(NAV).isAssetRegistered(WSTETH), "wstETH must be priced");
        assertTrue(INavCarry(NAV).isAssetRegistered(WEETH), "weETH must be priced");
        holder = makeAddr("carryBorrower");
    }

    function _ids() internal pure returns (bytes32[] memory ids) {
        ids = new bytes32[](2);
        ids[0] = WSTETH_USDC_86;
        ids[1] = WEETH_USDC_86;
    }

    function _one(bytes32 id) internal pure returns (bytes32[] memory ids) {
        ids = new bytes32[](1);
        ids[0] = id;
    }

    function _register() internal {
        vm.prank(TIMELOCK);
        INavCarry(NAV).addMetaInstances(MORPHO_MARKETS_META, _ids());
    }

    function _isRegistered(bytes32 id) internal view returns (bool) {
        bytes32[] memory live = INavCarry(NAV).getMetaInstances(MORPHO_MARKETS_META);
        for (uint256 i; i < live.length; ++i) {
            if (live[i] == id) return true;
        }
        return false;
    }

    function _navWeth(address account) internal view returns (int256 v) {
        (bool ok, bytes memory ret) =
            NAV.staticcall(abi.encodeWithSignature("getAccountNav(address,address)", account, WETH));
        require(ok, "getAccountNav reverted");
        assembly {
            v := mload(add(ret, 0x40))
        }
    }

    function _supplyCollateral(bytes32 id) internal returns (IMorphoBlueCarry.MarketParams memory mp) {
        mp = morpho.idToMarketParams(id);
        deal(mp.collateralToken, holder, COLLATERAL);
        vm.startPrank(holder);
        IERC20(mp.collateralToken).approve(MORPHO, COLLATERAL);
        morpho.supplyCollateral(mp, COLLATERAL, holder, "");
        vm.stopPrank();
    }

    function _borrow(IMorphoBlueCarry.MarketParams memory mp) internal {
        vm.prank(holder);
        morpho.borrow(mp, BORROW, 0, holder, holder);
    }

    function _assertMarket(bytes32 id, address collateral) internal view {
        IMorphoBlueCarry.MarketParams memory mp = morpho.idToMarketParams(id);
        assertEq(mp.loanToken, USDC, "loan token");
        assertEq(mp.collateralToken, collateral, "collateral token");
        assertEq(mp.irm, ADAPTIVE_CURVE_IRM, "irm");
        assertEq(mp.lltv, 0.86e18, "lltv");
        assertEq(keccak256(abi.encode(mp)), id, "id is keccak256(marketParams)");
    }

    /// @notice DECLARED PIN: the configured ids are USDC-loan, 86% LLTV markets on wstETH and weETH, not yet live.
    function test_fork_ids_areTheCarryMarkets_andNotYetRegistered() public view {
        _assertMarket(WSTETH_USDC_86, WSTETH);
        _assertMarket(WEETH_USDC_86, WEETH);
        assertFalse(_isRegistered(WSTETH_USDC_86), "wstETH/USDC 86% already live: drop it from the batch");
        assertFalse(_isRegistered(WEETH_USDC_86), "weETH/USDC 86% already live: drop it from the batch");
    }

    function test_fork_register_addsBothToLiveSet() public {
        uint256 before = INavCarry(NAV).getMetaInstances(MORPHO_MARKETS_META).length;
        _register();
        assertEq(INavCarry(NAV).getMetaInstances(MORPHO_MARKETS_META).length, before + 2);
        assertTrue(_isRegistered(WSTETH_USDC_86));
        assertTrue(_isRegistered(WEETH_USDC_86));
    }

    /// @notice DECLARED PIN: the deployed adapter reports these markets as the collateral plus a USDC debt leg.
    function test_fork_borrow_reportsCollateralAndUsdcDebt() public {
        _register();
        for (uint256 k; k < 2; ++k) {
            bytes32 id = _ids()[k];
            IMorphoBlueCarry.MarketParams memory mp = _supplyCollateral(id);
            _borrow(mp);
            INAVCalculator.PositionBalance[] memory p =
                IMetaInstancesReader(MORPHO_MARKETS_META).getAdapterPositionsForInstances(holder, _one(id), address(0));
            assertEq(p.length, 2, "collateral + borrow");
            uint256 coll;
            uint256 debt;
            for (uint256 i; i < 2; ++i) {
                if (p[i].isDebt) {
                    assertEq(p[i].balanceAsset.asset, USDC);
                    debt = p[i].amount;
                } else {
                    assertEq(p[i].balanceAsset.asset, mp.collateralToken);
                    coll = p[i].amount;
                }
            }
            assertEq(coll, COLLATERAL, "collateral leg");
            assertApproxEqAbs(debt, BORROW, 1, "debt leg = borrowed USDC (share rounding up)");
            assertGe(debt, BORROW, "debt never rounds below the borrow");
        }
    }

    /// @notice Registered: the borrowed USDC in the wallet is offset by the debt leg, so NAV is flat.
    function test_fork_registered_navFlatAcrossBorrow() public {
        _register();
        for (uint256 k; k < 2; ++k) {
            IMorphoBlueCarry.MarketParams memory mp = _supplyCollateral(_ids()[k]);
            int256 n0 = _navWeth(holder);
            _borrow(mp);
            int256 n1 = _navWeth(holder);
            assertApproxEqRel(n1, n0, NAV_FLAT_REL, "borrow: NAV flat");
            assertLe(n1, n0, "borrow never raises NAV");
        }
    }

    /// @notice DECLARED PIN: before registration the same borrow raises NAV by the borrowed USDC, because only the
    ///         wallet USDC is seen. This is why the carry trade manager must not open positions on these markets
    ///         until they are registered.
    function test_fork_unregistered_borrowInflatesNav() public {
        IMorphoBlueCarry.MarketParams memory mp = _supplyCollateral(WSTETH_USDC_86);
        int256 n0 = _navWeth(holder);
        _borrow(mp);
        int256 n1 = _navWeth(holder);
        assertGt(n1, n0, "unregistered: debt invisible, NAV rises by the borrow");
        assertEq(n0, 0, "unregistered: the collateral is invisible too");
    }
}
