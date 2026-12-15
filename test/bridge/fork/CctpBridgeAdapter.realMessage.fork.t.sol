// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CctpBridgeAdapter} from "src/bridge/adapters/CctpBridgeAdapter.sol";
import {ICctpBridgeAdapter} from "src/bridge/adapters/interfaces/ICctpBridgeAdapter.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/bridge/InvoiceDataLib.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/constants.sol";
import {BridgeTestBase} from "test/bridge/fork/BridgeTestBase.fork.sol";

/// @title CctpBridgeAdapterRealMessageForkTest
/// @notice Completes a REAL Circle-attested CCTP V2 message through the adapter and the real
///         MessageTransmitterV2 on an Ethereum fork, so the adapter's message parsing is checked against
///         Circle's actual layout rather than a mock of it.
/// @dev The message and attestation are copied from mainnet tx
///      0x803bda771f577ab99731484f62f4afb18c391817d20aeb07343929a3f4ec1552 (block 26633911): an Arbitrum
///      (domain 3) -> Ethereum standard transfer of 2.88 USDC, destinationCaller = 0, mintRecipient and
///      messageSender = 0xC4A38A50e7319bC1D19a9180d1d3903c0f46DD00. The fork is pinned one block earlier, so
///      the nonce is unused and the attester set is the one that signed it. The adapter's runtime code is
///      etched at the mint recipient, standing in for a sibling adapter deployed at that address: the message
///      then mints to the adapter exactly as a burn by our own source adapter would.
contract CctpBridgeAdapterRealMessageForkTest is BridgeTestBase {
    address public constant CCTP_TOKEN_MESSENGER_V2 = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    address public constant CCTP_MESSAGE_TRANSMITTER_V2 = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;

    uint256 internal constant RECEIVE_BLOCK = 26_633_911;
    uint64 internal constant ARBITRUM_CHAIN_ID = 42161;
    address internal constant MINT_RECIPIENT = 0xC4A38A50e7319bC1D19a9180d1d3903c0f46DD00;
    uint256 internal constant AMOUNT = 2_880_000;

    bytes internal constant MESSAGE =
        hex"0000000100000003000000000aa1768d487e6e699b471a98d08e2f17b8ba37f2262e15d157a3e66319ed7d0900000000000000000000000028b5a0e9c621a5badaa536219b3a228c8168cf5d00000000000000000000000028b5a0e9c621a5badaa536219b3a228c8168cf5d0000000000000000000000000000000000000000000000000000000000000000000007d0000007d000000001000000000000000000000000af88d065e77c8cc2239327c5edb3a432268e5831000000000000000000000000c4a38a50e7319bc1d19a9180d1d3903c0f46dd0000000000000000000000000000000000000000000000000000000000002bf200000000000000000000000000c4a38a50e7319bc1d19a9180d1d3903c0f46dd00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    bytes internal constant ATTESTATION =
        hex"96cac8317b59d536350d569508328844ca9a7219b3374ac0cd0d923e0fddab840578c25fb1b38d09c34ac86e04747518e7c142f8fae634449dbdde511c11b38e1c21c269c88ff25c635d37b2b120be41842dae7ba154477020fb330c32c9759d9006c0e48f5c39a0f1cbf4e9cad80bd392c3eb063c57e904200fed37f0b5d8c2cb1c";

    CctpBridgeAdapter internal adapter;
    IERC20 internal usdc;

    function setUp() public override {
        _setupForks();
        vm.rollFork(RECEIVE_BLOCK - 1);
        _setupBridgeEscrow();
        _setupLabels();

        vm.etch(MINT_RECIPIENT, address(new CctpBridgeAdapter()).code);
        adapter = CctpBridgeAdapter(MINT_RECIPIENT);
        adapter.initialize(admin, address(bridgeEscrow), CCTP_TOKEN_MESSENGER_V2, CCTP_MESSAGE_TRANSMITTER_V2, "1.0.0");

        vm.startPrank(admin);
        adapter.grantRole(MANAGER, manager);
        // Under CREATE2 same-address deployment the source adapter shares this address, so it is the burn's
        // messageSender; 06_Configure wires exactly this.
        adapter.setTrustedRemoteAdapter(ARBITRUM_CHAIN_ID, _siblingIdentity(MINT_RECIPIENT));
        vm.stopPrank();
        _authorizeAdapter(address(adapter));

        usdc = IERC20(MAINNET_USDC);
        vm.label(address(adapter), "CctpBridgeAdapter");
    }

    function _payload() internal view returns (bytes memory) {
        return InvoiceDataLib.encode(
            _createInvoiceData(ARBITRUM_CHAIN_ID, MAINNET_CHAIN_ID, account, USDC_SYMBOL_BYTES6, AMOUNT)
        );
    }

    /// @notice The real attested message passes the adapter's checks, the real MessageTransmitterV2 accepts the
    ///         attestation and mints to the adapter, and the escrow releases the amount to the account.
    function testFork_completeBridge_realAttestedMessage() public {
        bytes memory payload = _payload();
        uint256 before = usdc.balanceOf(account);

        vm.prank(manager);
        adapter.completeBridge(payload, abi.encode(MESSAGE, ATTESTATION));

        assertEq(usdc.balanceOf(account) - before, AMOUNT, "account received the minted USDC");
        assertEq(usdc.balanceOf(address(adapter)), 0, "adapter forwarded everything");
        bytes32 invoiceHash = bytes32(uint256(uint192(InvoiceDataLib.decode(payload).checksum24)));
        assertTrue(bridgeEscrow.isInvoiceCompleted(invoiceHash), "invoice completed");
    }

    /// @notice The same genuine, attested message must not complete an invoice when its burn was not made by the
    ///         trusted sibling adapter of the source chain.
    function testFork_completeBridge_realMessage_revertsForUntrustedSender() public {
        vm.prank(admin);
        adapter.setTrustedRemoteAdapter(ARBITRUM_CHAIN_ID, _siblingIdentity(address(0xBEEF)));

        vm.prank(manager);
        vm.expectRevert(ICctpBridgeAdapter.UntrustedMessageSender.selector);
        adapter.completeBridge(_payload(), abi.encode(MESSAGE, ATTESTATION));
    }
}
