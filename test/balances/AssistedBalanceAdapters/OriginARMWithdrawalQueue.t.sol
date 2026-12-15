// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {BalancesHarness} from "test/balances/Balances.t.sol";
import {
    OriginARMWithdrawalQueueAssistedBalanceAdapter
} from "src/balances/AssistedBalanceAdapters/OriginARMWithdrawalQueueAssistedBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {MockOriginARM, MockArmToken} from "test/mocks/origin_arm.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

contract OriginARMWithdrawalQueueAssistedBalanceAdapterTest is Test {
    BalancesHarness balances;
    MockArmToken weth;
    MockOriginARM arm;
    OriginARMWithdrawalQueueAssistedBalanceAdapter adapter;
    address holder = address(this);
    address other = makeAddr("other");
    address keeper = makeAddr("keeper");

    function setUp() public {
        balances = new BalancesHarness();
        weth = new MockArmToken("WETH", 18);
        balances.addSupportedAssetForTest(address(weth));
        arm = new MockOriginARM(address(weth));
        adapter = new OriginARMWithdrawalQueueAssistedBalanceAdapter(
            address(arm), address(weth), address(balances), address(this)
        );
    }

    function _request(address who, uint256 shares) internal returns (uint256 id) {
        arm.mint(who, shares);
        vm.prank(who);
        (id,) = arm.requestRedeem(shares);
    }

    function _positions() internal view returns (INAVCalculator.PositionBalance[] memory) {
        return adapter.getAdapterPositions(holder, address(0));
    }

    // ---- constructor ----

    function test_constructor_revertsOnZeroArm() public {
        vm.expectRevert(InvalidArguments.selector);
        new OriginARMWithdrawalQueueAssistedBalanceAdapter(address(0), address(weth), address(balances), holder);
    }

    function test_constructor_revertsWhenArmNotContract() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "OriginARM"));
        new OriginARMWithdrawalQueueAssistedBalanceAdapter(makeAddr("eoa"), address(weth), address(balances), holder);
    }

    function test_constructor_revertsOnAssetMismatch() public {
        address otherToken = address(new MockArmToken("X", 18));
        vm.expectRevert(abi.encodeWithSelector(InvalidArgumentsWithContext.selector, "ARM asset"));
        new OriginARMWithdrawalQueueAssistedBalanceAdapter(address(arm), otherToken, address(balances), holder);
    }

    // ---- submit / remove ----

    function test_submit_storesOwnedId_andDedups() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        adapter.submit(id);
        uint256[] memory ids = adapter.requestIdsOf(holder);
        assertEq(ids.length, 1);
        assertEq(ids[0], id);
    }

    function test_submit_revertsOnOthersRequest() public {
        uint256 id = _request(other, 1e18);
        vm.expectRevert(abi.encodeWithSelector(CoordinateNotOwned.selector, holder, id));
        adapter.submit(id);
    }

    function test_submit_revertsOnNonexistentId() public {
        vm.expectRevert(abi.encodeWithSelector(CoordinateNotOwned.selector, holder, uint256(7)));
        adapter.submit(7);
    }

    function test_submit_revertsOnClaimedRequest() public {
        uint256 id = _request(holder, 1e18);
        vm.warp(block.timestamp + 600);
        arm.claimRedeem(id);
        vm.expectRevert(abi.encodeWithSelector(CoordinateNotOwned.selector, holder, id));
        adapter.submit(id);
    }

    function test_remove_revertsWhileOpen() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        vm.expectRevert(abi.encodeWithSelector(CoordinateStillLive.selector, holder, id));
        adapter.remove(id);
    }

    function test_remove_afterClaim() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        vm.warp(block.timestamp + 600);
        arm.claimRedeem(id);
        adapter.remove(id);
        assertEq(adapter.requestIdsOf(holder).length, 0);
    }

    /// @notice The ARM operator claims the holder's matured request: it reports nothing and anyone can drop the id.
    function test_operatorClaim_reportsNothing_removable() public {
        address operator = makeAddr("operator");
        arm.setOperator(operator);
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        vm.warp(block.timestamp + 600);
        vm.prank(operator);
        arm.claimRedeem(id);
        assertEq(_positions().length, 0);
        vm.prank(other);
        adapter.removeFor(holder, abi.encode(id));
        assertEq(adapter.requestIdsOf(holder).length, 0);
    }

    /// @notice Cap 64: the keeper fills up to 32, the owner keeps the last 32 (OWNER_RESERVE).
    function test_cap_keeperAndOwnerLimits() public {
        uint256 cap = adapter.MAX_REQUEST_IDS();
        uint256 keeperLimit = cap - adapter.OWNER_RESERVE();
        assertEq(cap, 64);
        assertEq(keeperLimit, 32);
        adapter.grantRole(adapter.SUBMITTER_ROLE(), keeper);
        for (uint256 i; i < cap; ++i) {
            uint256 id = _request(holder, 1e18);
            if (i < keeperLimit) {
                vm.prank(keeper);
                adapter.submitFor(holder, abi.encode(id));
            } else {
                if (i == keeperLimit) {
                    vm.prank(keeper);
                    vm.expectRevert(abi.encodeWithSelector(CoordinateCacheFull.selector, holder, keeperLimit));
                    adapter.submitFor(holder, abi.encode(id));
                }
                adapter.submit(id);
            }
        }
        uint256 extra = _request(holder, 1e18);
        vm.expectRevert(abi.encodeWithSelector(CoordinateCacheFull.selector, holder, cap));
        adapter.submit(extra);
        assertEq(_positions().length, cap);
    }

    function test_removeFor_permissionless_onlyWhenDead() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(CoordinateStillLive.selector, holder, id));
        adapter.removeFor(holder, abi.encode(id));
        vm.warp(block.timestamp + 600);
        arm.claimRedeem(id);
        vm.prank(other);
        adapter.removeFor(holder, abi.encode(id));
        assertEq(adapter.requestIdsOf(holder).length, 0);
    }

    /// @notice An unreadable request is never treated as dead, so nobody can drop a live entry through a revert.
    function test_removeFor_requestsReadReverts_keepsEntry() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        arm.setRevertRequests(true);
        vm.expectRevert(abi.encodeWithSelector(CoordinateStillLive.selector, holder, id));
        adapter.removeFor(holder, abi.encode(id));
    }

    function test_submitFor_keeperNeedsRole() public {
        uint256 id = _request(other, 1e18);
        vm.prank(keeper);
        vm.expectRevert();
        adapter.submitFor(other, abi.encode(id));
        adapter.grantRole(adapter.SUBMITTER_ROLE(), keeper);
        vm.prank(keeper);
        adapter.submitFor(other, abi.encode(id));
        assertEq(adapter.requestIdsOf(other).length, 1);
    }

    // ---- valuation ----

    function test_openRequest_lockedLeg_atRequestAssets() public {
        arm.setTotals(1.05e18, 1e18);
        uint256 id = _request(holder, 10e18);
        adapter.submit(id);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 1);
        assertEq(p[0].amount, 10.5e18);
        assertTrue(p[0].isLocked, "claim delay not met");
        assertFalse(p[0].isDebt);
        assertEq(p[0].balanceAsset.asset, address(weth));
        assertEq(p[0].balanceAdapter, address(adapter));
        assertEq(p[0].protocolBrand, ProtocolIds.ORIGIN);
        assertEq(p[0].protocolId, ProtocolIds.ORIGIN);
        assertEq(p[0].protocolSubId, ProtocolIds.ORIGIN_ARM_WITHDRAWAL);
        assertEq(p[0].positionId, abi.encode(address(arm)));
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertEq(p[0].positionInstanceId, bytes32(id));
    }

    function test_afterDelay_unlocked() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        vm.warp(block.timestamp + 600);
        assertFalse(_positions()[0].isLocked);
    }

    /// @notice A reverting `claimable()` on a matured request keeps its full value and reports it locked.
    function test_claimableReverts_maturedRequest_keepsValue_locked() public {
        uint256 id = _request(holder, 2e18);
        adapter.submit(id);
        vm.warp(block.timestamp + 600);
        arm.setRevertClaimable(true);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 1, "value kept");
        assertEq(p[0].amount, 2e18);
        assertTrue(p[0].isLocked);
        (uint256 owed, bool claimable) = adapter.requestValue(holder, id);
        assertEq(owed, 2e18);
        assertFalse(claimable);
    }

    function test_queueNotCovered_staysLocked() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        vm.warp(block.timestamp + 600);
        arm.setClaimable(0);
        assertTrue(_positions()[0].isLocked);
    }

    /// @notice A share-price drop after the request lowers the claim; the leg follows it (never above the payout).
    function test_priceDrop_takesCurrentValue() public {
        uint256 id = _request(holder, 10e18);
        adapter.submit(id);
        arm.setTotals(0.9e18, 1e18);
        assertEq(_positions()[0].amount, 9e18);
    }

    /// @notice A share-price rise after the request does not raise the claim; the leg stays at the request assets.
    function test_priceRise_cappedAtRequestAssets() public {
        uint256 id = _request(holder, 10e18);
        adapter.submit(id);
        arm.setTotals(1.2e18, 1e18);
        assertEq(_positions()[0].amount, 10e18);
    }

    function test_legEqualsClaimPayout() public {
        arm.setTotals(1.07e18, 1e18);
        uint256 id = _request(holder, 3e18);
        adapter.submit(id);
        arm.setTotals(1.03e18, 1e18);
        vm.warp(block.timestamp + 600);
        uint256 leg = _positions()[0].amount;
        uint256 paid = arm.claimRedeem(id);
        assertEq(leg, paid);
        assertEq(_positions().length, 0, "claimed request reports nothing");
    }

    function test_withdrawerChanged_reportsNothing() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        arm.setWithdrawer(id, other);
        assertEq(_positions().length, 0);
        (uint256 owed,) = adapter.requestValue(holder, id);
        assertEq(owed, 0);
    }

    function test_requestsReadReverts_dropsLegNotRevert() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        arm.setRevertRequests(true);
        assertEq(_positions().length, 0);
    }

    function test_multipleRequests_oneLegEach() public {
        uint256 a = _request(holder, 1e18);
        _request(other, 5e18);
        uint256 b = _request(holder, 2e18);
        adapter.submit(a);
        adapter.submit(b);
        INAVCalculator.PositionBalance[] memory p = _positions();
        assertEq(p.length, 2);
        assertEq(p[0].amount + p[1].amount, 3e18);
        assertEq(arm.withdrawalRequestShares(b), 2e18);
    }

    function test_emptyHolder_noLegs() public view {
        assertEq(_positions().length, 0);
        assertEq(adapter.getAdapterPositions(other, address(0)).length, 0);
    }

    function test_assetFilterMismatch_empty() public {
        uint256 id = _request(holder, 1e18);
        adapter.submit(id);
        assertEq(adapter.getAdapterPositions(holder, address(0xBEEF)).length, 0);
    }

    // ---- interfaces ----

    function test_supportsInterface() public view {
        assertTrue(adapter.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(adapter.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(adapter.supportsInterface(type(IERC165).interfaceId));
    }

    function test_underlyingAssetsSupported() public view {
        address[] memory a = adapter.underlyingAssetsSupported();
        assertEq(a.length, 1);
        assertEq(a[0], address(weth));
    }

    function test_protocolName() public view {
        assertEq(adapter.protocolName(), "Origin");
    }

    /// @notice The breadcrumb is positionId-independent (one ARM per adapter), so the empty probe returns it whole.
    function test_positionLabels_emptyProbe_returnsTheConstantShape() public view {
        string[] memory labels = adapter.positionLabels("");
        assertEq(labels.length, 2);
        assertEq(labels[0], "Withdrawal Queue");
        assertEq(labels[1], "ARM-WETH");
    }
}
