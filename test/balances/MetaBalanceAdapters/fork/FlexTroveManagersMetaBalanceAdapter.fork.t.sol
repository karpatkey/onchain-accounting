// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {
    FlexTroveManagersMetaBalanceAdapter,
    IFlexTroveManager
} from "src/balances/MetaBalanceAdapters/FlexTroveManagersMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {DeploySalts} from "script/deploy/DeploySalts.sol";

interface IFlexTMOps {
    function open_trove(
        uint256 ownerIndex,
        uint256 collateralAmount,
        uint256 debtAmount,
        uint256 prevId,
        uint256 nextId,
        uint256 annualInterestRate,
        uint256 maxUpfrontFee,
        uint256 minBorrowOut,
        uint256 minCollateralOut
    ) external returns (uint256);
    function close_trove(uint256 troveId) external;
    function get_upfront_fee(uint256 debtAmount, uint256 annualInterestRate) external view returns (uint256);
    function lender() external view returns (address);
    function sorted_troves() external view returns (address);
}

interface IFlexSortedTroves {
    function find_insert_position(uint256 rate, uint256 prevId, uint256 nextId) external view returns (uint256, uint256);
}

interface INavGovFlex {
    function addMetaBalanceAdapter(address adapter, bytes32[] calldata instances) external;
    function hasRole(bytes32 role, address account) external view returns (bool);
}

/// @notice Mainnet fork against the live Flex wstETH/WETH TroveManager. The ETH Alpha Fund V2 Portfolio Safe opens a
///         real trove from its own address (as the fund will), and the adapter's two legs are checked against the
///         TroveManager's own getters through open, interest accrual and close. With the adapter registered on the live
///         NAV, opening a trove moves the Safe's NAV in WETH by no more than the upfront fee.
contract FlexTroveManagersMetaBalanceAdapterForkTest is BalanceAdapterTestBase {
    uint256 internal constant FORK_BLOCK = 26_642_450;

    address internal constant TM = 0x5fF405CC51705D609F7F2CCc2Bb36a66675938fC; // Flex wstETH/WETH TroveManager
    address internal constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant LENDER = 0xa411c4D26EF24e8A727F1cdeeabf85F1fA50498D;
    address internal constant NAV = 0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214;
    address internal constant TIMELOCK = 0xAB92EA75D07792915eB1f29259354866B880dFC2; // MANAGER on the NAV
    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant FUND_SAFE = 0xE21A7cb34d32a5d3493ddf61eF4Ba4Ee7643bB5c; // ETH Alpha Fund V2 Portfolio
    bytes32 internal constant MANAGER = keccak256("MANAGER");

    uint256 internal constant COLL = 10 ether; // wstETH
    uint256 internal constant DEBT = 5 ether; // WETH (about 40% LTV at the fork-block oracle price)
    uint256 internal constant RATE = 0.05e18; // 5% a year

    FlexTroveManagersMetaBalanceAdapter internal adapter;
    /// @dev Upfront fee quoted just before the last `_open` (the quote moves once the trove changes the average rate).
    uint256 internal lastFee;

    function _setupFork() internal override {
        fork = createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"), FORK_BLOCK);
    }

    function setUp() public override {
        super.setUp();
        assertTrue(INavGovFlex(NAV).hasRole(MANAGER, TIMELOCK), "MANAGER holder rotated - update TIMELOCK");
        assertEq(IFlexTroveManager(TM).collateral_token(), WSTETH);
        assertEq(IFlexTroveManager(TM).borrow_token(), WETH);
        assertEq(IFlexTMOps(TM).lender(), LENDER);
        bytes32 salt =
            keccak256(abi.encodePacked("FlexTroveManagersMetaBalanceAdapter", DeploySalts.FLEX_TROVE_MANAGERS_META));
        bytes memory init = abi.encodePacked(type(FlexTroveManagersMetaBalanceAdapter).creationCode, abi.encode(NAV));
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, init));
        require(ok, "CREATE2 deploy failed");
        adapter = FlexTroveManagersMetaBalanceAdapter(vm.computeCreate2Address(salt, keccak256(init), CREATE2_DEPLOYER));
        assertGt(address(adapter).code.length, 0, "CREATE2 address mismatch");
    }

    function _instance() internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(TM)));
    }

    function _legs(address who) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositionsForInstances(who, _instance(), address(0));
    }

    function _navWeth(address account) internal view returns (int256 v) {
        (bool ok, bytes memory ret) =
            NAV.staticcall(abi.encodeWithSignature("getAccountNav(address,address)", account, WETH));
        require(ok, "getAccountNav reverted");
        assembly {
            v := mload(add(ret, 0x40))
        }
    }

    /// @dev Opens a trove from the Safe at `idx`. With `fundLender` the Lender gets enough idle WETH for the borrow to
    ///      be delivered atomically; without it the TroveManager redeems other troves and the WETH arrives later.
    function _open(uint256 idx, bool fundLender) internal returns (uint256 id) {
        if (fundLender) deal(WETH, LENDER, IERC20(WETH).balanceOf(LENDER) + DEBT);
        deal(WSTETH, FUND_SAFE, IERC20(WSTETH).balanceOf(FUND_SAFE) + COLL);
        (uint256 prev, uint256 next) =
            IFlexSortedTroves(IFlexTMOps(TM).sorted_troves()).find_insert_position(RATE, 0, 0);
        uint256 fee = IFlexTMOps(TM).get_upfront_fee(DEBT, RATE);
        lastFee = fee;
        vm.startPrank(FUND_SAFE);
        IERC20(WSTETH).approve(TM, COLL);
        id = IFlexTMOps(TM).open_trove(idx, COLL, DEBT, prev, next, RATE, fee, 0, 0);
        vm.stopPrank();
    }

    function _assertTroveLegs(uint256 id) internal view {
        INAVCalculator.PositionBalance[] memory p = _legs(FUND_SAFE);
        IFlexTroveManager.Trove memory t = IFlexTroveManager(TM).troves(id);
        assertEq(p.length, 2, "two legs");
        assertEq(p[0].balanceAsset.asset, WSTETH);
        assertEq(p[0].amount, t.collateral, "collateral leg == trove collateral");
        assertFalse(p[0].isDebt);
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Collateral));
        assertEq(p[1].balanceAsset.asset, WETH);
        assertEq(
            p[1].amount, IFlexTroveManager(TM).get_trove_debt_after_interest(id), "debt leg == debt after interest"
        );
        assertTrue(p[1].isDebt);
        assertEq(uint8(p[1].positionKind), uint8(PositionKind.Borrowed));
        for (uint256 i; i < 2; ++i) {
            assertEq(p[i].protocolBrand, ProtocolIds.FLEX);
            assertEq(p[i].protocolId, ProtocolIds.FLEX);
            assertEq(p[i].protocolSubId, ProtocolIds.FLEX_TROVES);
            assertEq(p[i].positionId, abi.encode(TM));
            assertEq(p[i].positionInstanceId, bytes32(id));
            assertEq(p[i].balanceAdapter, address(adapter));
            assertFalse(p[i].isLocked);
        }
    }

    function test_fork_noTrove_zero() public {
        assertEq(_legs(FUND_SAFE).length, 0, "Safe has no trove at the fork block");
        assertEq(_legs(makeAddr("nobody")).length, 0);
        uint256 g = gasleft();
        _legs(FUND_SAFE);
        emit log_named_uint("gas: scan of an account with no trove (32 indices)", g - gasleft());
    }

    function test_fork_openTrove_legsMatchTroveManager() public {
        uint256 id = _open(0, true);
        assertEq(id, adapter.troveId(FUND_SAFE, 0), "trove id = keccak(owner, index)");
        IFlexTroveManager.Trove memory t = IFlexTroveManager(TM).troves(id);
        assertEq(t.owner, FUND_SAFE);
        assertEq(t.collateral, COLL);
        assertEq(t.debt, DEBT + lastFee, "debt = borrowed + upfront fee quoted before the open");
        _assertTroveLegs(id);
        uint256 g = gasleft();
        _legs(FUND_SAFE);
        emit log_named_uint("gas: scan of an account with one trove", g - gasleft());
    }

    function test_fork_interestAccrues() public {
        uint256 id = _open(0, true);
        uint256 d0 = _legs(FUND_SAFE)[1].amount;
        vm.warp(block.timestamp + 30 days);
        uint256 d1 = _legs(FUND_SAFE)[1].amount;
        _assertTroveLegs(id);
        // 30 days at 5% on about 5 WETH: ~0.0205 WETH.
        uint256 expected = d0 * RATE * 30 days / 365 days / 1e18;
        assertApproxEqRel(d1 - d0, expected, 0.001e18, "30d simple interest at 5%");
        emit log_named_decimal_uint("interest accrued over 30d (WETH)", d1 - d0, 18);
    }

    function test_fork_closeTrove_zero() public {
        uint256 id = _open(0, true);
        vm.warp(block.timestamp + 1 days);
        uint256 owed = IFlexTroveManager(TM).get_trove_debt_after_interest(id);
        deal(WETH, FUND_SAFE, IERC20(WETH).balanceOf(FUND_SAFE) + owed);
        uint256 wstBefore = IERC20(WSTETH).balanceOf(FUND_SAFE);
        vm.startPrank(FUND_SAFE);
        IERC20(WETH).approve(TM, owed);
        IFlexTMOps(TM).close_trove(id);
        vm.stopPrank();
        assertEq(IERC20(WSTETH).balanceOf(FUND_SAFE) - wstBefore, COLL, "collateral returned to the Safe");
        assertEq(_legs(FUND_SAFE).length, 0, "closed trove reports nothing");

        // A fresh trove must use a new index: index 0 stays CLOSED forever.
        uint256 id1 = _open(1, true);
        assertEq(id1, adapter.troveId(FUND_SAFE, 1));
        _assertTroveLegs(id1);
    }

    /// @notice With the adapter registered on the live NAV, opening a trove (WETH delivered atomically) moves the Safe's
    ///         NAV in WETH by the upfront fee only; the borrowed WETH lands in the wallet and the trove shows equity.
    function test_fork_liveNav_flatAcrossOpen() public {
        vm.prank(TIMELOCK);
        INavGovFlex(NAV).addMetaBalanceAdapter(address(adapter), _instance());

        deal(WETH, LENDER, IERC20(WETH).balanceOf(LENDER) + DEBT);
        deal(WSTETH, FUND_SAFE, IERC20(WSTETH).balanceOf(FUND_SAFE) + COLL);
        int256 n0 = _navWeth(FUND_SAFE);
        uint256 fee = IFlexTMOps(TM).get_upfront_fee(DEBT, RATE);
        (uint256 prev, uint256 next) =
            IFlexSortedTroves(IFlexTMOps(TM).sorted_troves()).find_insert_position(RATE, 0, 0);
        uint256 wethBefore = IERC20(WETH).balanceOf(FUND_SAFE);
        vm.startPrank(FUND_SAFE);
        IERC20(WSTETH).approve(TM, COLL);
        IFlexTMOps(TM).open_trove(0, COLL, DEBT, prev, next, RATE, fee, DEBT, 0);
        vm.stopPrank();
        assertEq(IERC20(WETH).balanceOf(FUND_SAFE) - wethBefore, DEBT, "borrow delivered atomically");
        int256 n1 = _navWeth(FUND_SAFE);
        emit log_named_decimal_int("NAV change across open_trove (WETH)", n1 - n0, 18);
        // 1 gwei slack: per-position oracle rounding when the same 10 wstETH is priced as a wallet balance and as a leg
        // (measured: 3,779,740 wei at the fork block).
        assertApproxEqAbs(n1, n0 - int256(fee), 1e9, "NAV drops by the upfront fee only");
        assertLe(n1, n0, "opening a trove never raises NAV");
    }

    /// @notice With no idle WETH at the Lender, open_trove redeems other troves and the borrowed WETH is not delivered
    ///         in the same transaction. The adapter still reports the full debt, so NAV under-reports until the WETH
    ///         arrives. This pins the behaviour the PR flags as a transient risk.
    function test_fork_openWithoutIdleLiquidity_debtReportedBeforeWethArrives() public {
        assertEq(IERC20(WETH).balanceOf(LENDER), 0, "fork block has no idle WETH at the Lender");
        uint256 wethBefore = IERC20(WETH).balanceOf(FUND_SAFE);
        uint256 id = _open(0, false);
        uint256 received = IERC20(WETH).balanceOf(FUND_SAFE) - wethBefore;
        emit log_named_decimal_uint("WETH delivered in the open_trove tx", received, 18);
        assertLt(received, DEBT, "borrow not delivered atomically");
        _assertTroveLegs(id);
    }
}
