// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ICircleTokenMessengerV2} from "src/bridge/adapters/interfaces/ICircleTokenMessengerV2.sol";
import {IMessageTransmitter} from "@chainlink/src/v0.8/ccip/pools/USDC/IMessageTransmitter.sol";

/// @title CctpProvenanceMocks
/// @notice Mocks for the re-architected CCTP provenance model.
/// @dev The adapter mints USDC to ITSELF on the destination chain (mintRecipient == destinationCaller ==
///      adapter) and verifies the attested CCTP message before the base forwards the minted USDC to the
///      escrow. These mocks follow the real CCTP V2 layout (checked against a real attested mainnet message
///      in test/bridge/fork/CctpBridgeAdapter.realMessage.fork.t.sol):
///        - the header `recipient` is the destination TokenMessengerV2, NOT the mint recipient;
///        - the body carries mintRecipient and messageSender (the burn's depositor);
///        - MockProvenanceMessageTransmitter.receiveMessage mints to the BODY mintRecipient and rejects replays.

interface IMintableERC20 {
    function mint(address to, uint256 amount) external;
}

/// @notice Builds CCTP V2 messages in the real layout.
/// @dev Full CCTP V2 message layout (Circle MessageV2 + BurnMessageV2). Byte offsets in brackets:
///        version[0..4] sourceDomain[4..8] destinationDomain[8..12] nonce[12..44]
///        sender[44..76] recipient[76..108] destinationCaller[108..140]
///        minFinalityThreshold[140..144] finalityThresholdExecuted[144..148] messageBody[148..]
///      BurnMessageV2 body (offsets relative to message start, body begins at byte 148):
///        body.version[148..152] burnToken[152..184] mintRecipient[184..216] amount[216..248]
///        messageSender[248..280] maxFee[280..312] feeExecuted[312..344] expirationBlock[344..376]
library CctpProvenanceMessage {
    /// @notice The fields of a CCTP V2 burn message that the adapter reads.
    struct Fields {
        uint32 sourceDomain;
        uint32 destDomain;
        bytes32 nonce;
        address tokenMessenger; // header recipient: the destination TokenMessengerV2
        address destinationCaller;
        address burnToken;
        address mintRecipient; // body mintRecipient
        uint256 amount;
        address messageSender; // body messageSender: the burn's depositor (the source adapter)
    }

    /// @notice Build a CCTP V2 message (376 bytes: 148 header + 228 body, no hookData).
    function build(Fields memory f) internal pure returns (bytes memory message) {
        message = new bytes(376);

        bytes32 recipientWord = bytes32(uint256(uint160(f.tokenMessenger)));
        bytes32 callerWord = bytes32(uint256(uint160(f.destinationCaller)));
        bytes32 burnTokenWord = bytes32(uint256(uint160(f.burnToken)));
        bytes32 mintRecipientWord = bytes32(uint256(uint160(f.mintRecipient)));
        bytes32 senderWord = bytes32(uint256(uint160(f.messageSender)));
        uint32 sourceDomain = f.sourceDomain;
        uint32 destDomain = f.destDomain;
        bytes32 nonce = f.nonce;
        uint256 amount = f.amount;

        // Each mstore writes a 32-byte word at the field's offset. Fields are written in increasing offset
        // order and a word only spills zeros past its field into bytes a later write overwrites, so every
        // field survives.
        assembly ("memory-safe") {
            let base := add(message, 32) // first data byte
            mstore(add(base, 4), shl(224, sourceDomain))
            mstore(add(base, 8), shl(224, destDomain))
            mstore(add(base, 12), nonce)
            // sender @44 (the source TokenMessengerV2) — left as zero
            mstore(add(base, 76), recipientWord)
            mstore(add(base, 108), callerWord)
            // minFinalityThreshold @140 / finalityThresholdExecuted @144 / body version @148 — left zero
            mstore(add(base, 152), burnTokenWord)
            mstore(add(base, 184), mintRecipientWord)
            mstore(add(base, 216), amount)
            mstore(add(base, 248), senderWord)
            // maxFee @280 / feeExecuted @312 / expirationBlock @344 — left zero
        }
    }
}

/// @notice Mock MessageTransmitter for the provenance model: mints to the body mintRecipient (the
///         adapter) and rejects replayed messages, simulating Circle's attested receiveMessage.
/// @dev Real CCTP mints the local token that TokenMinterV2 maps from the source burnToken. The unit tests use
///      one token address on both chains, so this mock mints the burnToken itself.
contract MockProvenanceMessageTransmitter is IMessageTransmitter {
    uint32 private immutable _LOCAL_DOMAIN;
    uint32 public constant VERSION = 0;
    mapping(bytes32 => bool) public receivedMessages;

    event MessageReceived(bytes32 messageHash, uint32 sourceDomain, bytes32 nonce);

    constructor(uint32 domain) {
        _LOCAL_DOMAIN = domain;
    }

    /// @inheritdoc IMessageTransmitter
    /// @dev Mints `amount` (body bytes 216-248) of the burnToken (bytes 152-184) to the body mintRecipient
    ///      (bytes 184-216), as the real TokenMessengerV2 does when the transmitter hands it the body. Reverts
    ///      on replay — modelling Circle's nonce-tracking transmitter. A real transmitter additionally
    ///      verifies `attestation`.
    function receiveMessage(
        bytes calldata message,
        bytes calldata /* attestation */
    )
        external
        override
        returns (bool)
    {
        require(message.length >= 376, "Message too short");

        bytes32 messageHash = keccak256(message);
        require(!receivedMessages[messageHash], "Message already received");
        receivedMessages[messageHash] = true;

        uint32 sourceDomain = uint32(bytes4(message[4:8]));
        bytes32 nonce = bytes32(message[12:44]);
        address token = address(uint160(uint256(bytes32(message[152:184]))));
        address recipient = address(uint160(uint256(bytes32(message[184:216]))));
        uint256 amount = uint256(bytes32(message[216:248]));

        IMintableERC20(token).mint(recipient, amount);

        emit MessageReceived(messageHash, sourceDomain, nonce);
        return true;
    }

    function localDomain() external view override returns (uint32) {
        return _LOCAL_DOMAIN;
    }

    function version() external pure override returns (uint32) {
        return VERSION;
    }
}

/// @notice Mock TokenMessengerV2 for the provenance model: pulls and holds the burned USDC on the
///         source chain (no return value, matching the real V2 ABI).
contract MockProvenanceTokenMessenger is ICircleTokenMessengerV2 {
    using SafeERC20 for IERC20;

    uint64 public nonce;

    event DepositForBurn(
        uint256 amount,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        address burnToken,
        bytes32 destinationCaller,
        uint256 maxFee,
        uint32 minFinalityThreshold
    );

    function depositForBurn(
        uint256 amount,
        uint32 destinationDomain,
        bytes32 mintRecipient,
        address burnToken,
        bytes32 destinationCaller,
        uint256 maxFee,
        uint32 minFinalityThreshold
    ) external override {
        IERC20(burnToken).safeTransferFrom(msg.sender, address(this), amount);
        nonce++;
        emit DepositForBurn(
            amount, destinationDomain, mintRecipient, burnToken, destinationCaller, maxFee, minFinalityThreshold
        );
    }
}
