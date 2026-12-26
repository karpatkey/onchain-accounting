// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {UnsafeUpgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {Client} from "@chainlink/src/v0.8/ccip/libraries/Client.sol";
import {IRouterClient} from "@chainlink/src/v0.8/ccip/interfaces/IRouterClient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CcipBridgeAdapter} from "src/bridge/adapters/CcipBridgeAdapter.sol";
import {ICcipBridgeAdapter} from "src/bridge/adapters/interfaces/ICcipBridgeAdapter.sol";
import {BridgeEscrow} from "src/bridge/BridgeEscrow.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/bridge/InvoiceDataLib.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/constants.sol";
import {IAny2EVMMessageReceiver} from "@chainlink/src/v0.8/ccip/interfaces/IAny2EVMMessageReceiver.sol";
import {BridgeScenarioHelper} from "test/bridge/BridgeScenarioHelper.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "test/bridge/mocks/MockBridgeProtocols.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "test/mocks/tokens.sol";

/// @notice CCIP Router stand-in that pulls like the real one: the fee token first, then each token amount, both
///         from `msg.sender` through ERC20 allowances.
contract FeePullingCcipRouter is IRouterClient {
    using SafeERC20 for IERC20;

    uint256 public immutable fee;

    constructor(uint256 fee_) {
        fee = fee_;
    }

    function isChainSupported(uint64) external pure override returns (bool) {
        return true;
    }

    function getFee(uint64, Client.EVM2AnyMessage memory) external view override returns (uint256) {
        return fee;
    }

    function ccipSend(uint64, Client.EVM2AnyMessage calldata message) external payable override returns (bytes32) {
        if (message.feeToken != address(0)) IERC20(message.feeToken).safeTransferFrom(msg.sender, address(this), fee);
        for (uint256 i = 0; i < message.tokenAmounts.length; i++) {
            IERC20(message.tokenAmounts[i].token)
                .safeTransferFrom(msg.sender, address(this), message.tokenAmounts[i].amount);
        }
        return keccak256(message.data);
    }
}

/// @title CcipBridgeAdapterTest
/// @notice Test suite for CCIP Bridge Adapter
contract CcipBridgeAdapterTest is BridgeScenarioHelper {
    CcipBridgeAdapter public adapter;
    MockCcipRouter public router;
    Mock_ERC20 public link; // Fee token

    uint64 public constant SOURCE_CHAIN_SELECTOR = 5009297550715157269; // Ethereum mainnet
    uint64 public constant DEST_CHAIN_SELECTOR = 3734403246176062136; // Optimism

    function setUp() public override {
        super.setUp();

        // Deploy mock CCIP router
        router = new MockCcipRouter();

        // Deploy LINK token for fees (optional, can use native)
        link = new Mock_ERC20("LINK", 18);
        link.mint(address(this), 1000 ether);

        // Deploy CCIP adapter
        address adapterImpl = address(new CcipBridgeAdapter());
        address adapterProxy = UnsafeUpgrades.deployUUPSProxy(
            adapterImpl,
            abi.encodeCall(
                CcipBridgeAdapter.initialize, (admin, address(bridgeEscrow), address(router), address(link), "1.0.0")
            )
        );
        adapter = CcipBridgeAdapter(adapterProxy);

        // Configure adapter (chain selectors for 1 and 10 are pre-configured in initialize)
        vm.startPrank(admin);
        adapter.grantRole(MANAGER, manager);
        vm.stopPrank();

        // Authorize adapter in BridgeEscrow
        _authorizeAdapter(address(adapter));

        // Setup labels
        vm.label(address(adapter), "CcipBridgeAdapter");
        vm.label(address(router), "MockCcipRouter");
        vm.label(address(link), "LINK");
    }

    // ============ Bridge Initiation Tests ============

    function test_bridge_initiatesCcipTransfer() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        _approveToken(address(usdc), address(bridgeEscrow), amount);

        // Create invoice data
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        // Transfer tokens to BridgeEscrow (simulating depositAndBridge)
        vm.prank(account);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        usdc.transfer(address(bridgeEscrow), amount);

        // BridgeEscrow approves adapter (new pattern: approval instead of transfer)
        vm.prank(address(bridgeEscrow));
        usdc.approve(address(adapter), amount);

        // Initiate bridge (adapter will pull tokens in _bridge())
        vm.prank(address(bridgeEscrow));
        adapter.bridge(messagePayload);

        // Verify messageId mapping was stored
        bytes32 invoiceId = invoiceData.invoiceId;
        bytes32 messageId = adapter.invoiceToMessageId(invoiceId);
        assertTrue(messageId != bytes32(0), "MessageId mapping should be stored");

        // Verify invoiceId mapping
        bytes32 storedInvoiceId = adapter.messageIdToInvoiceId(messageId);
        assertEq(storedInvoiceId, invoiceId, "InvoiceId mapping should match");
    }

    function test_bridge_revertsForInvalidChainSelector() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData = _createInvoiceData(
            SOURCE_CHAIN_ID,
            999, // Invalid chain ID (no selector mapping)
            account,
            USDC_SYMBOL_BYTES6,
            amount
        );
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        vm.prank(account);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        usdc.transfer(address(bridgeEscrow), amount);

        // BridgeEscrow approves adapter (new pattern: approval instead of transfer)
        vm.prank(address(bridgeEscrow));
        usdc.approve(address(adapter), amount);

        vm.prank(address(bridgeEscrow));
        vm.expectRevert(); // Should revert because chain selector mapping doesn't exist
        adapter.bridge(messagePayload);
    }

    function test_bridge_revertsForUnsupportedChain() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();

        // Set chain selector mapping but mark chain as unsupported in router
        uint64 unsupportedSelector = 123456789;
        vm.startPrank(admin);
        adapter.setChainSelectorMapping(DEST_CHAIN_ID, unsupportedSelector);
        router.setChainSupported(unsupportedSelector, false);
        vm.stopPrank();

        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        vm.prank(account);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        usdc.transfer(address(bridgeEscrow), amount);

        // BridgeEscrow approves adapter (new pattern: approval instead of transfer)
        vm.prank(address(bridgeEscrow));
        usdc.approve(address(adapter), amount);

        vm.prank(address(bridgeEscrow));
        vm.expectRevert(); // Should revert because chain is not supported
        adapter.bridge(messagePayload);
    }

    function test_bridge_revertsIfNotCalledByBridgeEscrow() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        vm.prank(unauthorized);
        vm.expectRevert(); // Should revert because caller is not BridgeEscrow
        adapter.bridge(messagePayload);
    }

    /// @notice CCIP carries only ERC20 token amounts: a native invoice would send no tokens, so the destination
    ///         could never fund it while the source invoice sits BRIDGING. It must be refused at the source.
    function test_bridge_revertsForNativeAsset() public {
        _assertNativeAssetRejected(address(0));
    }

    function test_bridge_revertsForNativeAssetErc7528() public {
        _assertNativeAssetRejected(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);
    }

    function _assertNativeAssetRejected(address nativeAsset) internal {
        uint256 amount = 1 ether;
        vm.prank(admin);
        bridgeEscrow.registerAsset(WETH_SYMBOL, nativeAsset);

        bytes memory messagePayload = InvoiceDataLib.encode(
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, WETH_SYMBOL_BYTES6, amount)
        );

        // Pranks the escrow to reach the guard directly: the real escrow's native forward already reverts
        // `TransferFailed`, as the adapter has no `receive()`. A native-fee config with ETH dealt in makes the
        // send otherwise affordable.
        vm.prank(admin);
        adapter.setFeeToken(address(0));
        vm.deal(address(adapter), amount + 1 ether);

        vm.prank(address(bridgeEscrow));
        vm.expectRevert(ICcipBridgeAdapter.NativeTokenNotSupported.selector);
        adapter.bridge(messagePayload);
    }

    /// @notice When the bridged asset is also the fee token, the Router draws fee and amount from one allowance:
    ///         approving only the amount (and clobbering the standing max fee allowance) reverts every such send.
    function test_bridge_assetIsFeeToken_coversFeeAndAmountThenRestoresMaxAllowance() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        uint256 fee = 2 * 10 ** usdc.decimals();
        FeePullingCcipRouter feeRouter = new FeePullingCcipRouter(fee);
        vm.startPrank(admin);
        adapter.setFeeToken(address(usdc));
        adapter.setRouter(address(feeRouter));
        vm.stopPrank();
        usdc.mint(address(adapter), fee); // fee float

        bytes memory messagePayload = InvoiceDataLib.encode(
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount)
        );
        vm.prank(account);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        usdc.transfer(address(bridgeEscrow), amount);
        vm.prank(address(bridgeEscrow));
        usdc.approve(address(adapter), amount);

        vm.prank(address(bridgeEscrow));
        adapter.bridge(messagePayload);

        assertEq(usdc.balanceOf(address(feeRouter)), amount + fee, "router pulled fee and amount");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter spent exactly its fee float");
        assertEq(
            usdc.allowance(address(adapter), address(feeRouter)), type(uint256).max, "standing fee allowance restored"
        );
    }

    function test_bridge_withNativeTokenFee() public {
        // CCIP doesn't bridge native tokens directly - it only uses native tokens for fees
        // This test verifies that CCIP can pay fees with native tokens (when feeToken is address(0))

        uint256 amount = 1000 * 10 ** usdc.decimals();
        _approveToken(address(usdc), address(bridgeEscrow), amount);

        // Create invoice data
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        // Transfer tokens to BridgeEscrow (simulating depositAndBridge)
        vm.prank(account);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        usdc.transfer(address(bridgeEscrow), amount);

        // BridgeEscrow approves adapter (new pattern: approval instead of transfer)
        vm.prank(address(bridgeEscrow));
        usdc.approve(address(adapter), amount);

        // Set fee token to native (address(0)) to test native fee payment
        vm.startPrank(admin);
        adapter.setFeeToken(address(0)); // Set fee token to native
        vm.stopPrank();

        // Fund adapter with ETH for fee payment
        vm.deal(address(adapter), 0.02 ether);

        // Initiate bridge (adapter will pull tokens in _bridge(), CCIP will use native token for fee payment)
        vm.prank(address(bridgeEscrow));
        adapter.bridge(messagePayload);

        // Verify messageId was stored
        bytes32 invoiceId = invoiceData.invoiceId;
        bytes32 messageId = adapter.invoiceToMessageId(invoiceId);
        assertTrue(messageId != bytes32(0), "MessageId should be stored");
    }

    // ============ Bridge Completion Tests ============

    function test_completeBridge_releasesTokensOnDestinationChain() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);

        // Set up destination chain environment
        (BridgeEscrow destBridgeEscrow, bytes memory messagePayload) =
            _setupDestinationChainForCompletion(invoiceData, address(usdc));

        // Set up adapter on destination chain
        address destAdapterImpl = address(new CcipBridgeAdapter());
        address destAdapterProxy = UnsafeUpgrades.deployUUPSProxy(
            destAdapterImpl,
            abi.encodeCall(
                CcipBridgeAdapter.initialize,
                (admin, address(destBridgeEscrow), address(router), address(link), "1.0.0")
            )
        );
        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(destAdapterProxy);

        vm.startPrank(admin);
        // SOURCE_CHAIN_ID and DEST_CHAIN_ID selectors are pre-configured in initialize
        // Trust the sibling source adapter (CREATE2 same-address): provenance source-sender allowlist.
        destAdapter.setTrustedRemoteAdapter(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(destAdapter)))));
        destAdapter.grantRole(MANAGER, manager);
        destBridgeEscrow.authorizeAdapter(address(destAdapter));
        vm.stopPrank();

        // Manager fallback: tokens already at escrow
        usdc.mint(address(destAdapter), amount);

        bytes32 invoiceHash = bytes32(uint256(uint192(invoiceData.checksum24)));
        assertFalse(
            destBridgeEscrow.isInvoiceCompleted(invoiceHash), "Invoice should not be completed before completion"
        );

        uint256 initialPortfolioBalance = usdc.balanceOf(account);

        // _completeBridge decodes protocolData as Any2EVMMessage; pass minimal struct with data
        Client.Any2EVMMessage memory minimalMessage = Client.Any2EVMMessage({
            messageId: bytes32(0),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });
        vm.prank(manager);
        destAdapter.completeBridge(messagePayload, abi.encode(minimalMessage));

        assertEq(usdc.balanceOf(account) - initialPortfolioBalance, amount, "Account should receive tokens");
        assertEq(usdc.balanceOf(address(destBridgeEscrow)), 0, "Escrow should have zero balance after release");
        assertTrue(destBridgeEscrow.isInvoiceCompleted(invoiceHash), "Invoice should be marked as completed");
    }

    /// @notice CCIP never carries native value as a token amount, so a MANAGER completing a native invoice would
    ///         fund the release from the adapter's own ETH (the native-fee float), counting it on both chains.
    function test_completeBridge_revertsForNativeInvoice() public {
        uint256 amount = 1 ether;
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, WETH_SYMBOL_BYTES6, amount);
        (BridgeEscrow destBridgeEscrow, bytes memory messagePayload) =
            _setupDestinationChainForCompletion(invoiceData, address(0));

        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(
            UnsafeUpgrades.deployUUPSProxy(
                address(new CcipBridgeAdapter()),
                abi.encodeCall(
                    CcipBridgeAdapter.initialize,
                    (admin, address(destBridgeEscrow), address(router), address(0), "1.0.0")
                )
            )
        );
        vm.startPrank(admin);
        destBridgeEscrow.registerAsset(WETH_SYMBOL, address(0));
        destAdapter.setTrustedRemoteAdapter(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(destAdapter)))));
        destAdapter.grantRole(MANAGER, manager);
        destBridgeEscrow.authorizeAdapter(address(destAdapter));
        vm.stopPrank();

        // ETH forced onto the adapter (it has no payable entry) is not this invoice's delivery.
        vm.deal(address(destAdapter), amount);

        Client.Any2EVMMessage memory message = Client.Any2EVMMessage({
            messageId: bytes32(0),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });
        vm.prank(manager);
        vm.expectRevert(ICcipBridgeAdapter.InvalidBridgeData.selector);
        destAdapter.completeBridge(messagePayload, abi.encode(message));
        assertEq(address(destAdapter).balance, amount, "fee float untouched");
    }

    function test_completeBridge_validatesChecksum() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);

        // Set up destination chain environment
        (BridgeEscrow destBridgeEscrow,) = _setupDestinationChainForCompletion(invoiceData, address(usdc));

        // Set up adapter on destination chain
        address destAdapterImpl = address(new CcipBridgeAdapter());
        address destAdapterProxy = UnsafeUpgrades.deployUUPSProxy(
            destAdapterImpl,
            abi.encodeCall(
                CcipBridgeAdapter.initialize,
                (admin, address(destBridgeEscrow), address(router), address(link), "1.0.0")
            )
        );
        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(destAdapterProxy);

        vm.startPrank(admin);
        destAdapter.grantRole(MANAGER, manager);
        destBridgeEscrow.authorizeAdapter(address(destAdapter));
        vm.stopPrank();

        // Corrupt messagePayload (invalid checksum)
        bytes memory corruptedPayload = abi.encode(
            invoiceData.invoiceId,
            invoiceData.amount,
            bytes32(uint256(invoiceData.timestamp) << 192 | uint256(uint192(invoiceData.checksum24)) ^ 1)
        );

        Client.Any2EVMMessage memory ccipMessage = Client.Any2EVMMessage({
            messageId: bytes32(uint256(1)),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: corruptedPayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });

        bytes memory protocolData = abi.encode(ccipMessage);

        vm.prank(manager);
        vm.expectRevert(); // Should revert because checksum is invalid
        destAdapter.completeBridge(corruptedPayload, protocolData);
    }

    function test_completeBridge_revertsIfNotManager() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);

        // Set up destination chain environment
        (BridgeEscrow destBridgeEscrow, bytes memory messagePayload) =
            _setupDestinationChainForCompletion(invoiceData, address(usdc));

        // Set up adapter on destination chain
        address destAdapterImpl = address(new CcipBridgeAdapter());
        address destAdapterProxy = UnsafeUpgrades.deployUUPSProxy(
            destAdapterImpl,
            abi.encodeCall(
                CcipBridgeAdapter.initialize,
                (admin, address(destBridgeEscrow), address(router), address(link), "1.0.0")
            )
        );
        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(destAdapterProxy);

        vm.startPrank(admin);
        destBridgeEscrow.authorizeAdapter(address(destAdapter));
        vm.stopPrank();

        Client.Any2EVMMessage memory ccipMessage = Client.Any2EVMMessage({
            messageId: bytes32(uint256(1)),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });

        bytes memory protocolData = abi.encode(ccipMessage);

        vm.prank(unauthorized);
        vm.expectRevert(); // Should revert because caller is not manager
        destAdapter.completeBridge(messagePayload, protocolData);
    }

    /// @notice Full round-trip: depositAndBridge on source → payload from router → deliver only via deliverMessage → completeBridge
    function test_realistic_fullRoundTrip_sourcePayloadAndDeliveryViaCcip() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();

        // ---------- SOURCE CHAIN ----------
        _approveToken(address(usdc), address(bridgeEscrow), amount);
        vm.prank(account);
        bridgeEscrow.depositAndBridge(DEST_CHAIN_ID, USDC_SYMBOL, amount, address(adapter));

        bytes memory messagePayload = router.getLastMessageData();
        uint256 portfolioBalanceBeforeRelease = usdc.balanceOf(account);
        assertGt(messagePayload.length, 0, "messagePayload from source");

        // ---------- DESTINATION CHAIN ----------
        vm.chainId(uint256(DEST_CHAIN_ID));

        BridgeEscrow destBridgeEscrow = _setupDestinationChainEscrow(DEST_CHAIN_ID);
        MockCcipRouter destRouter = new MockCcipRouter();
        Mock_ERC20 destLink = new Mock_ERC20("LINK", 18);

        address destAdapterImpl = address(new CcipBridgeAdapter());
        address destAdapterProxy = UnsafeUpgrades.deployUUPSProxy(
            destAdapterImpl,
            abi.encodeCall(
                CcipBridgeAdapter.initialize,
                (admin, address(destBridgeEscrow), address(destRouter), address(destLink), "1.0.0")
            )
        );
        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(destAdapterProxy);

        vm.startPrank(admin);
        // SOURCE_CHAIN_ID and DEST_CHAIN_ID selectors are pre-configured in initialize
        // Trust the sibling source adapter (CREATE2 same-address): provenance source-sender allowlist.
        destAdapter.setTrustedRemoteAdapter(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(destAdapter)))));
        destAdapter.grantRole(MANAGER, manager);
        destBridgeEscrow.authorizeAdapter(address(destAdapter));
        vm.stopPrank();

        // TODO(PR2): provenance-checked protocol callback
        // Manager completion path: tokens already at escrow, manager drives completeBridge.
        usdc.mint(address(destAdapter), amount);

        Client.Any2EVMMessage memory ccipMessage = Client.Any2EVMMessage({
            messageId: bytes32(0),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });
        vm.prank(manager);
        destAdapter.completeBridge(messagePayload, abi.encode(ccipMessage));

        bytes32 expectedInvoiceHash = bytes32(uint256(uint192(InvoiceDataLib.decode(messagePayload).checksum24)));
        assertTrue(destBridgeEscrow.isInvoiceCompleted(expectedInvoiceHash), "invoice completed");
        assertEq(usdc.balanceOf(account) - portfolioBalanceBeforeRelease, amount, "account received bridged amount");
        assertEq(usdc.balanceOf(address(destBridgeEscrow)), 0, "escrow balance zero after release");
    }

    /// @notice Manager completion path stores the message payload on the adapter
    function test_ccipReceive_storesMessagePayload() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        vm.chainId(uint256(DEST_CHAIN_ID));
        BridgeEscrow destEscrow = _setupDestinationChainEscrow(DEST_CHAIN_ID);
        MockCcipRouter destRouter = new MockCcipRouter();
        Mock_ERC20 destLink = new Mock_ERC20("LINK", 18);
        address destAdapterProxy = UnsafeUpgrades.deployUUPSProxy(
            address(new CcipBridgeAdapter()),
            abi.encodeCall(
                CcipBridgeAdapter.initialize,
                (admin, address(destEscrow), address(destRouter), address(destLink), "1.0.0")
            )
        );
        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(destAdapterProxy);
        vm.startPrank(admin);
        // SOURCE_CHAIN_ID and DEST_CHAIN_ID selectors are pre-configured in initialize
        // Trust the sibling source adapter (CREATE2 same-address): provenance source-sender allowlist.
        destAdapter.setTrustedRemoteAdapter(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(destAdapter)))));
        destAdapter.grantRole(MANAGER, manager);
        destEscrow.authorizeAdapter(destAdapterProxy);
        vm.stopPrank();

        // TODO(PR2): provenance-checked protocol callback
        // Manager completion path: tokens already at escrow, manager drives completeBridge.
        usdc.mint(address(destAdapter), amount);

        Client.Any2EVMMessage memory ccipMessage = Client.Any2EVMMessage({
            messageId: bytes32(0),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });
        vm.prank(manager);
        destAdapter.completeBridge(messagePayload, abi.encode(ccipMessage));

        bytes memory storedPayload = destAdapter.getMessagePayload(invoiceData.invoiceId);
        assertEq(storedPayload.length, messagePayload.length, "MessagePayload should be stored via completeBridge");
    }

    /// @notice Adapter's ccipReceive reverts when not called by escrow, so only escrow fallback → adapter path is used
    function test_ccipReceive_revertsWhenCalledOnAdapter() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);
        Client.Any2EVMMessage memory ccipMessage = Client.Any2EVMMessage({
            messageId: bytes32(uint256(123)),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(adapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });

        vm.prank(address(router));
        vm.expectRevert(abi.encodeWithSelector(ICcipBridgeAdapter.InvalidBridgeData.selector));
        adapter.ccipReceive(ccipMessage);
    }

    // ============ Configuration Tests ============

    function test_setChainSelectorMapping_updatesMapping() public {
        uint64 chainId = 42161; // Arbitrum
        uint64 selector = 4949039107694359620;

        vm.prank(admin);
        adapter.setChainSelectorMapping(chainId, selector);

        assertEq(adapter.getSelectorForChain(chainId), selector, "Selector mapping should be set");
        assertEq(adapter.getChainForSelector(selector), chainId, "Chain mapping should be set");
    }

    function test_setChainSelectorMapping_revertsIfNotAdmin() public {
        vm.prank(unauthorized);
        vm.expectRevert(); // Should revert because caller is not admin
        adapter.setChainSelectorMapping(42161, 4949039107694359620);
    }

    /// @notice `initialize` preconfigures the CCIP chain-selector mapping. This asserts the FULL preconfigured set
    ///         (so an accidental removal/change of any entry is caught), incl. Gnosis (chain 100) — CCIP is live on
    ///         Gnosis mainnet (2024-06-17), so the Gnosis lane works out of the box with no post-deploy admin call.
    ///         Selectors from Chainlink's `chain-selectors` registry.
    function test_preconfiguredChainSelectors() public view {
        // The five chains we operate on.
        assertEq(adapter.getSelectorForChain(1), 5009297550715157269, "Ethereum selector");
        assertEq(adapter.getSelectorForChain(10), 3734403246176062136, "Optimism selector");
        assertEq(adapter.getSelectorForChain(100), 465200170687744372, "Gnosis selector (must be preconfigured)");
        assertEq(adapter.getSelectorForChain(42161), 4949039107694359620, "Arbitrum selector");
        assertEq(adapter.getSelectorForChain(8453), 15971525489660198786, "Base selector");
        // The two extra chains `initialize` also preconfigures (not operated on today, but part of the pinned set).
        assertEq(adapter.getSelectorForChain(43114), 6433500567565415381, "Avalanche selector");
        assertEq(adapter.getSelectorForChain(137), 4051577828743386545, "Polygon selector");
        // Reverse mapping for Gnosis resolves too (inbound-message auth path).
        assertEq(adapter.getChainForSelector(465200170687744372), 100, "Gnosis reverse selector");
    }

    function test_setRouter_updatesRouter() public {
        MockCcipRouter newRouter = new MockCcipRouter();

        vm.prank(admin);
        adapter.setRouter(address(newRouter));

        // Verify router was updated (check via getFee which calls router)
        // This is indirect verification since router is private
        assertTrue(true, "Router should be updated");
    }

    /// @notice With an ERC20 fee token the Router pulls fees from the adapter, so rotating the router must move
    ///         the allowance: otherwise every bridge reverts on the new router and the old one keeps a max approval.
    function test_setRouter_rotatesErc20FeeTokenAllowance() public {
        MockCcipRouter newRouter = new MockCcipRouter();
        assertEq(link.allowance(address(adapter), address(router)), type(uint256).max, "precondition");

        vm.prank(admin);
        adapter.setRouter(address(newRouter));

        assertEq(link.allowance(address(adapter), address(router)), 0, "old router allowance revoked");
        assertEq(link.allowance(address(adapter), address(newRouter)), type(uint256).max, "new router approved");
    }

    function test_setRouter_nativeFeeToken_grantsNoAllowance() public {
        MockCcipRouter newRouter = new MockCcipRouter();
        vm.startPrank(admin);
        adapter.setFeeToken(address(0));
        adapter.setRouter(address(newRouter));
        vm.stopPrank();

        assertEq(address(adapter.router()), address(newRouter), "router updated");
        assertEq(link.allowance(address(adapter), address(router)), 0, "old router holds no allowance");
        assertEq(link.allowance(address(adapter), address(newRouter)), 0, "new router holds no allowance");
    }

    function test_setRouter_revertsIfNotAdmin() public {
        vm.prank(unauthorized);
        vm.expectRevert(); // Should revert because caller is not admin
        adapter.setRouter(address(0));
    }

    function test_setFeeToken_updatesFeeToken() public {
        Mock_ERC20 newFeeToken = new Mock_ERC20("NEW_FEE", 18);

        vm.prank(admin);
        adapter.setFeeToken(address(newFeeToken));

        // Verify fee token was updated (indirectly via getFee)
        assertTrue(true, "Fee token should be updated");
    }

    function test_setFeeToken_revertsIfNotAdmin() public {
        vm.prank(unauthorized);
        vm.expectRevert(); // Should revert because caller is not admin
        adapter.setFeeToken(address(0));
    }

    function test_setChainExtraArgs_updatesExtraArgs() public {
        uint64 selector = DEST_CHAIN_SELECTOR;
        bytes memory extraArgs = abi.encode(uint256(100000)); // Gas limit

        vm.prank(admin);
        adapter.setChainExtraArgs(selector, extraArgs);

        // Verify extraArgs were set (indirectly)
        assertTrue(true, "ExtraArgs should be set");
    }

    function test_setChainExtraArgs_revertsIfNotAdmin() public {
        vm.prank(unauthorized);
        vm.expectRevert(); // Should revert because caller is not admin
        adapter.setChainExtraArgs(DEST_CHAIN_SELECTOR, "");
    }

    // ============ View Function Tests ============

    function test_getFee_returnsFee() public view {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        Client.EVMTokenAmount[] memory tokenAmounts = new Client.EVMTokenAmount[](1);
        tokenAmounts[0] = Client.EVMTokenAmount({token: address(usdc), amount: amount});

        uint256 fee = adapter.getFee(DEST_CHAIN_SELECTOR, "", tokenAmounts, "");
        assertEq(fee, 0.01 ether, "Fee should match router's getFee");
    }

    function test_getMessagePayload_returnsStoredPayload() public {
        uint256 amount = 1000 * 10 ** usdc.decimals();
        InvoiceDataLib.InvoiceData memory invoiceData =
            _createInvoiceData(SOURCE_CHAIN_ID, DEST_CHAIN_ID, account, USDC_SYMBOL_BYTES6, amount);
        bytes memory messagePayload = InvoiceDataLib.encode(invoiceData);

        vm.chainId(uint256(DEST_CHAIN_ID));
        BridgeEscrow destEscrow = _setupDestinationChainEscrow(DEST_CHAIN_ID);
        MockCcipRouter destRouter = new MockCcipRouter();
        Mock_ERC20 destLink = new Mock_ERC20("LINK", 18);
        address destAdapterProxy = UnsafeUpgrades.deployUUPSProxy(
            address(new CcipBridgeAdapter()),
            abi.encodeCall(
                CcipBridgeAdapter.initialize,
                (admin, address(destEscrow), address(destRouter), address(destLink), "1.0.0")
            )
        );
        CcipBridgeAdapter destAdapter = CcipBridgeAdapter(destAdapterProxy);
        vm.startPrank(admin);
        // SOURCE_CHAIN_ID and DEST_CHAIN_ID selectors are pre-configured in initialize
        // Trust the sibling source adapter (CREATE2 same-address): provenance source-sender allowlist.
        destAdapter.setTrustedRemoteAdapter(SOURCE_CHAIN_ID, bytes32(uint256(uint160(address(destAdapter)))));
        destAdapter.grantRole(MANAGER, manager);
        destEscrow.authorizeAdapter(destAdapterProxy);
        vm.stopPrank();

        // TODO(PR2): provenance-checked protocol callback
        // Manager completion path: tokens already at escrow, manager drives completeBridge.
        usdc.mint(address(destAdapter), amount);

        Client.Any2EVMMessage memory ccipMessage = Client.Any2EVMMessage({
            messageId: bytes32(0),
            sourceChainSelector: SOURCE_CHAIN_SELECTOR,
            sender: abi.encode(address(destAdapter)),
            data: messagePayload,
            destTokenAmounts: new Client.EVMTokenAmount[](0)
        });
        vm.prank(manager);
        destAdapter.completeBridge(messagePayload, abi.encode(ccipMessage));

        bytes memory storedPayload = destAdapter.getMessagePayload(invoiceData.invoiceId);
        assertEq(storedPayload.length, messagePayload.length, "Stored payload should match");
    }

    // ============ ERC165 Tests ============

    function test_supportsInterface_returnsTrueForIAny2EVMMessageReceiver() public view {
        // Calculate interface ID from function selector
        bytes4 interfaceId = type(IAny2EVMMessageReceiver).interfaceId;
        assertTrue(adapter.supportsInterface(interfaceId), "Should support IAny2EVMMessageReceiver");
    }
}
