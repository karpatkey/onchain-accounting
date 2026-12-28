// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {BridgeAdapterV2} from "src/bridge/v2/BridgeAdapterV2.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";

/// @dev Stands in for a concrete protocol adapter: `_send` records the payload the escrow handed over, and
///      `deliverFromProtocol` / `deliverAs` stand in for a protocol callback that authenticated its source chain and
///      sender. The base checks that source against the trusted sibling and the payload.
contract TestProtocolAdapterV2 is BridgeAdapterV2 {
    using SafeERC20 for IERC20;

    bytes public lastPayload;
    address public lastToken;
    uint256 public lastAmount;
    address internal constant OUTSIDER = address(0xBEEF);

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
        if (sendSpent != 0) IERC20(token).safeTransfer(OUTSIDER, sendSpent);
        if (armedFee != 0) SenderFeeToken(token).setFee(armedFee);
    }

    /// A callback whose protocol authenticated the payload's own source chain and that chain's trusted sibling.
    function deliverFromProtocol(bytes memory payload, address token, uint256 delivered) external {
        uint64 srcChainId = InvoiceV2Lib.decode(payload).sourceChainId;
        _deliver(srcChainId, trustedSibling(srcChainId), payload, token, delivered);
    }

    function deliverAs(uint64 srcChainId, bytes32 srcSender, bytes memory payload, address token, uint256 delivered)
        external
    {
        _deliver(srcChainId, srcSender, payload, token, delivered);
    }

    /// Test-only: the constructor would be the only writer on a real adapter.
    function setFinalityDelay(uint64 chainId, uint64 delaySeconds) external {
        _setFinalityDelay(chainId, delaySeconds);
    }

    /// Test-only: what `_send` draws out of the token balance (0: it touches nothing, the dispatch default).
    uint256 public sendSpent;

    function setSendSpent(uint256 spent) external {
        sendSpent = spent;
    }

    /// Test-only: a sender-side fee `_send` switches on mid-dispatch, after the escrow's transfer in and before the
    /// base refunds the remainder (0: never).
    uint256 public armedFee;

    function armFee(uint256 fee) external {
        armedFee = fee;
    }
}

/// A fund that cannot receive ETH: the adapter's fee refund to it fails and reverts the whole dispatch.
contract NoEthFund {}

/// While its fee is on, every transfer debits the SENDER `amount + fee` and credits the recipient `amount`: the
/// shape of a fee switch (USDT's `basisPointsRate`) turned on after the token was registered on a route.
contract SenderFeeToken {
    string public constant name = "Sender fee token";
    string public constant symbol = "SFT";
    uint8 public constant decimals = 6;
    uint256 public fee;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function setFee(uint256 fee_) external {
        fee = fee_;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        balanceOf[from] -= amount + fee;
        balanceOf[to] += amount;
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
    // Siblings are remote adapter addresses (EVM-width, per setTrustedSibling's guard), so the test constants
    // are the hashes truncated to 160 bits.
    bytes32 internal constant SIBLING = bytes32(uint256(uint160(uint256(keccak256("TestProtocol sibling 11111")))));
    bytes32 internal constant SIBLING_B = bytes32(uint256(uint160(uint256(keccak256("TestProtocol sibling 33333")))));
    bytes32 internal constant SIBLING_C = bytes32(uint256(uint160(uint256(keccak256("TestProtocol sibling 44444")))));
    bytes32 internal constant SIBLING_D = bytes32(uint256(uint160(uint256(keccak256("TestProtocol sibling 55555")))));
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
        destinationAdapter.setTrustedSibling(
            SOURCE_CHAIN_ID, bytes32(uint256(uint160(uint256(keccak256("a different sibling")))))
        );

        // A source whose route is not registered can be wired before anything is enabled.
        destinationAdapter.setTrustedSibling(THIRD_SOURCE_CHAIN_ID, SIBLING_C);
        assertEq(destinationAdapter.trustedSibling(THIRD_SOURCE_CHAIN_ID), SIBLING_C);

        // The escrow refuses to enable a route whose sibling is unset, so the sibling is fixed before the route can
        // release, and cannot change afterwards.
        destination.registerRoute(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        bytes32 otherRoute = InvoiceV2Lib.routeId(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
        vm.expectPartialRevert(BridgeEscrowV2.SiblingNotSet.selector);
        destination.enableRelease(otherRoute);
        destinationAdapter.setTrustedSibling(OTHER_SOURCE_CHAIN_ID, SIBLING_B);
        destination.enableRelease(otherRoute);
        vm.expectPartialRevert(BridgeAdapterV2.SiblingAlreadySet.selector);
        destinationAdapter.setTrustedSibling(OTHER_SOURCE_CHAIN_ID, SIBLING_D);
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

        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered);

        assertTrue(destination.released(hash));
        assertEq(destination.receivedTotal(_routeId(), ASSET), credit);
        assertEq(destination.receivedAt(_routeId(), ASSET, 5), credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
        assertEq(usdc.allowance(address(destinationAdapter), address(destination)), 0);
        assertEq(destinationAdapter.parkedOf(hash).token, address(0));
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

        destinationAdapter.deliverFromProtocol(payload, address(usdc), 0);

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
        destinationAdapter.setFinalityDelay(SOURCE_CHAIN_ID, PARK_DELAY);

        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered);
        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, releasableAt);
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
        // sibling set, release NOT enabled: the immediate release reverts inside the escrow
        _setSibling();

        bytes memory reason = abi.encodeWithSelector(BridgeEscrowV2.ReleaseNotEnabled.selector, _routeId());
        vm.expectEmit(true, false, false, true, address(destinationAdapter));
        emit BridgeAdapterV2.DeliveryParkedOnRevert(hash, address(usdc), delivered, 4 * HOUR + 17, payload, reason);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered);

        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, 4 * HOUR + 17);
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
        _setSibling();
        destinationAdapter.setFinalityDelay(SOURCE_CHAIN_ID, PARK_DELAY);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered);
        vm.warp(uint256(releasableAt) + 1);

        // release still not enabled: the releaseParked call reverts and must leave the record untouched
        vm.expectPartialRevert(BridgeEscrowV2.ReleaseNotEnabled.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);

        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, releasableAt);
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

        _wireDestination();
        usdc.mint(address(destinationAdapter), 2 * delivered);

        // replay of a parked delivery
        destinationAdapter.setFinalityDelay(SOURCE_CHAIN_ID, PARK_DELAY);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered);
        vm.expectPartialRevert(BridgeAdapterV2.AlreadyDelivered.selector);
        destinationAdapter.deliverFromProtocol(payload, address(usdc), delivered);
        assertEq(destinationAdapter.parkedOf(hash).amount, delivered);

        // replay of an already-released delivery: the adapter guard refuses it before the escrow does, so it
        // cannot park funds whose release would revert forever
        destinationAdapter.setFinalityDelay(SOURCE_CHAIN_ID, 0);
        bytes memory payload2 = _dispatch(amount, 8);
        bytes32 hash2 = keccak256(payload2);
        vm.chainId(DESTINATION_CHAIN_ID);
        destinationAdapter.deliverFromProtocol(payload2, address(usdc), delivered);
        assertTrue(destination.released(hash2));
        vm.expectPartialRevert(BridgeAdapterV2.AlreadyDelivered.selector);
        destinationAdapter.deliverFromProtocol(payload2, address(usdc), delivered);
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

    /// R4: the base, not each concrete adapter, rejects an untrusted sender and any payload that does not match the
    /// authenticated source, this adapter, this chain or this fund — before anything can park into a release the
    /// escrow would refuse forever.
    function test_deliveryRejectsUntrustedSenderAndMismatchedPayload() public {
        bytes memory payload = _dispatch(1_000_000, 9);
        _wireDestination();
        destinationAdapter.setTrustedSibling(OTHER_SOURCE_CHAIN_ID, SIBLING_B);
        usdc.mint(address(destinationAdapter), 1_000_000);

        vm.expectPartialRevert(BridgeAdapterV2.UntrustedSource.selector);
        destinationAdapter.deliverAs(SOURCE_CHAIN_ID, SIBLING_B, payload, address(usdc), 1_000_000);
        vm.expectPartialRevert(BridgeAdapterV2.UntrustedSource.selector);
        destinationAdapter.deliverAs(FOURTH_SOURCE_CHAIN_ID, bytes32(0), payload, address(usdc), 1_000_000);

        // trusted sender of another chain relaying this chain's payload
        vm.expectPartialRevert(BridgeAdapterV2.PayloadSourceChainMismatch.selector);
        destinationAdapter.deliverAs(OTHER_SOURCE_CHAIN_ID, SIBLING_B, payload, address(usdc), 1_000_000);

        InvoiceV2Lib.Invoice memory wrongAdapter = InvoiceV2Lib.decode(payload);
        wrongAdapter.adapterId = keccak256("OTHER/v2");
        vm.expectPartialRevert(BridgeAdapterV2.PayloadAdapterIdMismatch.selector);
        destinationAdapter.deliverAs(
            SOURCE_CHAIN_ID, SIBLING, InvoiceV2Lib.encode(wrongAdapter), address(usdc), 1_000_000
        );

        InvoiceV2Lib.Invoice memory wrongFund = InvoiceV2Lib.decode(payload);
        wrongFund.fund = OUTSIDER;
        vm.expectPartialRevert(BridgeAdapterV2.PayloadFundMismatch.selector);
        destinationAdapter.deliverAs(SOURCE_CHAIN_ID, SIBLING, InvoiceV2Lib.encode(wrongFund), address(usdc), 1_000_000);

        vm.chainId(THIRD_SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeAdapterV2.PayloadDestinationChainMismatch.selector);
        destinationAdapter.deliverAs(SOURCE_CHAIN_ID, SIBLING, payload, address(usdc), 1_000_000);

        // none of the rejected deliveries left a trace, and the genuine one still releases
        vm.chainId(DESTINATION_CHAIN_ID);
        assertEq(destinationAdapter.parkedOf(keccak256(payload)).token, address(0));
        assertEq(destinationAdapter.parkedTotal(address(usdc)), 0);
        destinationAdapter.deliverAs(SOURCE_CHAIN_ID, SIBLING, payload, address(usdc), 1_000_000);
        assertTrue(destination.released(keccak256(payload)));
    }

    /// Parked funds back their records: neither a delivery that over-reports its amount nor a send can spend
    /// another delivery's parked tokens, which would make that delivery's `releaseParked` revert.
    function test_parkedFundsCannotBeSpentByAnotherDeliveryOrSend() public {
        uint256 parkedAmount = 2_000_000;
        bytes memory parked = _dispatch(parkedAmount, 10);
        bytes memory overReported = _dispatch(1_000_000, 11);
        _wireDestination();
        usdc.mint(address(destinationAdapter), parkedAmount);
        destinationAdapter.setFinalityDelay(SOURCE_CHAIN_ID, 2 * HOUR);
        destinationAdapter.deliverFromProtocol(parked, address(usdc), parkedAmount);
        assertEq(destinationAdapter.parkedTotal(address(usdc)), parkedAmount);

        // claims 1,000,000 that never arrived: the escrow would pull it out of the parked funds
        vm.expectPartialRevert(BridgeAdapterV2.UnbackedParkedFunds.selector);
        destinationAdapter.deliverFromProtocol(overReported, address(usdc), 1_000_000);

        // a send the escrow did not fund cannot be met by parked funds either
        vm.expectPartialRevert(BridgeAdapterV2.InsufficientBalance.selector);
        vm.prank(address(destination));
        destinationAdapter.send(overReported, address(usdc), 1);

        vm.warp(10 * HOUR + 17 + 2 * HOUR);
        destinationAdapter.releaseParked(parked);
        assertTrue(destination.released(keccak256(parked)));
        assertEq(destinationAdapter.parkedTotal(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
    }

    /// Native fee value the concrete send did not spend goes back to the fund within the dispatch; nothing stays on
    /// the adapter.
    function test_sendRefundsUnspentNativeValueToTheFund() public {
        uint256 amount = 1_000_000;
        uint256 value = 0.02 ether;
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(12 * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        vm.deal(address(this), value);

        source.dispatch{value: value}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        assertEq(address(this).balance, value, "all unspent value refunded");
        assertEq(address(sourceAdapter).balance, 0);
        assertEq(address(source).balance, 0);
    }

    /// Stargate pools pull `_sd2ld(_ld2sd(amount))` and leave the rounding dust on the adapter; the escrow booked
    /// credit on the dust-free quoted amount, so the unpulled remainder returns to the fund instead of stranding
    /// outside every counter (R5: the adapter has no other exit).
    function test_sendReturnsTheUnpulledRemainderToTheFund() public {
        uint256 amount = 1_000_000;
        uint256 spent = 900_000;
        sourceAdapter.setSendSpent(spent);
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(13 * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        uint256 fundBefore = usdc.balanceOf(address(this));

        vm.expectEmit(true, false, false, true, address(sourceAdapter));
        emit BridgeAdapterV2.SendRemainderReturned(address(usdc), amount - spent);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        assertEq(usdc.balanceOf(address(sourceAdapter)), 0, "no remainder stranded on the adapter");
        // the fund paid `amount` and got `amount - spent` back: it keeps the unpulled dust of its own payment
        assertEq(usdc.balanceOf(address(this)), fundBefore - spent, "remainder reached the fund");
    }

    /// A concrete adapter may only draw on what its dispatch brought it: spending into the parked (or untracked)
    /// funds reverts, leaving those deliveries releasable.
    function test_sendRevertsWhenTheAdapterSpendsMoreThanDispatched() public {
        // park a delivery on the source adapter first, so there are other funds to draw on
        InvoiceV2Lib.Invoice memory parkedInvoice = InvoiceV2Lib.Invoice({
            sourceChainId: OTHER_SOURCE_CHAIN_ID,
            destinationChainId: SOURCE_CHAIN_ID,
            adapterId: ADAPTER_ID,
            fund: address(this),
            asset: ASSET,
            nonce: 999,
            epoch: 0,
            credit: 1,
            dispatchedAt: 1
        });
        bytes memory parkedPayload = InvoiceV2Lib.encode(parkedInvoice);
        vm.chainId(SOURCE_CHAIN_ID);
        sourceAdapter.setTrustedSibling(OTHER_SOURCE_CHAIN_ID, SIBLING_B);
        uint256 parkedAmount = 2_000_000;
        usdc.mint(address(sourceAdapter), parkedAmount);
        sourceAdapter.deliverFromProtocol(parkedPayload, address(usdc), parkedAmount);
        assertEq(sourceAdapter.parkedTotal(address(usdc)), parkedAmount);

        uint256 amount = 500_000;
        sourceAdapter.setSendSpent(parkedAmount + amount); // drains parked funds plus this dispatch
        vm.warp(14 * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);

        vm.expectRevert(
            abi.encodeWithSelector(BridgeAdapterV2.SendOverspent.selector, address(usdc), amount, parkedAmount + amount)
        );
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        // the whole dispatch reverted: the parked delivery is intact and no counter moved
        assertEq(sourceAdapter.parkedTotal(address(usdc)), parkedAmount);
        assertEq(source.sentTotal(_routeId(), ASSET), 0);
        assertEq(source.nonce(), 0);
    }

    /// Siblings are remote EVM adapter addresses: CCIP truncates the outbound receiver to 20 bytes, so a wider
    /// sibling could never be reached.
    function test_setTrustedSiblingRequiresAnEvmAddress() public {
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeAdapterV2.SiblingNotEvmAddress.selector);
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, bytes32(uint256(2 ** 160)));

        // the boundary value is a valid sibling
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, bytes32(uint256(type(uint160).max)));
        assertEq(destinationAdapter.trustedSibling(SOURCE_CHAIN_ID), bytes32(uint256(type(uint160).max)));
    }

    /// The escrow must exist and have code before any adapter binds to it.
    function test_constructorRejectsZeroEscrow() public {
        vm.expectPartialRevert(BridgeAdapterV2.ZeroEscrow.selector);
        new TestProtocolAdapterV2(address(0), ADAPTER_ID);
    }

    /// The fund must be able to receive the adapter's fee refund: a rejecting fund reverts the whole dispatch
    /// rather than stranding the value on the adapter.
    function test_sendRevertsWhenTheFundRejectsTheFeeRefund() public {
        vm.chainId(SOURCE_CHAIN_ID);
        NoEthFund rejectingFund = new NoEthFund();
        BridgeEscrowV2 escrow = new BridgeEscrowV2(address(rejectingFund), address(this), HOUR);
        TestProtocolAdapterV2 adapter = new TestProtocolAdapterV2(address(escrow), ADAPTER_ID);
        escrow.registerAdapter(ADAPTER_ID, address(adapter));
        escrow.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        escrow.setDispatchEligible(_routeId(), true);

        uint256 amount = 1_000_000;
        vm.deal(address(rejectingFund), 1 ether);
        usdc.mint(address(rejectingFund), amount);
        vm.prank(address(rejectingFund));
        usdc.approve(address(escrow), amount);
        vm.expectPartialRevert(BridgeAdapterV2.FeeRefundFailed.selector);
        vm.prank(address(rejectingFund));
        escrow.dispatch{value: 0.01 ether}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        assertEq(address(adapter).balance, 0, "no value stranded on the adapter");
    }

    /// A delivery without a token address has nothing to forward: the base rejects it before anything parks.
    function test_deliveryRejectsZeroToken() public {
        bytes memory payload = _dispatch(1_000_000, 15);
        _wireDestination();
        usdc.mint(address(destinationAdapter), 1_000);

        vm.expectRevert(abi.encodeWithSelector(BridgeAdapterV2.InvalidDelivery.selector, address(0), 1_000));
        destinationAdapter.deliverAs(SOURCE_CHAIN_ID, SIBLING, payload, address(0), 1_000);
        assertEq(destinationAdapter.parkedOf(keccak256(payload)).token, address(0));
        assertFalse(destination.released(keccak256(payload)));
    }

    /// A fee switch turned on after registration makes the escrow's pull from the adapter debit `amount + fee`:
    /// releasing one parked claim must roll back rather than leave the other claim unbacked.
    function test_releaseParkedRollsBackWhenATransferFeeWouldUnbackTheOtherClaim() public {
        SenderFeeToken token = _registerFeeToken();
        uint256 amount = 1_000_000;
        bytes memory first = _dispatchToken(token, amount, 30);
        bytes memory second = _dispatchToken(token, amount, 31);
        _wireDestination();
        destinationAdapter.setFinalityDelay(SOURCE_CHAIN_ID, 2 * HOUR);
        token.mint(address(destinationAdapter), 2 * amount);
        destinationAdapter.deliverFromProtocol(first, address(token), amount);
        destinationAdapter.deliverFromProtocol(second, address(token), amount);
        assertEq(destinationAdapter.parkedTotal(address(token)), 2 * amount);

        vm.warp(31 * HOUR + 17 + 2 * HOUR + 1);
        token.setFee(100_000);
        vm.expectPartialRevert(BridgeAdapterV2.UnbackedParkedFunds.selector);
        destinationAdapter.releaseParked(first);
        // rolled back: both claims stay parked and fully backed
        assertEq(destinationAdapter.parkedOf(keccak256(first)).amount, amount);
        assertEq(destinationAdapter.parkedTotal(address(token)), 2 * amount);
        assertEq(token.balanceOf(address(destinationAdapter)), 2 * amount);

        // once the fee is off again the same delivery releases
        token.setFee(0);
        destinationAdapter.releaseParked(first);
        assertTrue(destination.released(keccak256(first)));
    }

    /// The same fee switch on the dispatch side: refunding the unpulled remainder debits `remainder + fee`, which
    /// must not come out of a delivery parked on this adapter.
    function test_sendRemainderRefundRevertsWhenATransferFeeWouldUnbackParkedFunds() public {
        SenderFeeToken token = _registerFeeToken();
        // park a delivery of the fee token on the source adapter: its release reverts (no route back is
        // registered), so it parks
        bytes memory parkedPayload = InvoiceV2Lib.encode(
            InvoiceV2Lib.Invoice({
                sourceChainId: OTHER_SOURCE_CHAIN_ID,
                destinationChainId: SOURCE_CHAIN_ID,
                adapterId: ADAPTER_ID,
                fund: address(this),
                asset: FEE_ASSET,
                nonce: 998,
                epoch: 0,
                credit: 1,
                dispatchedAt: 1
            })
        );
        vm.chainId(SOURCE_CHAIN_ID);
        sourceAdapter.setTrustedSibling(OTHER_SOURCE_CHAIN_ID, SIBLING_B);
        uint256 parkedAmount = 2_000_000;
        token.mint(address(sourceAdapter), parkedAmount);
        sourceAdapter.deliverFromProtocol(parkedPayload, address(token), parkedAmount);
        assertEq(sourceAdapter.parkedTotal(address(token)), parkedAmount);

        // the protocol pulls 900,000 of 1,000,000, then the fee switches on before the 100,000 refund
        uint256 amount = 1_000_000;
        sourceAdapter.setSendSpent(900_000);
        sourceAdapter.armFee(150_000);
        vm.warp(40 * HOUR + 17);
        token.mint(address(this), amount);
        token.approve(address(source), amount);
        vm.expectPartialRevert(BridgeAdapterV2.UnbackedParkedFunds.selector);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, FEE_ASSET, amount);

        assertEq(sourceAdapter.parkedTotal(address(token)), parkedAmount);
        assertEq(token.balanceOf(address(sourceAdapter)), parkedAmount);
    }

    /// The test contract is the fund; it receives fee refunds.
    receive() external payable {}

    function _setSibling() internal {
        vm.chainId(DESTINATION_CHAIN_ID);
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, SIBLING);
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

    bytes32 internal constant FEE_ASSET = keccak256("SFT");

    /// @dev Registers a fresh fee-switch token on the test route under its own asset key, at both ends.
    function _registerFeeToken() internal returns (SenderFeeToken token) {
        token = new SenderFeeToken();
        uint256 originalChainId = vm.getChainId();
        vm.chainId(SOURCE_CHAIN_ID);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, FEE_ASSET, address(token));
        vm.chainId(DESTINATION_CHAIN_ID);
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, FEE_ASSET, address(token));
        vm.chainId(originalChainId);
    }

    /// @dev `_dispatch` for the fee-switch token (fee off during the dispatch itself).
    function _dispatchToken(SenderFeeToken token, uint256 amount, uint64 epoch) internal returns (bytes memory) {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(uint256(epoch) * HOUR + 17);
        token.mint(address(this), amount);
        token.approve(address(source), amount);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, FEE_ASSET, amount);
        return sourceAdapter.lastPayload();
    }
}
