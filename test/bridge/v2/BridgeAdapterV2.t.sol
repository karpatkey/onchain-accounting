// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {BridgeAdapterV2} from "src/bridge/v2/BridgeAdapterV2.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";

/// @dev Stands in for a concrete protocol adapter: `_send` records the payload the escrow handed over, and
///      `deliverFromProtocol` stands in for an authenticated protocol callback. In production an adapter calls
///      `_deliver` only after verifying the protocol message and the source sibling (R4); the unit tests call it
///      directly to exercise the base's booking, parking and release logic.
contract TestProtocolAdapterV2 is BridgeAdapterV2 {
    bytes public lastPayload;
    address public lastToken;
    uint256 public lastAmount;

    constructor(address escrow_, bytes32 adapterId_) BridgeAdapterV2(escrow_, adapterId_) {}

    function quoteCredit(uint64, address token, uint256 amount) external view override returns (uint256) {
        return InvoiceV2Lib.toCanonical(amount, IERC20Metadata(token).decimals());
    }

    function _send(InvoiceV2Lib.Invoice memory, bytes calldata payload, address token, uint256 amount)
        internal
        override
    {
        lastPayload = payload;
        lastToken = token;
        lastAmount = amount;
    }

    function deliverFromProtocol(bytes memory payload, address token, uint256 delivered, uint64 releasableAt) external {
        _deliver(payload, token, delivered, releasableAt);
    }
}

contract BridgeAdapterV2Test is Test {
    uint64 internal constant SOURCE_CHAIN_ID = 11_111;
    uint64 internal constant DESTINATION_CHAIN_ID = 22_222;
    uint64 internal constant OTHER_SOURCE_CHAIN_ID = 33_333;
    uint64 internal constant THIRD_SOURCE_CHAIN_ID = 44_444;
    uint64 internal constant FOURTH_SOURCE_CHAIN_ID = 55_555;
    uint64 internal constant HOUR = 3_600;
    uint64 internal constant PARK_DELAY = 1_800;
    bytes32 internal constant ADAPTER_ID = keccak256("TESTPROTOCOL/v2");
    bytes32 internal constant ASSET = keccak256("USDC");
    bytes32 internal constant SIBLING = keccak256("TestProtocol sibling 11111");
    bytes32 internal constant SIBLING_B = keccak256("TestProtocol sibling 33333");
    bytes32 internal constant SIBLING_C = keccak256("TestProtocol sibling 44444");
    bytes32 internal constant SIBLING_D = keccak256("TestProtocol sibling 55555");
    address internal constant OUTSIDER = address(0xBEEF);

    Mock_ERC20 internal usdc;
    BridgeEscrowV2 internal source;
    TestProtocolAdapterV2 internal sourceAdapter;
    BridgeEscrowV2 internal destination;
    TestProtocolAdapterV2 internal destinationAdapter;

    function setUp() public {
        usdc = new Mock_ERC20("USDC", 6);

        uint256 originalChainId = vm.getChainId();
        vm.chainId(SOURCE_CHAIN_ID);
        source = new BridgeEscrowV2(address(this), address(this), HOUR);
        sourceAdapter = new TestProtocolAdapterV2(address(source), ADAPTER_ID);
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        source.setDispatchEligible(_routeId(), true);

        // The destination is deliberately left unwired: release is not enabled and no sibling is set. Test 1
        // pins the wiring order (sibling before enable); every other test calls _wireDestination() first.
        vm.chainId(DESTINATION_CHAIN_ID);
        destination = new BridgeEscrowV2(address(this), address(this), HOUR);
        destinationAdapter = new TestProtocolAdapterV2(address(destination), ADAPTER_ID);
        destination.registerAdapter(ADAPTER_ID, address(destinationAdapter));
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));

        vm.chainId(originalChainId);
    }

    function test_siblingIsWriteOnceGovernanceOnlyAndOnlyBeforeEnable() public {
        vm.chainId(DESTINATION_CHAIN_ID);
        // governance is derived from the escrow, so it cannot disagree with it
        assertEq(destinationAdapter.governance(), address(this));

        vm.expectPartialRevert(BridgeAdapterV2.UnauthorizedGovernance.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, SIBLING);

        vm.expectPartialRevert(BridgeAdapterV2.ZeroSibling.selector);
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, bytes32(0));

        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, SIBLING);
        assertEq(destinationAdapter.trustedSibling(SOURCE_CHAIN_ID), SIBLING);

        vm.expectPartialRevert(BridgeAdapterV2.SiblingAlreadySet.selector);
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, keccak256("a different sibling"));

        // A source whose route is not registered can be wired before anything is enabled.
        destinationAdapter.setTrustedSibling(THIRD_SOURCE_CHAIN_ID, SIBLING_C);
        assertEq(destinationAdapter.trustedSibling(THIRD_SOURCE_CHAIN_ID), SIBLING_C);

        // Enabling release on the route from `OTHER_SOURCE_CHAIN_ID` closes that route's sibling window before
        // it was ever used.
        destination.registerRoute(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        destination.enableRelease(InvoiceV2Lib.routeId(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID));
        vm.expectPartialRevert(BridgeAdapterV2.SiblingSetAfterEnable.selector);
        destinationAdapter.setTrustedSibling(OTHER_SOURCE_CHAIN_ID, SIBLING_B);

        // ...while an unregistered source can still be wired after another route was enabled: the guard is per
        // route, not per adapter.
        destinationAdapter.setTrustedSibling(FOURTH_SOURCE_CHAIN_ID, SIBLING_D);
        assertEq(destinationAdapter.trustedSibling(FOURTH_SOURCE_CHAIN_ID), SIBLING_D);
    }

    function test_sendIsEscrowOnlyBalanceCheckedAndReachesSendFromRealDispatch() public {
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeAdapterV2.OnlyEscrow.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.send(hex"", address(usdc), 1);

        vm.expectPartialRevert(BridgeAdapterV2.InsufficientBalance.selector);
        vm.prank(address(destination));
        destinationAdapter.send(hex"", address(usdc), 1);

        uint256 amount = 5_000_000;
        bytes memory payload = _dispatch(amount, 3);
        assertEq(sourceAdapter.lastPayload(), payload);
        assertEq(sourceAdapter.lastToken(), address(usdc));
        assertEq(sourceAdapter.lastAmount(), amount);

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(sourceAdapter.lastPayload());
        assertEq(invoice.sourceChainId, SOURCE_CHAIN_ID);
        assertEq(invoice.destinationChainId, DESTINATION_CHAIN_ID);
        assertEq(invoice.adapterId, ADAPTER_ID);
        assertEq(invoice.fund, address(this));
        assertEq(invoice.asset, ASSET);
        assertEq(invoice.nonce, 1);
        assertEq(invoice.epoch, 3);
        assertEq(invoice.credit, InvoiceV2Lib.toCanonical(amount, 6));
        assertEq(invoice.dispatchedAt, 3 * HOUR + 17);
        // the escrow stored the credit it asked this adapter for
        assertEq(source.sentTotal(_routeId(), ASSET), invoice.credit);
    }

    function test_immediateDeliveryReleasesThroughEscrowAndResetsAllowance() public {
        uint256 amount = 4_000_000;
        bytes memory payload = _dispatch(amount, 5);
        uint256 credit = InvoiceV2Lib.decode(payload).credit;
        uint256 delivered = amount;
        bytes32 hash = keccak256(payload);

        _wireDestination();
        usdc.mint(address(destinationAdapter), delivered);
        uint256 fundBefore = usdc.balanceOf(address(this));

        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered, uint64(5 * HOUR + 17));

        assertTrue(destination.released(hash));
        assertEq(destination.receivedTotal(_routeId(), ASSET), credit);
        assertEq(destination.receivedAt(_routeId(), ASSET, 5), credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
        assertEq(usdc.allowance(address(destinationAdapter), address(destination)), 0);
        assertEq(destinationAdapter.parkedOf(hash).token, address(0));
        assertEq(destinationAdapter.parkedPayload(hash).length, 0);
    }

    /// Spec §3: a short delivery is booked at the payload's credit and forwards what arrived — including nothing. A
    /// zero delivery must neither revert the protocol callback (stranding the transfer) nor skip the counter.
    function test_zeroDeliveryIsBookedAtCreditAndForwardsNothing() public {
        uint256 amount = 3_000_000;
        bytes memory payload = _dispatch(amount, 6);
        uint256 credit = InvoiceV2Lib.decode(payload).credit;
        bytes32 hash = keccak256(payload);

        _wireDestination();
        uint256 fundBefore = usdc.balanceOf(address(this));

        destinationAdapter.deliverFromProtocol(payload, address(usdc), 0, uint64(6 * HOUR + 17));

        assertTrue(destination.released(hash));
        assertEq(destination.receivedAt(_routeId(), ASSET, 6), credit, "booked at credit");
        assertEq(usdc.balanceOf(address(this)), fundBefore, "nothing forwarded");
    }

    function test_parkedDeliveryIsReleasableOnceByAnyoneAfterTheDelay() public {
        uint256 amount = 6_000_000;
        bytes memory payload = _dispatch(amount, 2);
        uint256 credit = InvoiceV2Lib.decode(payload).credit;
        uint256 delivered = 5_500_000;
        bytes32 hash = keccak256(payload);
        uint64 releasableAt = 2 * HOUR + 17 + PARK_DELAY;

        _wireDestination();
        usdc.mint(address(destinationAdapter), delivered);

        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered, releasableAt);
        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, releasableAt);
        assertEq(destinationAdapter.parkedPayload(hash), payload);
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
        assertFalse(destination.released(hash));

        vm.expectPartialRevert(BridgeAdapterV2.NotReleasableYet.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);

        vm.warp(uint256(releasableAt) + 1);
        uint256 fundBefore = usdc.balanceOf(address(this));
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);
        assertTrue(destination.released(hash));
        assertEq(destination.receivedTotal(_routeId(), ASSET), credit);
        assertEq(destination.receivedAt(_routeId(), ASSET, 2), credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
        assertEq(usdc.allowance(address(destinationAdapter), address(destination)), 0);
        assertEq(destinationAdapter.parkedOf(hash).token, address(0));
        assertEq(destinationAdapter.parkedPayload(hash).length, 0);

        vm.expectPartialRevert(BridgeAdapterV2.NotParked.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);
    }

    function test_releaseRevertDuringDeliveryParksInsteadOfRevertingTheCallback() public {
        uint256 amount = 3_000_000;
        bytes memory payload = _dispatch(amount, 4);
        uint256 delivered = amount;
        bytes32 hash = keccak256(payload);

        usdc.mint(address(destinationAdapter), delivered);
        // route registered, release NOT enabled: the immediate release reverts inside the escrow
        vm.chainId(DESTINATION_CHAIN_ID);

        bytes memory reason = abi.encodeWithSelector(BridgeEscrowV2.ReleaseNotEnabled.selector, _routeId());
        vm.expectEmit(true, false, false, true, address(destinationAdapter));
        emit BridgeAdapterV2.DeliveryParkedOnRevert(hash, address(usdc), delivered, 4 * HOUR + 17, reason);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered, uint64(4 * HOUR + 17));

        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, 4 * HOUR + 17);
        assertEq(destinationAdapter.parkedPayload(hash), payload);
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
        assertFalse(destination.released(hash));
        assertEq(usdc.balanceOf(address(destinationAdapter)), delivered);
        assertEq(usdc.allowance(address(destinationAdapter), address(destination)), 0);

        // fixing the cause makes the parked delivery releasable by anyone
        destination.enableRelease(_routeId());
        uint256 fundBefore = usdc.balanceOf(address(this));
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);
        assertTrue(destination.released(hash));
        assertEq(destination.receivedTotal(_routeId(), ASSET), InvoiceV2Lib.decode(payload).credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered);
        assertEq(destinationAdapter.parkedOf(hash).token, address(0));
    }

    function test_failedReleaseParkedKeepsTheRecordIntactAndRetryable() public {
        uint256 amount = 2_500_000;
        bytes memory payload = _dispatch(amount, 6);
        uint256 delivered = 2_000_000;
        bytes32 hash = keccak256(payload);
        uint64 releasableAt = 6 * HOUR + 17 + PARK_DELAY;

        usdc.mint(address(destinationAdapter), delivered);
        vm.chainId(DESTINATION_CHAIN_ID);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered, releasableAt);
        vm.warp(uint256(releasableAt) + 1);

        // release still not enabled: the releaseParked call reverts and must leave the record untouched
        vm.expectPartialRevert(BridgeEscrowV2.ReleaseNotEnabled.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);

        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, releasableAt);
        assertEq(destinationAdapter.parkedPayload(hash), payload);
        assertFalse(destination.released(hash));
        assertEq(usdc.balanceOf(address(destinationAdapter)), delivered);

        destination.enableRelease(_routeId());
        uint256 fundBefore = usdc.balanceOf(address(this));
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);
        assertTrue(destination.released(hash));
        assertEq(destination.receivedTotal(_routeId(), ASSET), InvoiceV2Lib.decode(payload).credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered);
        assertEq(destinationAdapter.parkedOf(hash).token, address(0));
    }

    function test_replayingTheSamePayloadRevertsAtTheAdapter() public {
        uint256 amount = 3_100_000;
        uint256 delivered = 3_000_000;
        bytes memory payload = _dispatch(amount, 7);
        bytes32 hash = keccak256(payload);
        uint64 releasableAt = 7 * HOUR + 17 + PARK_DELAY;

        _wireDestination();
        usdc.mint(address(destinationAdapter), 2 * delivered);

        // replay of a parked delivery
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered, releasableAt);
        vm.expectPartialRevert(BridgeAdapterV2.AlreadyDelivered.selector);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered, releasableAt);
        assertEq(destinationAdapter.parkedOf(hash).amount, delivered);

        // replay of an already-released delivery: the adapter guard refuses it before the escrow does, so it
        // cannot park funds whose release would revert forever
        bytes memory payload2 = _dispatch(amount, 8);
        bytes32 hash2 = keccak256(payload2);
        vm.chainId(DESTINATION_CHAIN_ID);
        destinationAdapter.deliverFromProtocol(payload2, address(usdc), delivered, uint64(8 * HOUR + 17));
        assertTrue(destination.released(hash2));
        vm.expectPartialRevert(BridgeAdapterV2.AlreadyDelivered.selector);
        destinationAdapter.deliverFromProtocol(payload2, address(usdc), delivered, uint64(8 * HOUR + 17));
        assertEq(destinationAdapter.parkedOf(hash2).token, address(0));
    }

    function test_legacyExitsAreUnknownSelectors() public {
        _wireDestination();
        usdc.mint(address(destinationAdapter), 1_000);

        (bool recoverOk,) = address(destinationAdapter)
            .call(
                abi.encodeWithSignature("recoverStuckAssets(address,uint256,address)", address(usdc), 1_000, OUTSIDER)
            );
        assertFalse(recoverOk);
        (bool emergencyOk,) = address(destinationAdapter)
            .call(abi.encodeWithSignature("emergencyWithdraw(address,uint256,address)", address(usdc), 1_000, OUTSIDER));
        assertFalse(emergencyOk);
        (bool completeOk,) =
            address(destinationAdapter).call(abi.encodeWithSignature("completeBridge(bytes,bytes)", hex"", hex""));
        assertFalse(completeOk);

        // the calls changed nothing: the tokens are still on the adapter
        assertEq(usdc.balanceOf(address(destinationAdapter)), 1_000);
        assertEq(usdc.balanceOf(OUTSIDER), 0);
    }

    function _wireDestination() internal {
        vm.chainId(DESTINATION_CHAIN_ID);
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, SIBLING);
        destination.enableRelease(_routeId());
    }

    /// @dev Dispatches `amount` through the real source escrow at `epoch * HOUR + 17` and returns the
    ///      authenticated payload the adapter recorded in `_send`.
    function _dispatch(uint256 amount, uint64 epoch) internal returns (bytes memory payload) {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(uint256(epoch) * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);
        payload = sourceAdapter.lastPayload();
    }

    function _routeId() internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
    }
}
