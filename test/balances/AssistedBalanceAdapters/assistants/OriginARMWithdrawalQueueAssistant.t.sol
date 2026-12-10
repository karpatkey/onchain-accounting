// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {BalancesHarness} from "test/balances/Balances.t.sol";
import {
    OriginARMWithdrawalQueueAssistant
} from "src/balances/AssistedBalanceAdapters/assistants/OriginARMWithdrawalQueueAssistant.sol";
import {
    OriginARMWithdrawalQueueAssistedBalanceAdapter
} from "src/balances/AssistedBalanceAdapters/OriginARMWithdrawalQueueAssistedBalanceAdapter.sol";
import {MockOriginARM, MockArmToken} from "test/mocks/origin_arm.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

/// @dev Stands in for the Safe: DELEGATECALLs the assistant, so the ARM and the adapter both see this contract.
contract MockArmSafe {
    function run(address assistant, bytes calldata data) external returns (bytes memory ret) {
        bool ok;
        (ok, ret) = assistant.delegatecall(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

contract OriginARMWithdrawalQueueAssistantTest is Test {
    BalancesHarness balances;
    MockArmToken weth;
    MockOriginARM arm;
    OriginARMWithdrawalQueueAssistedBalanceAdapter adapter;
    OriginARMWithdrawalQueueAssistant assistant;
    MockArmSafe safe;

    function setUp() public {
        balances = new BalancesHarness();
        weth = new MockArmToken("WETH", 18);
        balances.addSupportedAssetForTest(address(weth));
        arm = new MockOriginARM(address(weth));
        adapter = new OriginARMWithdrawalQueueAssistedBalanceAdapter(
            address(arm), address(weth), address(balances), address(this)
        );
        assistant = new OriginARMWithdrawalQueueAssistant(address(adapter));
        safe = new MockArmSafe();
        arm.mint(address(safe), 10e18);
    }

    function _request(uint256 shares) internal returns (uint256 id) {
        bytes memory ret = safe.run(address(assistant), abi.encodeCall(assistant.requestRedeem, (shares)));
        (id,) = abi.decode(ret, (uint256, uint256));
    }

    function test_constructor_readsArmFromAdapter() public view {
        assertEq(assistant.ARM(), address(arm));
        assertEq(assistant.ADAPTER(), address(adapter));
    }

    function test_constructor_revertsWhenAdapterNotContract() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "adapter"));
        new OriginARMWithdrawalQueueAssistant(makeAddr("eoa"));
    }

    function test_directCall_reverts() public {
        vm.expectRevert(NotDelegateCall.selector);
        assistant.requestRedeem(1e18);
        vm.expectRevert(NotDelegateCall.selector);
        assistant.claimRedeem(0);
    }

    function test_requestRedeem_tracksIdForSafe() public {
        uint256 id = _request(4e18);
        uint256[] memory ids = adapter.requestIdsOf(address(safe));
        assertEq(ids.length, 1);
        assertEq(ids[0], id);
        assertEq(arm.balanceOf(address(safe)), 6e18);
        assertEq(adapter.getAdapterPositions(address(safe), address(0))[0].amount, 4e18);
    }

    function test_claimRedeem_claimsThenUntracks() public {
        uint256 id = _request(4e18);
        vm.warp(block.timestamp + 600);
        safe.run(address(assistant), abi.encodeCall(assistant.claimRedeem, (id)));
        assertEq(adapter.requestIdsOf(address(safe)).length, 0);
        (, bool claimed,,,) = arm.withdrawalRequests(id);
        assertTrue(claimed);
        assertEq(adapter.getAdapterPositions(address(safe), address(0)).length, 0);
    }

    /// @notice A request opened outside the assistant (never cached) still claims; the cache-state revert is swallowed.
    function test_claimRedeem_untrackedRequest_stillClaims() public {
        vm.prank(address(safe));
        (uint256 id,) = arm.requestRedeem(1e18);
        vm.warp(block.timestamp + 600);
        safe.run(address(assistant), abi.encodeCall(assistant.claimRedeem, (id)));
        (, bool claimed,,,) = arm.withdrawalRequests(id);
        assertTrue(claimed);
    }

    function test_claimRedeem_beforeDelay_revertsAndKeepsEntry() public {
        uint256 id = _request(1e18);
        vm.expectRevert(bytes("ClaimDelayNotMet"));
        safe.run(address(assistant), abi.encodeCall(assistant.claimRedeem, (id)));
        assertEq(adapter.requestIdsOf(address(safe)).length, 1);
    }
}
