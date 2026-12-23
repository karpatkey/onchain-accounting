// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {BridgeAdapterV2} from "src/bridge/v2/BridgeAdapterV2.sol";
import {CcipBridgeAdapterV2} from "src/bridge/v2/adapters/CcipBridgeAdapterV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {Client} from "@chainlink/src/v0.8/ccip/libraries/Client.sol";

/// @title CcipBridgeAdapterV2ForkTest
/// @notice Fork test for the v2 CCIP adapter against the real mainnet CCIP Router: dispatch through the genuine
///      router (real `getFee`, real `ccipSend` of USDC to Arbitrum's selector), then simulate the destination leg
///      on the same fork (`vm.chainId`, a second escrow + adapter, the real Router pranked as `ccipReceive`).
/// @dev CCIP gives no offline way to deliver a genuine cross-chain message, so the destination call is pranked —
///      but the router address, the source selector and the message are the real ones the OffRamp would deliver,
///      and the outbound side runs the genuine router end to end.
contract CcipBridgeAdapterV2ForkTest is TestEnvConfigurator {
    // Mainnet CCIP Router. Source: script/config/chains/1.json + Chainlink docs (also the legacy fork test).
    address public constant CCIP_ROUTER_MAINNET = 0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D;

    // CCIP chain selectors (mainnet). Source: Chainlink CCIP directory; also CcipBridgeAdapter.initialize.
    uint64 public constant ETHEREUM_SELECTOR = 5009297550715157269;
    uint64 public constant ARBITRUM_SELECTOR = 4949039107694359620;
    uint64 public constant BASE_SELECTOR = 15971525489660198786;

    uint64 public constant ETHEREUM_CHAIN_ID = 1;
    uint64 public constant ARBITRUM_CHAIN_ID = 42_161;
    uint64 public constant BASE_CHAIN_ID = 8_453;

    address public constant MAINNET_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    bytes32 public constant CCIP_ID = keccak256("CCIP/v2");
    bytes32 public constant ASSET = keccak256("USDC");
    uint64 public constant HOUR = 3_600;
    uint256 public constant AMOUNT = 1000e6;

    // From IBridgeEscrowV2 (3 indexed parameters).
    bytes32 public constant INVOICE_DISPATCHED_TOPIC =
        keccak256("InvoiceDispatched(bytes32,bytes32,bytes32,uint64,uint64,uint256,address,uint256)");

    address public fund;
    BridgeEscrowV2 public sourceEscrow;
    CcipBridgeAdapterV2 public sourceAdapter;
    BridgeEscrowV2 public destinationEscrow;
    CcipBridgeAdapterV2 public destinationAdapter;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"));
        vm.chainId(ETHEREUM_CHAIN_ID);
        fund = makeAddr("fund");
        address governance = address(this);

        uint64[] memory chains = new uint64[](3);
        chains[0] = ETHEREUM_CHAIN_ID;
        chains[1] = ARBITRUM_CHAIN_ID;
        chains[2] = BASE_CHAIN_ID;
        uint64[] memory selectors = new uint64[](3);
        selectors[0] = ETHEREUM_SELECTOR;
        selectors[1] = ARBITRUM_SELECTOR;
        selectors[2] = BASE_SELECTOR;
        // 1s here so the fixtures exercise the release path right after the delay; the deployment itself passes
        // non-zero delays equal to Stargate's per-source delays (CCIP_FINALITY.md). Zero is refused by the
        // constructor (the same R7 floor Stargate enforces), so a tiny positive delay stands in for "final".
        uint64[] memory delays = new uint64[](3);
        delays[0] = 1;
        delays[1] = 1;
        delays[2] = 1;

        sourceEscrow = new BridgeEscrowV2(fund, governance, HOUR);
        sourceAdapter = new CcipBridgeAdapterV2(address(sourceEscrow), CCIP_ROUTER_MAINNET, chains, selectors, delays);
        sourceEscrow.registerAdapter(CCIP_ID, address(sourceAdapter));
        sourceEscrow.registerRoute(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, MAINNET_USDC);
        sourceEscrow.setDispatchEligible(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID), true);

        // The destination (Arbitrum) simulated on the same fork: second escrow + adapter under vm.chainId. The
        // simulated adapter reuses the Ethereum router (the only real one on this fork), and the constructor's
        // live lane check exempts the router's own chain as receive-only — so build the adapter while the fork is
        // on Ethereum, then wire the destination escrow under Arbitrum's chain id as before.
        vm.chainId(ARBITRUM_CHAIN_ID);
        destinationEscrow = new BridgeEscrowV2(fund, governance, HOUR);
        vm.chainId(ETHEREUM_CHAIN_ID);
        destinationAdapter =
            new CcipBridgeAdapterV2(address(destinationEscrow), CCIP_ROUTER_MAINNET, chains, selectors, delays);
        vm.chainId(ARBITRUM_CHAIN_ID);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationAdapter));
        destinationEscrow.registerRoute(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, MAINNET_USDC);
        destinationAdapter.setTrustedSibling(ETHEREUM_CHAIN_ID, bytes32(uint256(uint160(address(sourceAdapter)))));
        destinationEscrow.enableRelease(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID));
        vm.chainId(ETHEREUM_CHAIN_ID);

        sourceAdapter.setTrustedSibling(ARBITRUM_CHAIN_ID, bytes32(uint256(uint160(address(destinationAdapter)))));
    }

    /// @notice One transfer end to end: real router send of USDC to Arbitrum's selector, then the destination leg
    ///      on the same fork. Counters agree on both escrows; nothing lingers on the adapters.
    /// @dev The dispatch is funded generously (1 ether) instead of a pre-quoted fee: the fee the real router
    ///      charges for the actual payload-carrying message is measured from the fund's balance (the adapter
    ///      refunds every wei above the fee), which also exercises the refund path against the real router.
    function testFork_ccip_dispatchThroughRealRouterAndReceiveOnSimulatedArbitrum() public {
        deal(MAINNET_USDC, fund, AMOUNT);
        deal(fund, 2 ether);
        vm.startPrank(fund);
        IERC20(MAINNET_USDC).approve(address(sourceEscrow), AMOUNT);
        vm.stopPrank();

        bytes memory payload = _dispatch(1 ether);
        uint256 realFee = 2 ether - fund.balance;
        assertTrue(realFee > 0 && realFee < 1 ether, "the fund paid a sane real fee");

        // the router pulled exactly the amount; no standing approval on the adapter
        assertEq(IERC20(MAINNET_USDC).balanceOf(address(sourceAdapter)), 0);
        assertEq(IERC20(MAINNET_USDC).allowance(address(sourceAdapter), CCIP_ROUTER_MAINNET), 0);

        uint256 credit = InvoiceV2Lib.decode(payload).credit;
        assertEq(
            sourceEscrow.sentTotal(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID), ASSET), credit
        );

        // ---- destination leg, simulated on the same fork ----
        vm.chainId(ARBITRUM_CHAIN_ID);
        deal(MAINNET_USDC, address(destinationAdapter), AMOUNT); // CCIP delivered to the receiver before ccipReceive
        vm.warp(uint256(InvoiceV2Lib.decode(payload).dispatchedAt) + 1); // the setUp's 1s delay has just elapsed
        uint256 gasBefore = gasleft();
        vm.prank(CCIP_ROUTER_MAINNET);
        destinationAdapter.ccipReceive(_inboundMessage(payload, AMOUNT));
        uint256 deliveryGas = gasBefore - gasleft();
        // the measured delivery must fit the gas limit the message requests; the fork measurement feeds the
        // constant's margin (CCIP_FINALITY.md)
        assertTrue(deliveryGas <= destinationAdapter.CCIP_DELIVERY_GAS_LIMIT(), "delivery gas within the limit");
        emit log_named_uint("ccipReceive delivery gas (fork, release after the delay)", deliveryGas);

        assertEq(IERC20(MAINNET_USDC).balanceOf(fund), AMOUNT, "fund received the bridged USDC");
        assertEq(IERC20(MAINNET_USDC).balanceOf(address(destinationAdapter)), 0);
        assertEq(IERC20(MAINNET_USDC).allowance(address(destinationAdapter), address(destinationEscrow)), 0);
        assertEq(
            destinationEscrow.receivedTotal(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID), ASSET),
            credit,
            "destination booked the payload credit"
        );
        assertEq(
            destinationEscrow.receivedTotal(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID), ASSET),
            sourceEscrow.sentTotal(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID), ASSET),
            "counters agree on both escrows"
        );
    }

    /// @notice The genuine router path authenticates: anyone else calling `ccipReceive` reverts, and a message
    ///      whose sender is not the trusted sibling reverts even from the router.
    function testFork_ccipReceive_revertsWhenNotRouterOrUntrusted() public {
        deal(MAINNET_USDC, fund, AMOUNT);
        deal(fund, 1 ether);
        vm.prank(fund);
        IERC20(MAINNET_USDC).approve(address(sourceEscrow), AMOUNT);

        bytes memory payload = _dispatch(1 ether);
        Client.Any2EVMMessage memory message = _inboundMessage(payload, AMOUNT);
        vm.chainId(ARBITRUM_CHAIN_ID);
        deal(MAINNET_USDC, address(destinationAdapter), AMOUNT);

        vm.prank(fund);
        vm.expectPartialRevert(CcipBridgeAdapterV2.CallerNotRouter.selector);
        destinationAdapter.ccipReceive(message);

        message.sender = abi.encode(address(destinationAdapter));
        vm.prank(CCIP_ROUTER_MAINNET);
        vm.expectRevert(
            abi.encodeWithSelector(
                BridgeAdapterV2.UntrustedSource.selector,
                ETHEREUM_CHAIN_ID,
                bytes32(uint256(uint160(address(destinationAdapter))))
            )
        );
        destinationAdapter.ccipReceive(message);

        assertEq(
            destinationEscrow.receivedTotal(InvoiceV2Lib.routeId(ETHEREUM_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID), ASSET),
            0,
            "nothing booked"
        );
    }

    /// @dev Dispatches through the real escrow (real router fee paid by the fund) and returns the authenticated
    ///      payload, reconstructed from the escrow's state and cross-checked against the emitted invoice hash.
    function _dispatch(uint256 value) internal returns (bytes memory payload) {
        vm.recordLogs();
        uint256 dispatchedAt = block.timestamp;
        vm.prank(fund);
        sourceEscrow.dispatch{value: value}(CCIP_ID, ARBITRUM_CHAIN_ID, ASSET, AMOUNT);

        bytes32 invoiceHash = _dispatchedInvoiceHash();
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.Invoice({
            sourceChainId: ETHEREUM_CHAIN_ID,
            destinationChainId: ARBITRUM_CHAIN_ID,
            adapterId: CCIP_ID,
            fund: fund,
            asset: ASSET,
            nonce: sourceEscrow.nonce(),
            epoch: InvoiceV2Lib.epochOf(uint64(dispatchedAt), HOUR),
            credit: InvoiceV2Lib.toCanonical(AMOUNT, 6),
            dispatchedAt: uint64(dispatchedAt)
        });
        payload = InvoiceV2Lib.encode(invoice);
        assertEq(keccak256(payload), invoiceHash, "rebuilt payload matches the escrow's invoice hash");
    }

    /// @dev The invoice hash the escrow emitted at dispatch (the first matching log on the source escrow).
    function _dispatchedInvoiceHash() internal view returns (bytes32 invoiceHash) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(sourceEscrow) && logs[i].topics[0] == INVOICE_DISPATCHED_TOPIC) {
                return logs[i].topics[1];
            }
        }
        revert("no InvoiceDispatched event");
    }

    /// @dev The Any2EVMMessage the real OffRamp would deliver: real router address pranked, Ethereum as the
    ///      authenticated source chain, the source adapter as the authenticated sender.
    function _inboundMessage(bytes memory payload, uint256 amount)
        internal
        view
        returns (Client.Any2EVMMessage memory message)
    {
        Client.EVMTokenAmount[] memory delivered = new Client.EVMTokenAmount[](1);
        delivered[0] = Client.EVMTokenAmount({token: MAINNET_USDC, amount: amount});
        message = Client.Any2EVMMessage({
            messageId: keccak256(payload),
            sourceChainSelector: ETHEREUM_SELECTOR,
            sender: abi.encode(address(sourceAdapter)),
            data: payload,
            destTokenAmounts: delivered
        });
    }
}
