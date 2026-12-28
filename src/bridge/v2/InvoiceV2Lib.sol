// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

/// @title InvoiceV2Lib
/// @notice The authenticated payload of a bridge v2 transfer, and the arithmetic every escrow and adapter must agree on.
/// @dev Spec: fund-mandate-lab `docs/specs/2026-12-15-crosschain-nav-and-bridge-settlement-design.md` (draft 9) §3
///      counters, R1 credit, R4 authentication. The source escrow builds the invoice at dispatch; the adapter carries
///      `encode(invoice)` inside what its protocol authenticates (CCIP message data, Stargate composeMsg); CCTP carries
///      `hash(invoice)` in the attested `hookData`. The destination books `credit` under (`routeId`, `asset`,
///      `epoch`), so every field the counters key on is inside the authenticated bytes.
///
///      Wire format: `abi.encode(VERSION, sourceChainId, destinationChainId, adapterId, fund, asset, nonce, epoch,
///      credit, dispatchedAt)`, ten 32-byte words. Fixed length on purpose: `decode` rejects any other length, so a
///      payload cannot carry trailing data that one side reads and the other ignores.
library InvoiceV2Lib {
    /// @notice Payload format version, the first word. A later format gets a new version, so a payload of one format
    ///         is never decoded as another.
    uint8 internal constant VERSION = 1;

    /// @notice Decimals of the canonical scale credits are expressed in (R1).
    uint8 internal constant CANONICAL_DECIMALS = 18;

    /// @notice Largest token decimals the canonical conversions accept. 10**36 is far inside uint256, and no
    ///         counter-eligible asset comes close; the bound keeps the conversions' exponents small and explicit.
    uint8 internal constant MAX_DECIMALS = 36;

    uint256 internal constant ENCODED_LENGTH = 10 * 32;

    /// @param sourceChainId EVM chain id of the dispatching escrow.
    /// @param destinationChainId EVM chain id of the releasing escrow.
    /// @param adapterId Chain-agnostic adapter identity (protocol and version), not an address: adapter addresses
    ///        differ per chain because their constructors take per-chain protocol contracts (spec §2 decision 10).
    /// @param fund The fund account the transfer belongs to (the same Safe address on every chain).
    /// @param asset Economic asset id the counters key on (spec R8); each end maps it to its local token.
    /// @param nonce Per-escrow dispatch counter; with the source chain it makes the invoice unique.
    /// @param epoch Dispatch epoch, `epochOf(dispatchedAt, epochLength)` of the source escrow (spec §3).
    /// @param credit Protocol minimum delivery in canonical 18-decimal units, fixed at dispatch (spec R1).
    /// @param dispatchedAt Source block timestamp at dispatch, seconds.
    struct Invoice {
        uint64 sourceChainId;
        uint64 destinationChainId;
        bytes32 adapterId;
        address fund;
        bytes32 asset;
        uint64 nonce;
        uint64 epoch;
        uint256 credit;
        uint64 dispatchedAt;
    }

    error InvalidPayloadLength(uint256 length);
    error UnsupportedVersion(uint8 version);
    error ZeroEpochLength();
    error DecimalsTooLarge(uint8 decimals);

    function encode(Invoice memory invoice) internal pure returns (bytes memory) {
        return abi.encode(
            VERSION,
            invoice.sourceChainId,
            invoice.destinationChainId,
            invoice.adapterId,
            invoice.fund,
            invoice.asset,
            invoice.nonce,
            invoice.epoch,
            invoice.credit,
            invoice.dispatchedAt
        );
    }

    /// @dev Reverts on any length but `ENCODED_LENGTH`, on an unknown version, and (through `abi.decode`) on a word
    ///      whose high bits do not fit its type, so one byte string decodes to exactly one invoice.
    function decode(bytes memory data) internal pure returns (Invoice memory invoice) {
        if (data.length != ENCODED_LENGTH) revert InvalidPayloadLength(data.length);
        uint8 version;
        (
            version,
            invoice.sourceChainId,
            invoice.destinationChainId,
            invoice.adapterId,
            invoice.fund,
            invoice.asset,
            invoice.nonce,
            invoice.epoch,
            invoice.credit,
            invoice.dispatchedAt
        ) = abi.decode(data, (uint8, uint64, uint64, bytes32, address, bytes32, uint64, uint64, uint256, uint64));
        if (version != VERSION) revert UnsupportedVersion(version);
    }

    /// @notice The value CCTP binds in `hookData`, and the invoice's identity for replay guards.
    function hash(Invoice memory invoice) internal pure returns (bytes32) {
        return keccak256(encode(invoice));
    }

    /// @notice Route id the counters key on (spec §3): (source chain, destination chain, adapter).
    function routeId(uint64 sourceChainId, uint64 destinationChainId, bytes32 adapterId)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(sourceChainId, destinationChainId, adapterId));
    }

    function routeIdOf(Invoice memory invoice) internal pure returns (bytes32) {
        return routeId(invoice.sourceChainId, invoice.destinationChainId, invoice.adapterId);
    }

    /// @notice Dispatch epoch of a timestamp (spec §3): `floor(timestamp / epochLength)`.
    function epochOf(uint64 timestamp, uint64 epochLength) internal pure returns (uint64) {
        if (epochLength == 0) revert ZeroEpochLength();
        return timestamp / epochLength;
    }

    /// @notice Token units to canonical 18-decimal units. Rounds down for tokens with more than 18 decimals, so a
    ///         credit never exceeds what the protocol guarantees (R1).
    function toCanonical(uint256 amount, uint8 decimals) internal pure returns (uint256) {
        if (decimals > MAX_DECIMALS) revert DecimalsTooLarge(decimals);
        if (decimals <= CANONICAL_DECIMALS) return amount * 10 ** (CANONICAL_DECIMALS - decimals);
        return amount / 10 ** (decimals - CANONICAL_DECIMALS);
    }

    /// @notice Canonical 18-decimal units to token units. Rounds down for tokens with fewer than 18 decimals; for
    ///         those, `fromCanonical(toCanonical(x, d), d) == x`.
    function fromCanonical(uint256 canonical, uint8 decimals) internal pure returns (uint256) {
        if (decimals > MAX_DECIMALS) revert DecimalsTooLarge(decimals);
        if (decimals <= CANONICAL_DECIMALS) return canonical / 10 ** (CANONICAL_DECIMALS - decimals);
        return canonical * 10 ** (decimals - CANONICAL_DECIMALS);
    }
}
