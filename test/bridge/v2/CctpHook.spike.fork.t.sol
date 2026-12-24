// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";

/// @title CctpHookSpikeForkTest
/// @notice Task-6a spike: demonstrates, on real mainnet CCTP V2 contracts, how a burn made with
///         `TokenMessengerV2.depositForBurnWithHook` carries an invoice payload hash in `hookData`,
///         and how a destination adapter binds the mint to that payload so ANY caller holding the
///         attestation can complete and the payload cannot be swapped. Call shapes only — the real
///         adapter is task 6. Companion note: src/bridge/v2/CCTP_HOOK_SPIKE.md.
/// @dev Evidence strategy (see the note for the layout):
///   1. SOURCE side: a real `depositForBurnWithHook` burn on the fork; the emitted `MessageSent`
///      message is parsed at the documented offsets, proving hookData lands at body index 228
///      (message byte 376) and that the nonce and finalityThresholdExecuted are written by Circle
///      off-chain, so the attested message comes from Circle's Attestation API.
///   2. DESTINATION side: a hand-crafted Arbitrum→Ethereum burn-with-hook message, signed by a test
///      key added to the real MessageTransmitterV2 attester set via its `attesterManager` (the
///      chosen positive-path strategy, Q4a), relayed through a minimal destination-adapter stub —
///      the real MessageTransmitterV2.receiveMessage → TokenMessengerV2.handleReceiveFinalizedMessage
///      → TokenMinterV2.mint path mints real USDC to the stub.
///   3. NEGATIVE path: #387's real Circle-attested message (empty hookData) is rejected by the stub.
///      Byte offsets cross-checked against the real message and the emitted message agree.
contract CctpHookSpikeForkTest is TestEnvConfigurator {
    // CCTP V2 on Ethereum mainnet. Source: Circle contract-addresses docs; the same addresses on
    // every EVM chain (which is why header.sender == header.recipient == 0x28b5a0e9... in the real
    // Arbitrum→Ethereum message below). Implementations verified Sourcify exact_match (see note).
    address public constant TOKEN_MESSENGER_V2 = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;
    address public constant MESSAGE_TRANSMITTER_V2 = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;
    address public constant MAINNET_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    uint32 internal constant ARBITRUM_DOMAIN = 3;
    uint32 internal constant FINALITY_STANDARD = 2000; // FINALITY_THRESHOLD_FINALIZED
    uint256 internal constant HOOK_DATA_AT = 376; // header 148 + fixed body 228

    // #387's real Circle-attested message: Arbitrum→Ethereum, 2.88 USDC, from mainnet tx
    // 0x803bda771f577ab99731484f62f4afb18c391817d20aeb07343929a3f4ec1552 (block 26633911). Empty
    // hookData by construction: a standard transfer (no depositForBurnWithHook) has a 228-byte body.
    uint256 internal constant RECEIVE_BLOCK = 26_633_911;
    bytes internal constant REAL_MESSAGE =
        hex"0000000100000003000000000aa1768d487e6e699b471a98d08e2f17b8ba37f2262e15d157a3e66319ed7d0900000000000000000000000028b5a0e9c621a5badaa536219b3a228c8168cf5d00000000000000000000000028b5a0e9c621a5badaa536219b3a228c8168cf5d0000000000000000000000000000000000000000000000000000000000000000000007d0000007d000000001000000000000000000000000af88d065e77c8cc2239327c5edb3a432268e5831000000000000000000000000c4a38a50e7319bc1d19a9180d1d3903c0f46dd0000000000000000000000000000000000000000000000000000000000002bf200000000000000000000000000c4a38a50e7319bc1d19a9180d1d3903c0f46dd00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
    bytes internal constant REAL_ATTESTATION =
        hex"96cac8317b59d536350d569508328844ca9a7219b3374ac0cd0d923e0fddab840578c25fb1b38d09c34ac86e04747518e7c142f8fae634449dbdde511c11b38e1c21c269c88ff25c635d37b2b120be41842dae7ba154477020fb330c32c9759d9006c0e48f5c39a0f1cbf4e9cad80bd392c3eb063c57e904200fed37f0b5d8c2cb1c";

    uint256 internal constant AMOUNT = 2_880_000; // 2.88 USDC, as in the real message

    ICctpTokenMessengerV2 internal tokenMessenger = ICctpTokenMessengerV2(TOKEN_MESSENGER_V2);
    ICctpMessageTransmitterV2 internal transmitter = ICctpMessageTransmitterV2(MESSAGE_TRANSMITTER_V2);
    IERC20 internal usdc = IERC20(MAINNET_USDC);

    // Test attester keys: enabled on the forked MessageTransmitterV2 so the test keys can sign
    // attested messages (Q4a). Circle's attesterManager is pranked; no real Circle key needed.
    // Two keys because the mainnet signatureThreshold is 2 (the real attestation is 130 bytes).
    uint256 internal testAttesterKeyA;
    uint256 internal testAttesterKeyB;
    address internal testAttesterA;
    address internal testAttesterB;

    // Destination-adapter stub and wiring. v2 topology: the source adapter on Arbitrum and the
    // destination adapter on Ethereum are DIFFERENT addresses (per-chain constructor args).
    SpikeCctpAdapter internal adapter;
    address internal sourceAdapter; // the trusted sibling on Arbitrum

    // Demo payload owner (task 1's InvoiceV2Lib owns the real encoding; the binding shape is the
    // same): abi.encode(account, dispatchNonce, epoch, credit).
    address internal fundAccount = makeAddr("fundAccount");

    constructor() {
        string memory url = vm.envOr("ETH_RPC_URL", vm.envOr("MAINNET_URL", string("")));
        if (bytes(url).length == 0) {
            url = getAlchemyUrl("eth-mainnet");
        }
        vm.createSelectFork(url, RECEIVE_BLOCK - 1); // nonce of the real message still unused
        vm.label(TOKEN_MESSENGER_V2, "TokenMessengerV2");
        vm.label(MESSAGE_TRANSMITTER_V2, "MessageTransmitterV2");
        vm.label(MAINNET_USDC, "USDC");

        testAttesterKeyA = 0xA11CE;
        testAttesterKeyB = 0xB0B;
        testAttesterA = vm.addr(testAttesterKeyA);
        testAttesterB = vm.addr(testAttesterKeyB);
        // Q4a, demonstrated on the real attester manager: it can add test attesters, whose
        // signatures the real MessageTransmitterV2 then accepts.
        address attesterManager = transmitter.attesterManager();
        vm.startPrank(attesterManager);
        transmitter.enableAttester(testAttesterA);
        transmitter.enableAttester(testAttesterB);
        vm.stopPrank();
        assertTrue(
            transmitter.isEnabledAttester(testAttesterA) && transmitter.isEnabledAttester(testAttesterB),
            "test attesters enabled by the real manager"
        );
        assertEq(transmitter.signatureThreshold(), 2, "mainnet signatureThreshold == 2");

        sourceAdapter = makeAddr("sourceAdapterArbitrum");
        adapter = new SpikeCctpAdapter(transmitter, tokenMessenger, usdc);
        adapter.setTrustedSibling(bytes32(uint256(uint160(sourceAdapter))));
        vm.label(address(adapter), "SpikeCctpAdapter");
        vm.label(sourceAdapter, "SourceAdapter(Arbitrum)");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Q1/Q2 evidence: the SOURCE side. A real burn via depositForBurnWithHook; the emitted
    // MessageSent message is parsed at the documented offsets.
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice A real `depositForBurnWithHook` burns USDC and the emitted message carries hookData
    ///         at message byte 376 (body index 228); every fixed field sits at its documented offset.
    ///         The on-chain nonce and finalityThresholdExecuted are 0 at send — Circle fills both
    ///         off-chain before attesting, so the attested message (from Circle's Attestation API)
    ///         is the only artifact carrying the real nonce.
    function test_sourceSide_burnWithHook_landsHookDataAtOffset376() public {
        bytes memory hookData = abi.encodePacked(keccak256(_demoPayload()));
        address whale = makeAddr("whale");
        deal(MAINNET_USDC, whale, AMOUNT);

        vm.startPrank(whale);
        usdc.approve(TOKEN_MESSENGER_V2, AMOUNT);
        vm.recordLogs();
        tokenMessenger.depositForBurnWithHook({
            amount: AMOUNT,
            destinationDomain: ARBITRUM_DOMAIN,
            mintRecipient: bytes32(uint256(uint160(address(adapter)))),
            burnToken: MAINNET_USDC,
            destinationCaller: bytes32(uint256(uint160(address(adapter)))),
            maxFee: 0,
            minFinalityThreshold: FINALITY_STANDARD,
            hookData: hookData
        });
        vm.stopPrank();

        (bytes memory sentMessage, bytes memory hookDataInEvent) = _captureBurnEvents();

        assertEq(sentMessage.length, HOOK_DATA_AT + hookData.length, "message length = 148 + 228 + hookData");
        assertLe(sentMessage.length - 148, transmitter.maxMessageBodySize(), "body within MessageTransmitterV2 cap");
        assertEq(_u32(sentMessage, 0), transmitter.version(), "header.version == MessageTransmitterV2.version");
        assertEq(_u32(sentMessage, 4), 0, "sourceDomain 0 (the fork chain)");
        assertEq(_u32(sentMessage, 8), ARBITRUM_DOMAIN, "destinationDomain 3 (Arbitrum)");
        assertEq(_word(sentMessage, 12), bytes32(0), "nonce is 0 at send; Circle assigns it at attestation");
        assertEq(
            _word(sentMessage, 44),
            _addrWord(TOKEN_MESSENGER_V2),
            "header.sender == source TokenMessengerV2 (same address on every EVM chain)"
        );
        assertEq(
            _word(sentMessage, 76), _addrWord(TOKEN_MESSENGER_V2), "header.recipient == destination TokenMessengerV2"
        );
        assertEq(_word(sentMessage, 108), _addrWord(address(adapter)), "destinationCaller == destination adapter");
        assertEq(_u32(sentMessage, 140), FINALITY_STANDARD, "minFinalityThreshold 2000");
        assertEq(_u32(sentMessage, 144), 0, "finalityThresholdExecuted is 0 at send; Circle assigns it");
        assertEq(
            _u32(sentMessage, 148),
            tokenMessenger.messageBodyVersion(),
            "body.version == TokenMessengerV2.messageBodyVersion"
        );
        assertEq(_word(sentMessage, 152), _addrWord(MAINNET_USDC), "body.burnToken == USDC");
        assertEq(_word(sentMessage, 184), _addrWord(address(adapter)), "body.mintRecipient == destination adapter");
        assertEq(uint256(_word(sentMessage, 216)), AMOUNT, "body.amount == burned amount");
        assertEq(_word(sentMessage, 248), _addrWord(whale), "body.messageSender == the burn's depositor");
        assertEq(uint256(_word(sentMessage, 280)), 0, "body.maxFee == 0");
        assertEq(uint256(_word(sentMessage, 312)), 0, "body.feeExecuted == 0 at send");
        assertEq(_word(sentMessage, 344), bytes32(0), "body.expirationBlock == 0 (message never expires)");
        assertEq(_word(sentMessage, HOOK_DATA_AT), _word(hookData, 0), "hookData sits at message bytes 376..");
        assertEq(keccak256(hookDataInEvent), keccak256(hookData), "the DepositForBurn event carries hookData too");
    }

    /// @notice Limits: hookData must be non-empty; maxFee must be < amount; the message body is
    ///         capped by the real MessageTransmitterV2.maxMessageBodySize.
    function test_sourceSide_limitChecks() public {
        assertGt(transmitter.maxMessageBodySize(), HOOK_DATA_AT - 148 + 32, "room for a 32-byte hookData");

        address whale = makeAddr("whale");
        deal(MAINNET_USDC, whale, AMOUNT);
        vm.startPrank(whale);
        usdc.approve(TOKEN_MESSENGER_V2, AMOUNT);
        vm.expectRevert(bytes("Hook data is empty"));
        tokenMessenger.depositForBurnWithHook(
            AMOUNT,
            ARBITRUM_DOMAIN,
            _addrWord(address(adapter)),
            MAINNET_USDC,
            _addrWord(address(adapter)),
            0,
            FINALITY_STANDARD,
            new bytes(0)
        );
        vm.expectRevert(bytes("Max fee must be less than amount"));
        tokenMessenger.depositForBurnWithHook(
            AMOUNT,
            ARBITRUM_DOMAIN,
            _addrWord(address(adapter)),
            MAINNET_USDC,
            _addrWord(address(adapter)),
            AMOUNT,
            FINALITY_STANDARD,
            abi.encodePacked(keccak256(_demoPayload()))
        );
        vm.stopPrank();
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Q4a: the positive path on a test attester. Q2/Q3: destinationCaller gating, payload
    // swap-protection, replay.
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice The real attester manager (pranked in setUp) enabled two test keys as attesters;
    ///         signatures from them (threshold is 2 on mainnet) are accepted by the real
    ///         MessageTransmitterV2, whose receiveMessage → TokenMessengerV2.mint path mints real
    ///         USDC to the destination stub — completed by a caller that holds no privilege at all.
    function test_destinationSide_testAttesterSignsHookMessage_adapterRelayMints() public {
        // The chosen positive-path strategy (Q4a): test attesters on the real attester set.
        assertTrue(transmitter.isEnabledAttester(testAttesterA), "test attester A enabled by the real manager");
        assertTrue(transmitter.isEnabledAttester(testAttesterB), "test attester B enabled by the real manager");
        assertEq(transmitter.signatureThreshold(), 2, "mainnet signatureThreshold == 2");

        // A source-adapter burn we did not send, with a swapped payload: rejected BEFORE any relay.
        (bytes memory message, bytes32 nonce) = _craftDestinationMessage(keccak256(_demoPayload()), AMOUNT);
        (, bytes memory wrongAttestation) = _signMessage(message);
        vm.prank(makeAddr("anyCaller"));
        vm.expectRevert(SpikeCctpAdapter.PayloadSwap.selector);
        adapter.complete(_otherPayload(), message, wrongAttestation);
        assertEq(transmitter.usedNonces(nonce), 0, "nothing relayed");
        assertEq(usdc.balanceOf(address(adapter)), 0, "nothing minted");

        // The real relay: any caller hands (payload, message, attestation) to the destination stub;
        // the stub checks the binding and relays; the real chain mints USDC to the stub.
        (bytes32 digest, bytes memory attestation) = _signMessage(message);
        assertEq(digest, keccak256(message), "attestation digest is plain keccak256 of the raw message");
        assertEq(attestation.length, 65 * transmitter.signatureThreshold(), "two 65-byte signatures, ordered");

        uint256 before = usdc.balanceOf(address(adapter));
        vm.prank(makeAddr("anyCaller")); // "completion open to anyone": no role, no key
        adapter.complete(_demoPayload(), message, attestation);

        assertEq(usdc.balanceOf(address(adapter)) - before, AMOUNT, "real USDC minted to the destination stub");
        assertEq(transmitter.usedNonces(nonce), 1, "MessageTransmitterV2 consumed the nonce");
        assertEq(adapter.lastPayloadHash(), keccak256(_demoPayload()), "stub settled the bound payload");
    }

    /// @notice destinationCaller semantics (Q2/Q3): with destinationCaller = the destination adapter,
    ///         only the adapter can relay; a third party calling receiveMessage directly reverts, so
    ///         every mint into the adapter is preceded by its binding checks in the same transaction.
    function test_destinationSide_destinationCallerGatesDirectRelay() public {
        (bytes memory message,) = _craftDestinationMessage(keccak256(_demoPayload()), AMOUNT);
        (, bytes memory attestation) = _signMessage(message);

        vm.prank(makeAddr("notTheAdapter"));
        vm.expectRevert(bytes("Invalid caller for message"));
        transmitter.receiveMessage(message, attestation);
        assertEq(usdc.balanceOf(address(adapter)), 0, "no mint outside the adapter");
    }

    /// @notice Replay (Q3): the MessageTransmitter consumes the nonce at relay; a second completion
    ///         of the same message reverts on the stub's nonce guard before it re-relays.
    function test_destinationSide_replayReverts() public {
        (bytes memory message,) = _craftDestinationMessage(keccak256(_demoPayload()), AMOUNT);
        (, bytes memory attestation) = _signMessage(message);

        vm.prank(makeAddr("anyCaller"));
        adapter.complete(_demoPayload(), message, attestation);
        assertEq(usdc.balanceOf(address(adapter)), AMOUNT);

        vm.prank(makeAddr("anyCaller"));
        vm.expectRevert(SpikeCctpAdapter.NonceReplay.selector);
        adapter.complete(_demoPayload(), message, attestation);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Q5: the negative path on #387's real Circle-attested message (empty hookData).
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice The real message parses at exactly the documented offsets and its hookData field is
    ///         EMPTY (message length 376 = 148 + 228); the stub rejects it before any relay, so a
    ///         genuine Circle transfer without our hook cannot settle an invoice.
    function test_realCircleMessage_emptyHookData_rejected() public {
        assertEq(REAL_MESSAGE.length, HOOK_DATA_AT, "real message body has no hookData bytes");
        assertEq(_u32(REAL_MESSAGE, 4), ARBITRUM_DOMAIN, "sourceDomain 3 (Arbitrum)");
        assertEq(_u32(REAL_MESSAGE, 8), 0, "destinationDomain 0 (Ethereum)");
        assertEq(
            _word(REAL_MESSAGE, 44),
            tokenMessenger.remoteTokenMessengers(ARBITRUM_DOMAIN),
            "header.sender is the registered remote TokenMessengerV2"
        );
        assertEq(_word(REAL_MESSAGE, 76), _addrWord(TOKEN_MESSENGER_V2), "header.recipient == local TokenMessengerV2");
        assertEq(_word(REAL_MESSAGE, 108), bytes32(0), "destinationCaller 0: this one could be relayed by anyone");
        assertEq(_u32(REAL_MESSAGE, 140), FINALITY_STANDARD, "minFinalityThreshold 2000");
        assertEq(_u32(REAL_MESSAGE, 144), FINALITY_STANDARD, "finalityThresholdExecuted 2000 (Circle-assigned)");
        assertEq(
            _word(REAL_MESSAGE, 152),
            _addrWord(0xaf88d065e77c8cC2239327C5EDb3A432268e5831),
            "body.burnToken == Arbitrum USDC"
        );
        assertEq(
            _word(REAL_MESSAGE, 184),
            _addrWord(0xC4A38A50e7319bC1D19a9180d1d3903c0f46DD00),
            "body.mintRecipient == the real transfer's recipient"
        );
        assertEq(uint256(_word(REAL_MESSAGE, 216)), AMOUNT, "body.amount == 2.88 USDC");
        assertEq(
            _word(REAL_MESSAGE, 248),
            _addrWord(0xC4A38A50e7319bC1D19a9180d1d3903c0f46DD00),
            "body.messageSender == the real depositor"
        );
        assertEq(uint256(_word(REAL_MESSAGE, 280)), 0, "body.maxFee == 0 (maxFee=0 attested in the wild)");
        assertEq(uint256(_word(REAL_MESSAGE, 312)), 0, "body.feeExecuted == 0");
        assertEq(_word(REAL_MESSAGE, 344), bytes32(0), "body.expirationBlock == 0");
        assertEq(
            REAL_ATTESTATION.length,
            65 * transmitter.signatureThreshold(),
            "attestation is two 65-byte signatures (threshold 2)"
        );

        // A Circle transfer with empty hookData can never settle an invoice: the payload hash is
        // never empty, so the binding check reverts before receiveMessage.
        vm.prank(makeAddr("anyCaller"));
        vm.expectRevert(SpikeCctpAdapter.PayloadSwap.selector);
        adapter.complete(_demoPayload(), REAL_MESSAGE, REAL_ATTESTATION);
        assertEq(usdc.balanceOf(address(adapter)), 0, "nothing minted");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Demo payload: (account, dispatchNonce, epoch, credit). Task 1's InvoiceV2Lib.encode owns
    ///      the real layout; the spike only demonstrates the hash binding.
    function _demoPayload() internal view returns (bytes memory) {
        return abi.encode(fundAccount, uint64(7), uint64(block.timestamp / 1 hours), uint256(AMOUNT));
    }

    function _otherPayload() internal view returns (bytes memory) {
        return abi.encode(fundAccount, uint64(7), uint64(block.timestamp / 1 hours), uint256(AMOUNT + 1));
    }

    function _addrWord(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    /// @dev Extracts the MessageSent message and the DepositForBurn event's hookData from the
    ///      recorded logs.
    function _captureBurnEvents() internal view returns (bytes memory sentMessage, bytes memory hookData) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 messageSentTopic = keccak256("MessageSent(bytes)");
        bytes32 depositForBurnTopic =
            keccak256("DepositForBurn(address,uint256,address,bytes32,uint32,bytes32,bytes32,uint256,uint32,bytes)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == MESSAGE_TRANSMITTER_V2 && logs[i].topics[0] == messageSentTopic) {
                sentMessage = abi.decode(logs[i].data, (bytes));
            }
            if (logs[i].emitter == TOKEN_MESSENGER_V2 && logs[i].topics[0] == depositForBurnTopic) {
                // Non-indexed: amount, mintRecipient, destinationDomain, destinationTokenMessenger,
                // destinationCaller, maxFee, hookData (burnToken/depositor/minFinality are indexed).
                (
                    uint256 eventAmount,
                    bytes32 eventMintRecipient,
                    uint32 eventDestinationDomain,
                    bytes32 eventDestinationTokenMessenger,
                    bytes32 eventDestinationCaller,
                    uint256 eventMaxFee,
                    bytes memory eventHookData
                ) = abi.decode(logs[i].data, (uint256, bytes32, uint32, bytes32, bytes32, uint256, bytes));
                // The event repeats the burn's parameters; hookData is the last (dynamic) one.
                assertEq(eventAmount, AMOUNT, "DepositForBurn.amount");
                assertEq(eventMintRecipient, _addrWord(address(adapter)), "DepositForBurn.mintRecipient");
                assertEq(eventDestinationDomain, ARBITRUM_DOMAIN, "DepositForBurn.destinationDomain");
                assertEq(
                    eventDestinationTokenMessenger,
                    tokenMessenger.remoteTokenMessengers(ARBITRUM_DOMAIN),
                    "DepositForBurn.destinationTokenMessenger"
                );
                assertEq(eventDestinationCaller, _addrWord(address(adapter)), "DepositForBurn.destinationCaller");
                assertEq(eventMaxFee, 0, "DepositForBurn.maxFee");
                hookData = eventHookData;
            }
        }
        assertTrue(sentMessage.length > 0, "MessageSent not captured");
        assertTrue(hookData.length > 0, "DepositForBurn hookData not captured");
    }

    /// @dev Crafts an Arbitrum→Ethereum burn-with-hook message the way a source adapter would emit
    ///      it and Circle would attest it (nonce + finalityThresholdExecuted filled in). The burn
    ///      token is the real message's Arbitrum USDC so the real TokenMinterV2 maps it to mainnet
    ///      USDC; the header sender is the registered remote TokenMessengerV2 for domain 3.
    function _craftDestinationMessage(bytes32 payloadHash, uint256 amount)
        internal
        view
        returns (bytes memory message, bytes32 nonce)
    {
        nonce = keccak256(abi.encode("cctp-hook-spike", payloadHash, amount)); // nonzero, unused here
        bytes32 burnToken = _word(REAL_MESSAGE, 152); // 0xaf88d065... Arbitrum USDC
        bytes memory hookData = abi.encodePacked(payloadHash);

        message = abi.encodePacked(
            transmitter.version(), // header.version (immutable on the forked contract)
            uint32(ARBITRUM_DOMAIN), // sourceDomain
            transmitter.localDomain(), // destinationDomain: 0 on Ethereum
            nonce,
            tokenMessenger.remoteTokenMessengers(ARBITRUM_DOMAIN), // header.sender: remote TM
            _addrWord(TOKEN_MESSENGER_V2), // header.recipient: local TM
            _addrWord(address(adapter)), // destinationCaller: destination adapter
            uint32(FINALITY_STANDARD), // minFinalityThreshold
            uint32(FINALITY_STANDARD), // finalityThresholdExecuted (Circle-assigned at attestation)
            tokenMessenger.messageBodyVersion(), // body.version
            burnToken,
            _addrWord(address(adapter)), // mintRecipient: destination adapter
            amount,
            _addrWord(sourceAdapter), // messageSender: the trusted sibling
            uint256(0), // maxFee: 0 (R1 credit == burned amount)
            uint256(0), // feeExecuted (0 at format; ≤ maxFee is enforced at the destination)
            uint256(0), // expirationBlock (never expires → anyone can complete at any time)
            hookData
        );
    }

    /// @dev Signs the raw message bytes with BOTH test attesters: Attestable
    ///      ._verifyAttestationSignatures recovers from plain keccak256(message) and requires the
    ///      concatenated signatures to be in increasing order of the recovered attester address.
    function _signMessage(bytes memory message) internal view returns (bytes32 digest, bytes memory attestation) {
        digest = keccak256(message);
        bytes memory sigA;
        bytes memory sigB;
        {
            (uint8 vA, bytes32 rA, bytes32 sA) = vm.sign(testAttesterKeyA, digest);
            (uint8 vB, bytes32 rB, bytes32 sB) = vm.sign(testAttesterKeyB, digest);
            sigA = abi.encodePacked(rA, sA, vA);
            sigB = abi.encodePacked(rB, sB, vB);
        }
        attestation = testAttesterA < testAttesterB ? abi.encodePacked(sigA, sigB) : abi.encodePacked(sigB, sigA);
    }

    function _word(bytes memory data, uint256 offset) internal pure returns (bytes32 word) {
        assembly ("memory-safe") {
            word := mload(add(add(data, 32), offset))
        }
    }

    function _u32(bytes memory data, uint256 offset) internal pure returns (uint32 value) {
        assembly ("memory-safe") {
            value := shr(224, mload(add(add(data, 32), offset)))
        }
    }
}

/// @dev Minimal interfaces over the real mainnet CCTP V2 proxies (only what the spike touches).
interface ICctpTokenMessengerV2 {
    function depositForBurnWithHook(
        uint256 amount,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        address burnToken,
        bytes32 destinationCaller,
        uint256 maxFee,
        uint32 minFinalityThreshold,
        bytes calldata hookData
    ) external;

    function remoteTokenMessengers(uint32 domain) external view returns (bytes32);
    function messageBodyVersion() external view returns (uint32);
    function localMessageTransmitter() external view returns (address);
    function localMinter() external view returns (address);
}

interface ICctpMessageTransmitterV2 {
    function receiveMessage(bytes calldata message, bytes calldata attestation) external returns (bool);
    function version() external view returns (uint32);
    function localDomain() external view returns (uint32);
    function maxMessageBodySize() external view returns (uint256);
    function usedNonces(bytes32 nonce) external view returns (uint256);
    function attesterManager() external view returns (address);
    function enableAttester(address newAttester) external;
    function setSignatureThreshold(uint256 newSignatureThreshold) external;
    function signatureThreshold() external view returns (uint256);
    function isEnabledAttester(address attester) external view returns (bool);
}

/// @title SpikeCctpAdapter
/// @notice Minimal destination-side adapter stub demonstrating the task-6 completion call shape:
///         `complete(payload, message, attestation)` is callable by ANYONE; the stub authenticates
///         the burn (attested message fields), binds the payload via the attested hookData, relays
///         the message as the sole destinationCaller, and verifies the mint by balance delta. It
///         stops at the mint: forwarding to the escrow + release is task 2/3's BridgeAdapterV2 flow.
contract SpikeCctpAdapter {
    error PayloadSwap(); // hookData in the attested message != keccak256(payload)
    error UntrustedSource(); // the burn's messageSender is not the trusted sibling
    error WrongRecipient(); // header/body do not address this adapter
    error NotFinalized(); // finalityThresholdExecuted < 2000 (R7: standard finality only)
    error NonceReplay(); // defense in depth; MessageTransmitterV2 also enforces
    error MintMismatch(); // minted amount != the attested burned amount

    ICctpMessageTransmitterV2 public immutable messageTransmitter;
    ICctpTokenMessengerV2 public immutable tokenMessenger;
    IERC20 public immutable usdc;
    bytes32 public trustedSibling; // the source adapter's address for this source (write-once in v2)

    mapping(bytes32 => bool) public usedNonces;
    bytes32 public lastPayloadHash;

    uint256 internal constant HOOK_DATA_AT = 376;

    constructor(ICctpMessageTransmitterV2 mt, ICctpTokenMessengerV2 tm, IERC20 usdc_) {
        messageTransmitter = mt;
        tokenMessenger = tm;
        usdc = usdc_;
    }

    function setTrustedSibling(bytes32 sibling) external {
        require(trustedSibling == bytes32(0), "sibling is write-once");
        trustedSibling = sibling;
    }

    /// @notice The completion entrypoint. `payload` is the invoice payload whose release is asked
    ///         for; `message`+`attestation` are Circle's attested message and signature(s). No
    ///         extra arguments are accepted — everything else must come from the attested message
    ///         (Circle's wrapper-contract rule), so a forwarding caller cannot alter parameters.
    function complete(bytes calldata payload, bytes calldata message, bytes calldata attestation) external {
        // ── Parse the header and body at the offsets documented in CCTP_HOOK_SPIKE.md ──
        require(message.length >= HOOK_DATA_AT, "message too short");
        bytes32 nonce = _word(message, 12);
        bytes32 headerRecipient = _word(message, 76);
        bytes32 destinationCaller = _word(message, 108);
        uint32 finalityThresholdExecuted = _u32(message, 144);
        bytes32 bodyBurnToken = _word(message, 152);
        bytes32 bodyMintRecipient = _word(message, 184);
        uint256 bodyAmount = uint256(_word(message, 216));
        bytes32 bodyMessageSender = _word(message, 248);
        uint256 bodyMaxFee = uint256(_word(message, 280));
        uint256 bodyFeeExecuted = uint256(_word(message, 312));
        bytes calldata hookData = message[HOOK_DATA_AT:];

        // ── Bind the payload FIRST: the attested hookData IS the 32-byte payload hash (Circle
        //    attests the message bytes that contain it). An empty hookData (a genuine Circle
        //    transfer without our hook) and a swapped payload both fail here, before any relay.
        bytes32 payloadHash = keccak256(payload);
        if (hookData.length != 32 || _word(hookData, 0) != payloadHash) revert PayloadSwap();
        // credit inside the payload must equal the attested burned amount (R1)
        (,,, uint256 credit) = abi.decode(payload, (address, uint64, uint64, uint256));
        if (credit != bodyAmount) revert PayloadSwap();

        // ── Authenticate the burn (what the protocol attests) ──
        if (headerRecipient != bytes32(uint256(uint160(address(tokenMessenger))))) revert WrongRecipient();
        if (destinationCaller != bytes32(uint256(uint160(address(this))))) revert WrongRecipient();
        if (finalityThresholdExecuted < 2000) revert NotFinalized();
        if (bodyMintRecipient != bytes32(uint256(uint160(address(this))))) revert WrongRecipient();
        if (bodyMessageSender != trustedSibling) revert UntrustedSource();
        if (bodyMaxFee != 0 || bodyFeeExecuted != 0) revert MintMismatch(); // fee must be zero
        bodyBurnToken; // the SOURCE token; the minted local asset is bound by balance delta below

        // ── Replay: MessageTransmitterV2 consumes the nonce; the stub records it too ──
        if (usedNonces[nonce]) revert NonceReplay();
        usedNonces[nonce] = true;

        // ── Relay as the sole destinationCaller; the real chain mints USDC to this adapter ──
        uint256 balanceBefore = usdc.balanceOf(address(this));
        require(messageTransmitter.receiveMessage(message, attestation), "receiveMessage failed");
        uint256 minted = usdc.balanceOf(address(this)) - balanceBefore;
        if (minted != bodyAmount) revert MintMismatch();

        // (Task 6: the base adapter then hands the minted USDC to the escrow and releases it.)
        lastPayloadHash = keccak256(payload);
    }

    function _word(bytes calldata data, uint256 offset) internal pure returns (bytes32 word) {
        assembly ("memory-safe") {
            word := calldataload(add(data.offset, offset))
        }
    }

    function _u32(bytes calldata data, uint256 offset) internal pure returns (uint32 value) {
        assembly ("memory-safe") {
            value := shr(224, calldataload(add(data.offset, offset)))
        }
    }
}
