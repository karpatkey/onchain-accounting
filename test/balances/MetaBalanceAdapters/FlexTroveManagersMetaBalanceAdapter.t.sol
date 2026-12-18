// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {
    FlexTroveManagersMetaBalanceAdapter,
    IFlexTroveManager
} from "src/balances/MetaBalanceAdapters/FlexTroveManagersMetaBalanceAdapter.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";

/// @dev TroveManager mock with the Flex read surface. Ids follow Flex: keccak256(abi.encode(opener, ownerIndex)).
///      Interest accrues like Flex: debt * rate * dt / ONE_YEAR / 1e18, rounded down.
contract MockFlexTroveManager {
    uint256 internal constant ONE_YEAR = 365 days;

    address public collateral_token;
    address public borrow_token;
    bool public revertAll;
    mapping(uint256 => IFlexTroveManager.Trove) internal _troves;

    constructor(address coll, address borrow) {
        collateral_token = coll;
        borrow_token = borrow;
    }

    function setRevertAll(bool r) external {
        revertAll = r;
    }

    function idOf(address opener, uint256 ownerIndex) public pure returns (uint256) {
        return uint256(keccak256(abi.encode(opener, ownerIndex)));
    }

    function open(address opener, uint256 ownerIndex, address owner, uint256 coll, uint256 debt, uint256 rate)
        external
        returns (uint256 id)
    {
        id = idOf(opener, ownerIndex);
        _troves[id] = IFlexTroveManager.Trove({
            debt: debt,
            collateral: coll,
            annual_interest_rate: rate,
            last_debt_update_time: uint64(block.timestamp),
            last_debt_increase_time: uint64(block.timestamp),
            last_interest_rate_adj_time: uint64(block.timestamp),
            owner: owner,
            status: 1
        });
    }

    function setStatus(uint256 id, uint256 status) external {
        _troves[id].status = status;
    }

    /// @dev Flex `close_trove` / full liquidation: the struct is emptied, only the status is kept.
    function empty(uint256 id, uint256 status) external {
        delete _troves[id];
        _troves[id].status = status;
    }

    function setAmounts(uint256 id, uint256 coll, uint256 debt) external {
        _troves[id].collateral = coll;
        _troves[id].debt = debt;
        _troves[id].last_debt_update_time = uint64(block.timestamp);
    }

    function troves(uint256 id) external view returns (IFlexTroveManager.Trove memory) {
        require(!revertAll, "tm");
        return _troves[id];
    }

    function get_trove_debt_after_interest(uint256 id) external view returns (uint256) {
        require(!revertAll, "tm");
        IFlexTroveManager.Trove memory t = _troves[id];
        return t.debt + t.debt * t.annual_interest_rate * (block.timestamp - t.last_debt_update_time) / ONE_YEAR / 1e18;
    }
}

contract MockToken {
    string public symbol;
    uint8 public decimals;

    constructor(string memory symbol_, uint8 decimals_) {
        symbol = symbol_;
        decimals = decimals_;
    }
}

contract FlexTroveManagersMetaBalanceAdapterTest is Test {
    uint256 internal constant RATE = 0.05e18; // 5% a year

    Mock_NAVCalculator nav;
    FlexTroveManagersMetaBalanceAdapter adapter;
    MockToken wsteth;
    MockToken weth;
    MockFlexTroveManager tm;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.warp(1_800_000_000);
        nav = new Mock_NAVCalculator();
        wsteth = new MockToken("wstETH", 18);
        weth = new MockToken("WETH", 18);
        nav.registerAsset(address(wsteth), 18, "wstETH");
        nav.registerAsset(address(weth), 18, "WETH");
        tm = new MockFlexTroveManager(address(wsteth), address(weth));
        adapter = new FlexTroveManagersMetaBalanceAdapter(address(nav));
    }

    function _ins(address t) internal pure returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(t)));
    }

    function _positions(address who) internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositionsForInstances(who, _ins(address(tm)), address(0));
    }

    function _net(INAVCalculator.PositionBalance[] memory p) internal pure returns (int256 n) {
        for (uint256 i; i < p.length; ++i) {
            n += p[i].isDebt ? -int256(p[i].amount) : int256(p[i].amount);
        }
    }

    // ---- interfaces / identity ----

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
    }

    function test_protocolName_isFlex() public view {
        assertEq(adapter.protocolName(), ProtocolNames.FLEX);
        assertEq(adapter.protocolName(), "Flex");
    }

    function test_troveId_matchesFlexDerivation() public view {
        assertEq(adapter.troveId(alice, 3), uint256(keccak256(abi.encode(alice, uint256(3)))));
        assertEq(adapter.troveId(alice, 3), tm.idOf(alice, 3));
    }

    function test_positionLabels_marketPair() public view {
        string[] memory l = adapter.positionLabels(abi.encode(address(tm)));
        assertEq(l.length, 2);
        assertEq(l[0], "Market");
        assertEq(l[1], "wstETH/WETH");
    }

    function test_positionLabels_failOpen() public {
        assertEq(adapter.positionLabels(hex"01").length, 0, "malformed pid");
        string[] memory l = adapter.positionLabels(abi.encode(address(0xdead)));
        assertEq(l.length, 1, "no code: category only");
        assertEq(l[0], "Market");
        tm.setRevertAll(true);
        assertEq(adapter.positionLabels(abi.encode(address(tm)))[1], "wstETH/WETH", "token reads do not revert");
    }

    function test_instanceAssets_collateralThenBorrow() public view {
        address[] memory a = adapter.underlyingAssetsSupportedForInstances(_ins(address(tm)));
        assertEq(a.length, 2);
        assertEq(a[0], address(wsteth));
        assertEq(a[1], address(weth));
    }

    // ---- empty ----

    function test_noTrove_noLegs() public view {
        assertEq(_positions(alice).length, 0);
        (uint256[] memory ids,,) = adapter.accountTroves(address(tm), alice);
        assertEq(ids.length, 0);
    }

    function test_zeroAccount_noLegs() public {
        tm.open(address(0), 0, address(0), 1e18, 0.5e18, RATE);
        assertEq(_positions(address(0)).length, 0);
    }

    // ---- open trove ----

    function test_openTrove_collateralAndDebtLegs() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p.length, 2);

        assertEq(p[0].balanceAsset.asset, address(wsteth));
        assertEq(p[0].amount, 10e18);
        assertFalse(p[0].isDebt);
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Collateral));

        assertEq(p[1].balanceAsset.asset, address(weth));
        assertEq(p[1].amount, 7e18);
        assertTrue(p[1].isDebt);
        assertEq(uint8(p[1].positionKind), uint8(PositionKind.Borrowed));

        for (uint256 i; i < 2; ++i) {
            assertEq(p[i].balanceAdapter, address(adapter));
            assertEq(p[i].protocolBrand, ProtocolIds.FLEX);
            assertEq(p[i].protocolId, ProtocolIds.FLEX);
            assertEq(p[i].protocolSubId, ProtocolIds.FLEX_TROVES);
            assertEq(p[i].positionId, abi.encode(address(tm)));
            assertEq(p[i].positionInstanceId, bytes32(id));
            assertFalse(p[i].isLocked);
        }
    }

    function test_interestAccrues_debtLegIsDebtAfterInterest() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        vm.warp(block.timestamp + 365 days);
        uint256 expected = 7e18 + 7e18 * RATE / 1e18;
        assertEq(tm.get_trove_debt_after_interest(id), expected);
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p[1].amount, expected, "debt leg includes a year of interest");
        assertEq(p[0].amount, 10e18, "collateral unchanged");
    }

    function test_multipleTroves_edgesOfWindow() public {
        uint256 last = adapter.MAX_OWNER_INDEX() - 1;
        uint256 id0 = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        uint256 idLast = tm.open(alice, last, alice, 2e18, 1e18, RATE);
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p.length, 4);
        assertEq(p[0].positionInstanceId, bytes32(id0));
        assertEq(p[2].positionInstanceId, bytes32(idLast));
        assertEq(_net(p), int256(12e18) - int256(8e18));
    }

    /// @notice Documented limitation: a trove at owner_index >= MAX_OWNER_INDEX is not seen. Closed by the Safe's
    ///         roles (owner_index scoped below the window), not here.
    function test_troveOutsideWindow_notSeen() public {
        tm.open(alice, adapter.MAX_OWNER_INDEX(), alice, 10e18, 7e18, RATE);
        assertEq(_positions(alice).length, 0);
    }

    // ---- ownership ----

    function test_openedForSomeoneElse_notCountedForOpener() public {
        tm.open(alice, 0, bob, 10e18, 7e18, RATE);
        assertEq(_positions(alice).length, 0, "alice opened it but bob owns it");
        assertEq(_positions(bob).length, 0, "id keyed by the opener: documented under-report");
    }

    // ---- lifecycle ----

    function test_closedTrove_noLegs() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.empty(id, 4); // CLOSED
        assertEq(_positions(alice).length, 0);
    }

    function test_liquidatedTrove_noLegs() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.empty(id, 8); // LIQUIDATED
        assertEq(_positions(alice).length, 0);
    }

    function test_closedStatusWithLeftoverStorage_stillIgnored() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.setStatus(id, 4);
        assertEq(_positions(alice).length, 0, "status gates, not amounts");
    }

    function test_zombieTrove_valued() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.setAmounts(id, 3e18, 0.05e18); // redeemed below min_debt
        tm.setStatus(id, 2); // ZOMBIE
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p.length, 2);
        assertEq(p[0].amount, 3e18);
        assertEq(p[1].amount, 0.05e18);
    }

    function test_zombieTroveZeroDebt_collateralOnly() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.setAmounts(id, 3e18, 0);
        tm.setStatus(id, 2);
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p.length, 1);
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Collateral));
        assertEq(p[0].amount, 3e18);
    }

    function test_partialRedemption_readsLiveStorage() public {
        uint256 id = tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.setAmounts(id, 6e18, 3e18);
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p[0].amount, 6e18);
        assertEq(p[1].amount, 3e18);
    }

    // ---- registration / filters ----

    function test_unregisteredBorrowToken_withDebt_dropsInstance() public {
        MockToken other = new MockToken("X", 18);
        MockFlexTroveManager tm2 = new MockFlexTroveManager(address(wsteth), address(other));
        tm2.open(alice, 0, alice, 10e18, 7e18, RATE);
        assertEq(adapter.getAdapterPositionsForInstances(alice, _ins(address(tm2)), address(0)).length, 0);
    }

    function test_unregisteredBorrowToken_noDebt_collateralKept() public {
        MockToken other = new MockToken("X", 18);
        MockFlexTroveManager tm2 = new MockFlexTroveManager(address(wsteth), address(other));
        uint256 id = tm2.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm2.setAmounts(id, 3e18, 0);
        tm2.setStatus(id, 2);
        INAVCalculator.PositionBalance[] memory p =
            adapter.getAdapterPositionsForInstances(alice, _ins(address(tm2)), address(0));
        assertEq(p.length, 1);
        assertEq(p[0].balanceAsset.asset, address(wsteth));
    }

    function test_unregisteredCollateral_debtOnly() public {
        MockToken other = new MockToken("X", 18);
        MockFlexTroveManager tm2 = new MockFlexTroveManager(address(other), address(weth));
        tm2.open(alice, 0, alice, 10e18, 7e18, RATE);
        INAVCalculator.PositionBalance[] memory p =
            adapter.getAdapterPositionsForInstances(alice, _ins(address(tm2)), address(0));
        assertEq(p.length, 1, "debt still reported: under-report, never over");
        assertTrue(p[0].isDebt);
    }

    function test_assetFilter_isProjection() public {
        tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        INAVCalculator.PositionBalance[] memory c =
            adapter.getAdapterPositionsForInstances(alice, _ins(address(tm)), address(wsteth));
        assertEq(c.length, 1);
        assertFalse(c[0].isDebt);
        INAVCalculator.PositionBalance[] memory d =
            adapter.getAdapterPositionsForInstances(alice, _ins(address(tm)), address(weth));
        assertEq(d.length, 1);
        assertTrue(d[0].isDebt);
        assertEq(adapter.getAdapterPositionsForInstances(alice, _ins(address(tm)), address(0xBEEF)).length, 0);
    }

    function test_revertingTroveManager_instanceDropped() public {
        tm.open(alice, 0, alice, 10e18, 7e18, RATE);
        tm.setRevertAll(true);
        assertEq(_positions(alice).length, 0, "both legs dropped together");
    }

    function test_nonAddressInstance_dropped() public view {
        bytes32[] memory ins = new bytes32[](1);
        ins[0] = bytes32(type(uint256).max);
        assertEq(adapter.getAdapterPositionsForInstances(alice, ins, address(0)).length, 0);
    }

    function testFuzz_netIsCollateralMinusDebtAfterInterest(uint96 coll, uint96 debt, uint32 dt, uint8 idx) public {
        vm.assume(coll > 0 && debt > 0);
        uint256 index = uint256(idx) % adapter.MAX_OWNER_INDEX();
        uint256 id = tm.open(alice, index, alice, coll, debt, RATE);
        vm.warp(block.timestamp + dt);
        INAVCalculator.PositionBalance[] memory p = _positions(alice);
        assertEq(p.length, 2);
        assertEq(_net(p), int256(uint256(coll)) - int256(tm.get_trove_debt_after_interest(id)));
    }
}
