// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {OriginARMsMetaBalanceAdapter} from "src/balances/MetaBalanceAdapters/OriginARMsMetaBalanceAdapter.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";
import {MockOriginARM, MockArmToken} from "test/mocks/origin_arm.sol";

contract OriginARMsMetaBalanceAdapterTest is Test {
    Mock_NAVCalculator nav;
    OriginARMsMetaBalanceAdapter adapter;
    MockArmToken weth;
    MockOriginARM arm;
    address alice = makeAddr("alice");

    function setUp() public {
        nav = new Mock_NAVCalculator();
        weth = new MockArmToken("WETH", 18);
        nav.registerAsset(address(weth), 18, "WETH");
        arm = new MockOriginARM(address(weth));
        adapter = new OriginARMsMetaBalanceAdapter(address(nav));
    }

    function _ins() internal view returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(arm))));
    }

    function _positions() internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositionsForInstances(alice, _ins(), address(0));
    }

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
    }

    function test_protocolName_isOrigin() public view {
        assertEq(adapter.protocolName(), ProtocolNames.ORIGIN);
        assertEq(adapter.protocolName(), "Origin");
    }

    function test_positionLabels_armSymbol() public view {
        string[] memory l = adapter.positionLabels(abi.encode(address(arm)));
        assertEq(l.length, 2);
        assertEq(l[0], "ARM");
        assertEq(l[1], "ARM-WETH");
    }

    function test_instanceAssets() public view {
        address[] memory a = adapter.underlyingAssetsSupportedForInstances(_ins());
        assertEq(a.length, 1);
        assertEq(a[0], address(weth));
    }

    function test_held_oneSuppliedLeg_atPreviewRedeem() public {
        arm.mint(alice, 10e18);
        arm.setTotals(1_053e18, 1_000e18); // 1.053 WETH per share
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 1);
        assertEq(p[0].amount, 10.53e18);
        assertEq(p[0].amount, arm.previewRedeem(10e18));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertFalse(p[0].isLocked);
        assertFalse(p[0].isDebt);
        assertEq(p[0].balanceAsset.asset, address(weth));
        assertEq(p[0].balanceAdapter, address(adapter));
        assertEq(p[0].protocolBrand, ProtocolIds.ORIGIN);
        assertEq(p[0].protocolId, ProtocolIds.ORIGIN);
        assertEq(p[0].protocolSubId, ProtocolIds.ORIGIN_ARMS);
        assertEq(p[0].positionId, abi.encode(address(arm)));
        assertEq(p[0].positionInstanceId, bytes32(0));
    }

    /// @notice requestRedeem moves the shares into the ARM: the held leg drops by exactly the requested shares.
    function test_requestRedeem_heldLegExcludesEscrowedShares() public {
        arm.mint(alice, 10e18);
        uint256 before = adapter.heldValue(address(arm), alice);
        vm.prank(alice);
        arm.requestRedeem(4e18);
        assertEq(adapter.heldValue(address(arm), alice), before - arm.previewRedeem(4e18));
    }

    function test_previewReverts_dropsLeg() public {
        arm.mint(alice, 1e18);
        arm.setRevertPreview(true);
        assertEq(_positions().length, 0);
    }

    function test_emptyHolder_noLegs() public view {
        assertEq(_positions().length, 0);
    }

    function test_zeroShares_skipsPreviewRedeem() public {
        arm.setTotals(1_053e18, 1_000e18);
        vm.expectCall(address(arm), abi.encodeWithSignature("previewRedeem(uint256)"), 0);
        assertEq(adapter.heldValue(address(arm), alice), 0);
        assertEq(_positions().length, 0);
    }

    function test_zeroAccount_zero() public {
        arm.mint(address(0xdead), 1e18);
        assertEq(adapter.heldValue(address(arm), address(0)), 0);
    }

    function test_assetFilter() public {
        arm.mint(alice, 1e18);
        assertEq(adapter.getAdapterPositionsForInstances(alice, _ins(), address(0xBEEF)).length, 0);
        assertEq(adapter.getAdapterPositionsForInstances(alice, _ins(), address(weth)).length, 1);
    }

    function test_unregisteredAsset_dropped() public {
        MockArmToken other = new MockArmToken("X", 18);
        MockOriginARM arm2 = new MockOriginARM(address(other));
        arm2.mint(alice, 1e18);
        bytes32[] memory ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(arm2))));
        assertEq(adapter.getAdapterPositionsForInstances(alice, ins, address(0)).length, 0);
    }
}
