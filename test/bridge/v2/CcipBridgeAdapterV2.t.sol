// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {BridgeAdapterV2} from "src/bridge/v2/BridgeAdapterV2.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {IBridgeEscrowV2} from "src/bridge/v2/interfaces/IBridgeEscrowV2.sol";
import {CcipBridgeAdapterV2} from "src/bridge/v2/adapters/CcipBridgeAdapterV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {IAny2EVMMessageReceiver} from "@chainlink/src/v0.8/ccip/interfaces/IAny2EVMMessageReceiver.sol";
import {Client} from "@chainlink/src/v0.8/ccip/libraries/Client.sol";

/// @dev Stands in for the chain's CCIP Router (contract 0.8/ccip/Router.sol): `getFee` returns a fixed fee and
///      `ccipSend` pulls the approved tokens exactly as the real router does (`safeTransferFrom(msg.sender, pool,
///      amount)`, one call per token amount) and records the message it was given. Inbound deliveries reach the
///      adapter by pranking this contract — the way the real router delivers `ccipReceive`.
contract MockCcipRouter {
    uint256 public fee;

    uint64 public lastSelector;
    address public lastSender;
    uint256 public lastMsgValue;
    bytes public lastReceiver;
    bytes public lastData;
    address public lastFeeToken;
    bytes public lastExtraArgs;
    uint256 public lastTokenAmountCount;
    mapping(uint256 => Client.EVMTokenAmount) public lastTokenAmount;

    function setFee(uint256 fee_) external {
        fee = fee_;
    }

    /// @dev Mirrors the real router's live lane check: only lanes the mock was told about count as supported.
    mapping(uint64 => bool) internal _supported;

    function isChainSupported(uint64 destinationChainSelector) external view returns (bool) {
        return _supported[destinationChainSelector];
    }

    function setSupported(uint64 destinationChainSelector, bool on) external {
        _supported[destinationChainSelector] = on;
    }

    function getFee(uint64, Client.EVM2AnyMessage memory) external view returns (uint256) {
        return fee;
    }

    /// @dev Mirrors the real router's token pull exactly: from the caller (the adapter) for the message's amounts.
    function ccipSend(uint64 destinationChainSelector, Client.EVM2AnyMessage calldata message)
        external
        payable
        returns (bytes32)
    {
        lastSelector = destinationChainSelector;
        lastSender = msg.sender;
        lastMsgValue = msg.value;
        lastReceiver = message.receiver;
        lastData = message.data;
        lastFeeToken = message.feeToken;
        lastExtraArgs = message.extraArgs;
        lastTokenAmountCount = message.tokenAmounts.length;
        for (uint256 i; i < message.tokenAmounts.length; ++i) {
            IERC20(message.tokenAmounts[i].token)
                .transferFrom(msg.sender, address(this), message.tokenAmounts[i].amount);
            lastTokenAmount[i] = message.tokenAmounts[i];
        }
        return keccak256(abi.encode(destinationChainSelector, msg.sender, message.data));
    }
}

contract CcipBridgeAdapterV2Test is Test {
    /// @dev The test contract is the escrow's fund and must accept the adapter's excess-value refund like a real
    ///      fund Safe does.
    receive() external payable {}
    uint64 internal constant SOURCE_CHAIN_ID = 11_111;
    uint64 internal constant DESTINATION_CHAIN_ID = 22_222;
    uint64 internal constant OTHER_CHAIN_ID = 33_333; // in the adapter's tables, no sibling set
    uint64 internal constant UNMAPPED_CHAIN_ID = 44_444; // not in the adapter's tables at all
    uint64 internal constant HOUR = 3_600;
    uint64 internal constant DELAYED_FINALITY = 900;
    uint64 internal constant SOURCE_SELECTOR = 111;
    uint64 internal constant DESTINATION_SELECTOR = 222;
    uint64 internal constant OTHER_SELECTOR = 333;
    bytes32 internal constant ADAPTER_ID = keccak256("CCIP/v2");
    bytes32 internal constant ASSET = keccak256("USDC");
    address internal constant OUTSIDER = address(0xBEEF);

    Mock_ERC20 internal usdc;
    Mock_ERC20 internal weth;
    MockCcipRouter internal sourceRouter;
    MockCcipRouter internal destinationRouter;
    BridgeEscrowV2 internal source;
    CcipBridgeAdapterV2 internal sourceAdapter;
    BridgeEscrowV2 internal destination;
    CcipBridgeAdapterV2 internal destinationAdapter; // finalityDelay[SOURCE_CHAIN_ID] = 0
    BridgeEscrowV2 internal destinationDelayed;
    CcipBridgeAdapterV2 internal destinationDelayedAdapter; // finalityDelay[SOURCE_CHAIN_ID] = DELAYED_FINALITY

    function setUp() public {
        usdc = new Mock_ERC20("USDC", 6);
        weth = new Mock_ERC20("WETH", 18);
        sourceRouter = new MockCcipRouter();
        destinationRouter = new MockCcipRouter();
        // the constructor's live lane check reads `isChainSupported` for every configured remote chain
        sourceRouter.setSupported(SOURCE_SELECTOR, true);
        sourceRouter.setSupported(DESTINATION_SELECTOR, true);
        sourceRouter.setSupported(OTHER_SELECTOR, true);
        destinationRouter.setSupported(SOURCE_SELECTOR, true);
        destinationRouter.setSupported(DESTINATION_SELECTOR, true);
        destinationRouter.setSupported(OTHER_SELECTOR, true);

        vm.chainId(SOURCE_CHAIN_ID);
        source = new BridgeEscrowV2(address(this), address(this), HOUR);
        sourceAdapter =
            new CcipBridgeAdapterV2(address(source), address(sourceRouter), _chains(), _selectors(), _delays(1));
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        source.registerRoute(SOURCE_CHAIN_ID, OTHER_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        source.registerRoute(SOURCE_CHAIN_ID, UNMAPPED_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        source.setDispatchEligible(_sourceRouteId(DESTINATION_CHAIN_ID), true);
        source.setDispatchEligible(_sourceRouteId(OTHER_CHAIN_ID), true);
        source.setDispatchEligible(_sourceRouteId(UNMAPPED_CHAIN_ID), true);

        vm.chainId(DESTINATION_CHAIN_ID);
        destination = new BridgeEscrowV2(address(this), address(this), HOUR);
        destinationAdapter = new CcipBridgeAdapterV2(
            address(destination), address(destinationRouter), _chains(), _selectors(), _delays(1)
        );
        destination.registerAdapter(ADAPTER_ID, address(destinationAdapter));
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(sourceAdapter)))));
        destination.enableRelease(_routeId());

        destinationDelayed = new BridgeEscrowV2(address(this), address(this), HOUR);
        destinationDelayedAdapter = new CcipBridgeAdapterV2(
            address(destinationDelayed), address(destinationRouter), _chains(), _selectors(), _delays(DELAYED_FINALITY)
        );
        destinationDelayed.registerAdapter(ADAPTER_ID, address(destinationDelayedAdapter));
        destinationDelayed.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        destinationDelayedAdapter.setTrustedSibling(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(sourceAdapter)))));
        destinationDelayed.enableRelease(_routeId());

        // The source adapter's outbound sibling: the destination adapter's address widened to bytes32. Set here
        // once; tests that exercise an unset or unknown sibling use OTHER_CHAIN_ID / UNMAPPED_CHAIN_ID.
        sourceAdapter.setTrustedSibling(DESTINATION_CHAIN_ID, bytes32(uint256(uint160(address(destinationAdapter)))));

        // Foundry does not reset `vm.chainId` between tests of a suite: every test and helper below sets the
        // chain id it needs explicitly, so setUp leaves a deterministic one behind.
        vm.chainId(SOURCE_CHAIN_ID);
    }

    //
    // Constructor guards (R4: a mis-wired adapter is immutable and can never be repaired)
    //

    function test_constructorRejectsZeroRouter() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(CcipBridgeAdapterV2.ZeroRouter.selector);
        new CcipBridgeAdapterV2(address(source), address(0), _chains(), _selectors(), _delays(1));
    }

    function test_constructorRejectsRouterWithoutCode() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(CcipBridgeAdapterV2.RouterNotContract.selector);
        new CcipBridgeAdapterV2(address(source), OUTSIDER, _chains(), _selectors(), _delays(1));
    }

    function test_constructorRejectsConfigLengthMismatch() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint64[] memory shortDelays = new uint64[](2);
        vm.expectPartialRevert(CcipBridgeAdapterV2.ConfigLengthMismatch.selector);
        new CcipBridgeAdapterV2(address(source), address(sourceRouter), _chains(), _selectors(), shortDelays);
    }

    function test_constructorRejectsZeroChainId() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint64[] memory chains = _chains();
        chains[0] = 0;
        vm.expectPartialRevert(CcipBridgeAdapterV2.ZeroChainId.selector);
        new CcipBridgeAdapterV2(address(source), address(sourceRouter), chains, _selectors(), _delays(1));
    }

    function test_constructorRejectsZeroSelector() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint64[] memory selectors = _selectors();
        selectors[0] = 0;
        vm.expectPartialRevert(CcipBridgeAdapterV2.ZeroSelector.selector);
        new CcipBridgeAdapterV2(address(source), address(sourceRouter), _chains(), selectors, _delays(1));
    }

    function test_constructorRejectsDuplicateChainId() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint64[] memory chains = _chains();
        chains[1] = SOURCE_CHAIN_ID;
        vm.expectPartialRevert(CcipBridgeAdapterV2.DuplicateChainId.selector);
        new CcipBridgeAdapterV2(address(source), address(sourceRouter), chains, _selectors(), _delays(1));
    }

    function test_constructorRejectsDuplicateChainSelector() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint64[] memory selectors = _selectors();
        selectors[1] = SOURCE_SELECTOR;
        vm.expectPartialRevert(CcipBridgeAdapterV2.DuplicateChainSelector.selector);
        new CcipBridgeAdapterV2(address(source), address(sourceRouter), _chains(), selectors, _delays(1));
    }

    /// A selector the router has no onRamp for would strand every outbound transfer on `UnsupportedDestinationChain`.
    function test_constructorRejectsUnsupportedChainSelector() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint64[] memory chains = new uint64[](2);
        chains[0] = SOURCE_CHAIN_ID; // the local chain: receive-only, exempt from the live lane check
        chains[1] = DESTINATION_CHAIN_ID;
        uint64[] memory selectors = new uint64[](2);
        selectors[0] = SOURCE_SELECTOR;
        selectors[1] = DESTINATION_SELECTOR;
        uint64[] memory delays = new uint64[](2);
        delays[0] = 1;
        delays[1] = 1;
        MockCcipRouter emptyRouter = new MockCcipRouter();

        vm.expectPartialRevert(CcipBridgeAdapterV2.UnsupportedChainSelector.selector);
        new CcipBridgeAdapterV2(address(source), address(emptyRouter), chains, selectors, delays);

        // a supported lane constructs
        emptyRouter.setSupported(DESTINATION_SELECTOR, true);
        CcipBridgeAdapterV2 adapter =
            new CcipBridgeAdapterV2(address(source), address(emptyRouter), chains, selectors, delays);
        assertEq(adapter.chainIdToSelector(DESTINATION_CHAIN_ID), DESTINATION_SELECTOR);
        assertEq(adapter.finalityDelayOf(SOURCE_CHAIN_ID), 1);
    }

    /// The same R7 floor the Stargate constructor enforces: a zero delay would release every inbound delivery
    /// the moment it arrives, and the immutable map could never be repaired afterwards.
    function test_constructorRejectsZeroFinalityDelay() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(CcipBridgeAdapterV2.ZeroFinalityDelay.selector);
        new CcipBridgeAdapterV2(address(source), address(sourceRouter), _chains(), _selectors(), _delays(0));
    }

    //
    // quoteCredit (R1)
    //

    function test_quoteCreditIsCanonicalForSixAndEighteenDecimals() public {
        assertEq(sourceAdapter.quoteCredit(DESTINATION_CHAIN_ID, address(usdc), 1000e6), 1000e6 * 1e12);
        assertEq(sourceAdapter.quoteCredit(DESTINATION_CHAIN_ID, address(weth), 1000e18), 1000e18);

        // and the credit the escrow stores on a real dispatch is the same canonical figure
        _dispatchPayload(1000e6, 1);
        assertEq(source.sentTotal(_sourceRouteId(DESTINATION_CHAIN_ID), ASSET), 1000e6 * 1e12);
    }

    //
    // _send via a real escrow.dispatch
    //

    function test_dispatchSendsSiblingMessageWithPayloadAndExactFeeAndRefundsExcess() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint256 amount = 1000e6;
        uint256 fee = 0.01 ether;
        sourceRouter.setFee(fee);

        uint64 ts = 5 * HOUR + 17;
        vm.warp(ts);
        uint64 nonce = source.nonce() + 1;
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.Invoice({
            sourceChainId: SOURCE_CHAIN_ID,
            destinationChainId: DESTINATION_CHAIN_ID,
            adapterId: ADAPTER_ID,
            fund: address(this),
            asset: ASSET,
            nonce: nonce,
            epoch: InvoiceV2Lib.epochOf(ts, HOUR),
            credit: InvoiceV2Lib.toCanonical(amount, 6),
            dispatchedAt: ts
        });
        bytes memory payload = InvoiceV2Lib.encode(invoice);

        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        uint256 ethBefore = address(this).balance;

        // the escrow records exactly the payload the adapter is about to hand to the router
        vm.expectEmit(true, true, true, true, address(source));
        emit IBridgeEscrowV2.InvoiceDispatched(
            keccak256(payload),
            _sourceRouteId(DESTINATION_CHAIN_ID),
            ASSET,
            invoice.epoch,
            nonce,
            invoice.credit,
            address(usdc),
            amount
        );
        source.dispatch{value: fee + 777}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        assertEq(sourceRouter.lastData(), payload, "router got the escrow's payload");

        // the CCIP message: receiver = the destination adapter (the trusted sibling), one token amount, native fee
        assertEq(sourceRouter.lastReceiver(), abi.encode(address(destinationAdapter)));
        assertEq(sourceRouter.lastTokenAmountCount(), 1);
        (address sentToken, uint256 sentAmount) = sourceRouter.lastTokenAmount(0);
        assertEq(sentToken, address(usdc));
        assertEq(sentAmount, amount);
        assertEq(sourceRouter.lastFeeToken(), address(0));
        assertEq(
            sourceRouter.lastExtraArgs(),
            Client._argsToBytes(
                Client.EVMExtraArgsV2({
                    gasLimit: sourceAdapter.CCIP_DELIVERY_GAS_LIMIT(), allowOutOfOrderExecution: true
                })
            )
        );

        // the router was paid exactly the fee and the fund refunded every wei above it
        assertEq(sourceRouter.lastMsgValue(), fee);
        assertEq(sourceRouter.lastSender(), address(sourceAdapter));
        assertEq(address(this).balance, ethBefore - fee);
        assertEq(address(sourceAdapter).balance, 0);

        // exactly the amount left the adapter: the router pulled it all, the approval is reset
        assertEq(usdc.balanceOf(address(sourceRouter)), amount);
        assertEq(usdc.balanceOf(address(sourceAdapter)), 0);
        assertEq(usdc.allowance(address(sourceAdapter), address(sourceRouter)), 0);

        // R1: the counters moved by the canonical credit
        assertEq(source.sentTotal(_sourceRouteId(DESTINATION_CHAIN_ID), ASSET), invoice.credit);
        assertEq(source.sentAt(_sourceRouteId(DESTINATION_CHAIN_ID), ASSET, invoice.epoch), invoice.credit);
    }

    function test_dispatchRevertsWithoutSiblingOrSelector() public {
        vm.chainId(SOURCE_CHAIN_ID);
        // OTHER_CHAIN_ID is in the adapter's tables (selector known) but no sibling was ever set
        usdc.mint(address(this), 1000e6);
        usdc.approve(address(source), 1000e6);
        vm.expectPartialRevert(CcipBridgeAdapterV2.SiblingNotSet.selector);
        source.dispatch{value: 0}(ADAPTER_ID, OTHER_CHAIN_ID, ASSET, 1000e6);

        // a sibling can be set for a chain whose selector is unknown, but sending then reverts on the selector
        sourceAdapter.setTrustedSibling(UNMAPPED_CHAIN_ID, bytes32(uint256(uint160(address(destinationAdapter)))));
        usdc.mint(address(this), 1000e6);
        usdc.approve(address(source), 1000e6);
        vm.expectPartialRevert(CcipBridgeAdapterV2.UnknownChainId.selector);
        source.dispatch{value: 0}(ADAPTER_ID, UNMAPPED_CHAIN_ID, ASSET, 1000e6);
    }

    function test_dispatchRevertsOnInsufficientFee() public {
        vm.chainId(SOURCE_CHAIN_ID);
        uint256 amount = 1000e6;
        uint256 fee = 0.01 ether;
        sourceRouter.setFee(fee);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);

        vm.expectRevert(abi.encodeWithSelector(CcipBridgeAdapterV2.InsufficientFee.selector, fee - 1, fee));
        source.dispatch{value: fee - 1}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        // nothing moved: the escrow's dispatch reverted as a whole
        assertEq(usdc.balanceOf(address(sourceRouter)), 0);
        assertEq(source.nonce(), 0);
    }

    //
    // ccipReceive authentication (R4)
    //

    /// @dev Builds one inbound message per call: this toolchain's memory-struct assignment aliases instead of
    ///      copies, so variants must never be written through a shared copy.
    function _releaseMessage(bytes memory payload, uint256 amount, uint64 sourceChainSelector, bytes memory sender)
        internal
        view
        returns (Client.Any2EVMMessage memory message)
    {
        Client.EVMTokenAmount[] memory delivered = new Client.EVMTokenAmount[](1);
        delivered[0] = Client.EVMTokenAmount({token: address(usdc), amount: amount});
        message = Client.Any2EVMMessage({
            messageId: keccak256(payload),
            sourceChainSelector: sourceChainSelector,
            sender: sender,
            data: payload,
            destTokenAmounts: delivered
        });
    }

    function _releaseMessage(bytes memory payload, uint256 amount)
        internal
        view
        returns (Client.Any2EVMMessage memory)
    {
        return _releaseMessage(payload, amount, SOURCE_SELECTOR, abi.encode(address(sourceAdapter)));
    }

    function test_ccipReceiveRevertsWhenNotRouterOrUnknownSelectorOrUntrustedSender() public {
        bytes memory payload = _dispatchPayload(2000e6, 6);
        bytes32 hash = keccak256(payload);
        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationAdapter), 2000e6);

        vm.prank(OUTSIDER);
        vm.expectPartialRevert(CcipBridgeAdapterV2.CallerNotRouter.selector);
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6));

        vm.prank(address(destinationRouter));
        vm.expectPartialRevert(CcipBridgeAdapterV2.UnknownChainSelector.selector);
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6, 999, abi.encode(address(sourceAdapter))));

        vm.prank(address(destinationRouter));
        vm.expectRevert(
            abi.encodeWithSelector(
                BridgeAdapterV2.UntrustedSource.selector,
                SOURCE_CHAIN_ID,
                bytes32(uint256(uint160(address(destinationAdapter))))
            )
        );
        destinationAdapter.ccipReceive(
            _releaseMessage(payload, 2000e6, SOURCE_SELECTOR, abi.encode(address(destinationAdapter)))
        );

        vm.prank(address(destinationRouter));
        // abi.decode of non-address bytes: the toolchain reverts with empty data here; any revert is fine — the
        // point is that it reverts at the adapter instead of parking.
        vm.expectRevert();
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6, SOURCE_SELECTOR, hex"1234"));

        // the escrow saw nothing: no release, no booking
        assertFalse(destination.released(hash));
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
    }

    function test_ccipReceiveRevertsOnWrongTokenAmountCount() public {
        bytes memory payload = _dispatchPayload(2000e6, 6);
        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationAdapter), 2000e6 + 1);

        Client.EVMTokenAmount[] memory two = new Client.EVMTokenAmount[](2);
        two[0] = Client.EVMTokenAmount({token: address(usdc), amount: 2000e6});
        two[1] = Client.EVMTokenAmount({token: address(usdc), amount: 1});
        Client.Any2EVMMessage memory message = _releaseMessage(payload, 0);
        message.destTokenAmounts = two;

        vm.prank(address(destinationRouter));
        vm.expectRevert(abi.encodeWithSelector(CcipBridgeAdapterV2.WrongTokenAmountCount.selector, 2));
        destinationAdapter.ccipReceive(message);

        Client.Any2EVMMessage memory none = _releaseMessage(payload, 0);
        none.destTokenAmounts = new Client.EVMTokenAmount[](0);
        vm.prank(address(destinationRouter));
        vm.expectRevert(abi.encodeWithSelector(CcipBridgeAdapterV2.WrongTokenAmountCount.selector, 0));
        destinationAdapter.ccipReceive(none);

        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
    }

    //
    // ccipReceive payload-vs-lane checks (R4 defence in depth: never park what the escrow would refuse forever)
    //

    function test_ccipReceiveRevertsOnPayloadSourceChainMismatch() public {
        bytes memory payload = _mutatedPayload(6, DESTINATION_CHAIN_ID, 0, bytes32(0), address(0));
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.prank(address(destinationRouter));
        vm.expectRevert(
            abi.encodeWithSelector(
                BridgeAdapterV2.PayloadSourceChainMismatch.selector, SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID
            )
        );
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6));
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
    }

    function test_ccipReceiveRevertsOnPayloadAdapterIdMismatch() public {
        bytes memory payload = _mutatedPayload(6, 0, 0, keccak256("CCIP/v1"), address(0));
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.prank(address(destinationRouter));
        vm.expectRevert(abi.encodeWithSelector(BridgeAdapterV2.PayloadAdapterIdMismatch.selector, keccak256("CCIP/v1")));
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6));
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
    }

    function test_ccipReceiveRevertsOnPayloadDestinationChainMismatch() public {
        bytes memory payload = _mutatedPayload(6, 0, SOURCE_CHAIN_ID, bytes32(0), address(0));
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.prank(address(destinationRouter));
        vm.expectRevert(
            abi.encodeWithSelector(
                BridgeAdapterV2.PayloadDestinationChainMismatch.selector, SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID
            )
        );
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6));
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
    }

    function test_ccipReceiveRevertsOnPayloadFundMismatch() public {
        bytes memory payload = _mutatedPayload(6, 0, 0, bytes32(0), OUTSIDER);
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.prank(address(destinationRouter));
        vm.expectRevert(abi.encodeWithSelector(BridgeAdapterV2.PayloadFundMismatch.selector, OUTSIDER, address(this)));
        destinationAdapter.ccipReceive(_releaseMessage(payload, 2000e6));
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);
    }

    //
    // Delivery: immediate (after the finality delay elapsed) and parked (before it)
    //

    function test_ccipReceiveOnceTheDelayElapsedReleasesThroughTheDestinationEscrow() public {
        uint256 amount = 2000e6;
        bytes memory payload = _dispatchPayload(amount, 6);
        uint64 releasableAt = InvoiceV2Lib.decode(payload).dispatchedAt + 1; // setUp sets a 1s delay for SOURCE
        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationAdapter), amount); // CCIP delivered before calling ccipReceive
        uint256 fundBefore = usdc.balanceOf(address(this));

        vm.warp(releasableAt); // the release path: the delay has just elapsed
        vm.prank(address(destinationRouter));
        destinationAdapter.ccipReceive(_releaseMessage(payload, amount));

        assertTrue(destination.released(keccak256(payload)));
        assertEq(destination.receivedTotal(_routeId(), ASSET), InvoiceV2Lib.decode(payload).credit);
        assertEq(
            destination.receivedAt(_routeId(), ASSET, InvoiceV2Lib.decode(payload).epoch),
            InvoiceV2Lib.decode(payload).credit
        );
        assertEq(usdc.balanceOf(address(this)), fundBefore + amount);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
        assertEq(usdc.allowance(address(destinationAdapter), address(destination)), 0);
        assertEq(usdc.balanceOf(address(destination)), 0);
    }

    function test_ccipReceiveReplayReverts() public {
        uint256 amount = 2000e6;
        bytes memory payload = _dispatchPayload(amount, 6);
        uint64 releasableAt = InvoiceV2Lib.decode(payload).dispatchedAt + 1; // setUp sets a 1s delay for SOURCE
        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationAdapter), amount);

        vm.warp(releasableAt);
        vm.prank(address(destinationRouter));
        destinationAdapter.ccipReceive(_releaseMessage(payload, amount));

        vm.prank(address(destinationRouter));
        vm.expectPartialRevert(BridgeAdapterV2.AlreadyDelivered.selector);
        destinationAdapter.ccipReceive(_releaseMessage(payload, amount));
        assertEq(destination.receivedTotal(_routeId(), ASSET), InvoiceV2Lib.decode(payload).credit);
        assertEq(usdc.balanceOf(address(this)), amount); // forwarded once
    }

    function test_ccipReceiveWithPositiveDelayParksUntilReleasable() public {
        uint256 amount = 2000e6;
        bytes memory payload = _dispatchPayload(amount, 6);
        uint64 dispatchedAt = InvoiceV2Lib.decode(payload).dispatchedAt;
        uint64 releasableAt = dispatchedAt + DELAYED_FINALITY;
        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationDelayedAdapter), amount);
        bytes32 hash = keccak256(payload);

        uint256 gasBefore = gasleft();
        vm.prank(address(destinationRouter));
        destinationDelayedAdapter.ccipReceive(_releaseMessage(payload, amount));
        uint256 parkGas = gasBefore - gasleft();

        emit log_named_uint("ccipReceive park gas (unit, includes call overhead)", parkGas);
        assertTrue(
            parkGas <= destinationDelayedAdapter.CCIP_DELIVERY_GAS_LIMIT(), "parking must fit the message gas limit"
        );
        BridgeAdapterV2.Parked memory record = destinationDelayedAdapter.parkedOf(hash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, amount);
        assertEq(record.releasableAt, releasableAt);
        assertFalse(destinationDelayed.released(hash));
        assertEq(destinationDelayed.receivedTotal(_routeId(), ASSET), 0);

        vm.expectPartialRevert(BridgeAdapterV2.NotReleasableYet.selector);
        vm.prank(OUTSIDER);
        destinationDelayedAdapter.releaseParked(payload);

        vm.warp(uint256(releasableAt) + 1);
        uint256 fundBefore = usdc.balanceOf(address(this));
        vm.prank(OUTSIDER);
        destinationDelayedAdapter.releaseParked(payload);
        assertTrue(destinationDelayed.released(hash));
        assertEq(destinationDelayed.receivedTotal(_routeId(), ASSET), InvoiceV2Lib.decode(payload).credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + amount);
        assertEq(usdc.balanceOf(address(destinationDelayedAdapter)), 0);
        assertEq(usdc.allowance(address(destinationDelayedAdapter), address(destinationDelayed)), 0);
        assertEq(destinationDelayedAdapter.parkedOf(hash).token, address(0));
    }

    //
    // No setters (R4); interface support
    //

    function test_noSetterExistsForRouterSelectorsOrDelays() public {
        (bool ok,) = address(sourceAdapter).call(abi.encodeWithSignature("setRouter(address)", address(0x1)));
        assertFalse(ok, "setRouter must not exist");
        (ok,) = address(sourceAdapter).call(abi.encodeWithSignature("setChainSelectorMapping(uint64,uint64)", 1, 2));
        assertFalse(ok, "setChainSelectorMapping must not exist");
        (ok,) = address(sourceAdapter).call(abi.encodeWithSignature("setFinalityDelay(uint64,uint64)", 1, 2));
        assertFalse(ok, "setFinalityDelay must not exist");
        (ok,) = address(sourceAdapter).call(abi.encodeWithSignature("setFeeToken(address)", address(0x1)));
        assertFalse(ok, "setFeeToken must not exist");
        (ok,) = address(sourceAdapter).call(abi.encodeWithSignature("setChainExtraArgs(uint64,bytes)", 1, hex""));
        assertFalse(ok, "setChainExtraArgs must not exist");
        (ok,) = address(sourceAdapter)
            .call(
                abi.encodeWithSignature(
                    "initialize(address,address,uint64[],uint64[],uint64[])",
                    address(this),
                    address(this),
                    _chains(),
                    _selectors(),
                    _delays(1)
                )
            );
        assertFalse(ok, "initialize must not exist");

        // and the immutable configuration is unchanged
        assertEq(address(sourceAdapter.router()), address(sourceRouter));
        assertEq(sourceAdapter.chainIdToSelector(SOURCE_CHAIN_ID), SOURCE_SELECTOR);
        assertEq(sourceAdapter.selectorToChainId(SOURCE_SELECTOR), SOURCE_CHAIN_ID);
        assertEq(sourceAdapter.finalityDelayOf(SOURCE_CHAIN_ID), 1);
        assertEq(usdc.allowance(address(sourceAdapter), address(sourceRouter)), 0);
    }

    function test_supportsInterfaceAdvertisesTheReceiverInterface() public {
        assertTrue(destinationAdapter.supportsInterface(type(IAny2EVMMessageReceiver).interfaceId));
        assertTrue(destinationAdapter.supportsInterface(type(IERC165).interfaceId));
        assertFalse(destinationAdapter.supportsInterface(bytes4(0x12345678)));
    }

    //
    // Helpers
    //

    function _chains() internal pure returns (uint64[] memory chains) {
        chains = new uint64[](3);
        chains[0] = SOURCE_CHAIN_ID;
        chains[1] = DESTINATION_CHAIN_ID;
        chains[2] = OTHER_CHAIN_ID;
    }

    function _selectors() internal pure returns (uint64[] memory selectors) {
        selectors = new uint64[](3);
        selectors[0] = SOURCE_SELECTOR;
        selectors[1] = DESTINATION_SELECTOR;
        selectors[2] = OTHER_SELECTOR;
    }

    function _delays(uint64 sourceDelay) internal pure returns (uint64[] memory delays) {
        delays = new uint64[](3);
        delays[0] = sourceDelay; // per SOURCE_CHAIN_ID
        delays[1] = 1;
        delays[2] = 1;
    }

    /// @dev Dispatches through the real source escrow (fee 0) and returns the authenticated payload, rebuilt from
    ///      the invoice fields the escrow's state and the dispatch timestamp pin down.
    function _dispatchPayload(uint256 amount, uint64 epoch) internal returns (bytes memory payload) {
        vm.chainId(SOURCE_CHAIN_ID);
        sourceRouter.setFee(0);
        uint64 ts = uint64(epoch) * HOUR + 17;
        vm.warp(ts);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        source.dispatch{value: 0}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.Invoice({
            sourceChainId: SOURCE_CHAIN_ID,
            destinationChainId: DESTINATION_CHAIN_ID,
            adapterId: ADAPTER_ID,
            fund: address(this),
            asset: ASSET,
            nonce: source.nonce(),
            epoch: epoch,
            credit: InvoiceV2Lib.toCanonical(amount, 6),
            dispatchedAt: ts
        });
        payload = InvoiceV2Lib.encode(invoice);
    }

    /// @dev A payload with one field mutated away from what a real dispatch produced; `0` leaves a field alone.
    function _mutatedPayload(
        uint64 epoch,
        uint64 sourceChainId,
        uint64 destinationChainId,
        bytes32 adapterId,
        address fund
    ) internal returns (bytes memory payload) {
        payload = _dispatchPayload(2000e6, epoch);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        if (sourceChainId != 0) invoice.sourceChainId = sourceChainId;
        if (destinationChainId != 0) invoice.destinationChainId = destinationChainId;
        if (adapterId != bytes32(0)) invoice.adapterId = adapterId;
        if (fund != address(0)) invoice.fund = fund;
        payload = InvoiceV2Lib.encode(invoice);
    }

    function _routeId() internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
    }

    function _sourceRouteId(uint64 destinationChainId) internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(SOURCE_CHAIN_ID, destinationChainId, ADAPTER_ID);
    }
}
