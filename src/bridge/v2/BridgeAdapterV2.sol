// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IBridgeAdapterV2} from "./interfaces/IBridgeAdapterV2.sol";
import {IBridgeEscrowV2} from "./interfaces/IBridgeEscrowV2.sol";
import {InvoiceV2Lib} from "./InvoiceV2Lib.sol";

/// @title BridgeAdapterV2
/// @notice Abstract base for v2 bridge adapters. It owns the parts of the spec every adapter shares — the escrow
///         binding, the write-once trusted siblings, and the park-and-release path for deliveries — so a concrete
///         adapter only implements its protocol's outbound send, credit quote and authenticated inbound callback.
/// @dev Spec `docs/specs/2026-12-15-crosschain-nav-and-bridge-settlement-design.md` (draft 9):
///      - R4 (authentication): the escrow is the only `send` caller, `escrow`, `adapterId` and the governance
///        address are constructor-set, and there is no `initialize` and no lever that repoints them after deploy.
///        The trusted sibling per source is write-once and can only be set before the escrow enabled release on
///        that adapter's route. `_deliver` is internal: releasing always flows through a concrete adapter's
///        protocol-authenticated callback, so completion is open to anyone wherever the protocol authenticates.
///      - R2 (funded pass-through): the adapter holds the delivered tokens and the escrow pulls exactly
///        `delivered` of `token` via an allowance that is reset to zero after every release attempt.
///      - R5 (parked deliveries): a delivery that cannot release immediately is parked with its payload bytes,
///        and `releaseParked` is the only exit for parked funds: no `recoverStuckAssets`, no `emergencyWithdraw`,
///        no completion role, no setter of protocol contracts or source maps.
///      - R7 (finality): the concrete adapter sets `releasableAt` per its finality rule; the base parks until it.
///      The base carries no reentrancy guard on purpose: the escrow guards its own counters, and the adapter's
///      state changes are independent keyed writes whose only cross-check is the replay guard below, so a
///      re-entering token or protocol callback cannot corrupt accounting.
/// @author KPK
abstract contract BridgeAdapterV2 is IBridgeAdapterV2 {
    using SafeERC20 for IERC20;

    /// @notice A delivery held on the adapter: the token and amount it was delivered with, and the time from which
    ///         `releaseParked` may push it through the escrow (R5). `token != 0` marks a parked record.
    struct Parked {
        address token;
        uint256 amount;
        uint64 releasableAt;
    }

    /// @notice The escrow this adapter serves (immutable; R4).
    address public immutable override escrow;

    /// @notice Chain-agnostic adapter identity (protocol and version), the key both escrows register (immutable).
    bytes32 public immutable override adapterId;

    /// @notice The fund's governance, the same address the escrow enforces on its R9 setters. Read from the escrow
    ///         (IBridgeEscrowV2 exposes it) rather than taken as a constructor argument, so the adapter's
    ///         governance can never disagree with the escrow's; the read also proves the escrow address has code
    ///         at deploy time.
    address public immutable governance;

    /// @dev Per-source trusted remote adapter (R4): the concrete adapter releases only for protocol messages
    ///      whose authenticated source sender equals this. Write-once, and only before the escrow enabled release
    ///      on the route from that source to this chain.
    mapping(uint64 srcChainId => bytes32 sibling) private _trustedSibling;

    /// @dev Parked deliveries by payload hash (R5). The payload bytes are kept too: the hash cannot be reversed,
    ///      so storing them is what makes the release permissionless — anyone can read the exact bytes to call
    ///      `releaseParked` with.
    mapping(bytes32 payloadHash => Parked record) private _parked;
    mapping(bytes32 payloadHash => bytes payload) private _payloadOf;

    /// @dev Replay guard (defence in depth; the escrow also guards): set on every delivery, immediate or parked,
    ///      so a second delivery of the same payload reverts at the adapter instead of parking funds whose
    ///      release the escrow would refuse forever.
    mapping(bytes32 payloadHash => bool delivered) private _delivered;

    error ZeroEscrow();
    error ChainIdTooLarge(uint256 chainId);
    error UnauthorizedGovernance(address caller);
    error ZeroSibling();
    error SiblingAlreadySet(uint64 srcChainId, bytes32 sibling);
    error SiblingSetAfterEnable(uint64 srcChainId, bytes32 routeId);
    error OnlyEscrow(address caller);
    error InsufficientBalance(address token, uint256 amount, uint256 balance);
    error InvalidDelivery(address token, uint256 amount);
    error AlreadyDelivered(bytes32 payloadHash);
    error NotParked(bytes32 payloadHash);
    error NotReleasableYet(bytes32 payloadHash, uint64 releasableAt);

    event TrustedSiblingSet(uint64 indexed srcChainId, bytes32 sibling);
    event DeliveryParked(bytes32 indexed payloadHash, address token, uint256 amount, uint64 releasableAt);
    event DeliveryParkedOnRevert(
        bytes32 indexed payloadHash, address token, uint256 amount, uint64 releasableAt, bytes reason
    );

    /// @dev R4: no initialize. The escrow and adapter id are the base's whole trusted configuration; a concrete
    ///      adapter's constructor adds its immutable protocol contracts and source-id maps.
    constructor(address escrow_, bytes32 adapterId_) {
        if (escrow_ == address(0)) revert ZeroEscrow();
        escrow = escrow_;
        adapterId = adapterId_;
        governance = IBridgeEscrowV2(escrow_).governance();
    }

    //
    // Governance
    //

    /// @notice Sets the trusted sibling adapter on `srcChainId` (R4). Governance only, write-once: no overwrite,
    ///      no clear, and refused once the escrow has enabled release on the route from `srcChainId` to this
    ///      chain — the sibling must be wired before the adapter is enabled, or a source cannot be replaced.
    /// @dev The route is `(srcChainId, this chain, this adapter)`: the same key the destination escrow enables.
    function setTrustedSibling(uint64 srcChainId, bytes32 sibling) external {
        if (msg.sender != governance) revert UnauthorizedGovernance(msg.sender);
        if (sibling == bytes32(0)) revert ZeroSibling();
        if (_trustedSibling[srcChainId] != bytes32(0)) {
            revert SiblingAlreadySet(srcChainId, _trustedSibling[srcChainId]);
        }
        if (block.chainid > type(uint64).max) revert ChainIdTooLarge(block.chainid);
        bytes32 routeId = InvoiceV2Lib.routeId(srcChainId, uint64(block.chainid), adapterId);
        if (IBridgeEscrowV2(escrow).isReleaseEnabled(routeId)) revert SiblingSetAfterEnable(srcChainId, routeId);

        _trustedSibling[srcChainId] = sibling;
        emit TrustedSiblingSet(srcChainId, sibling);
    }

    /// @notice The trusted sibling set for `srcChainId`, or zero if unset.
    function trustedSibling(uint64 srcChainId) external view returns (bytes32) {
        return _trustedSibling[srcChainId];
    }

    //
    // Outbound (escrow-driven)
    //

    /// @inheritdoc IBridgeAdapterV2
    /// @dev R4: the escrow is the only caller, and it has already pulled the tokens from the fund. The balance
    ///      check (not equality: the adapter may legitimately hold parked funds of the same token) proves the
    ///      escrow actually transferred `amount` before the concrete `_send` moves it into the protocol.
    ///      Decoding here rejects a malformed payload before it leaves the adapter.
    function send(bytes calldata payload, address token, uint256 amount) external payable override {
        if (msg.sender != escrow) revert OnlyEscrow(msg.sender);
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance < amount) revert InsufficientBalance(token, amount, balance);

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        _send(invoice, payload, token, amount);
    }

    //
    // Inbound (concrete adapters call after authenticating the protocol message and the sibling)
    //

    /// @notice Books an authenticated delivery. Reverts on a bad payload or a replayed one; parks (and emits)
    ///      when the delivery cannot release now, so a reverting escrow never reverts the protocol callback (R5).
    /// @dev A concrete adapter MUST call this only after authenticating the protocol message and checking the
    ///      source sender against `trustedSibling` (R4); this base cannot do that part.
    ///      `releasableAt` is the adapter's finality rule (R7): pass the current time for a lane that is final on
    ///      arrival (CCIP, CCTP), `payload.dispatchedAt + finalityDelay` for one that is not (Stargate).
    function _deliver(bytes memory payload, address token, uint256 delivered, uint64 releasableAt) internal {
        // Decoding is the payload validation, and it is load-bearing before any parking: a payload the escrow
        // could not decode would make `releaseParked` revert forever, stranding the parked funds (R5).
        InvoiceV2Lib.decode(payload);
        // A zero delivery is not rejected: spec §3 books a short delivery at its credit and forwards what arrived, and
        // reverting the protocol callback would leave the transfer neither released nor parked.
        if (token == address(0)) revert InvalidDelivery(token, delivered);

        bytes32 hash = keccak256(payload);
        if (_delivered[hash]) revert AlreadyDelivered(hash);
        _delivered[hash] = true;

        if (releasableAt <= block.timestamp) {
            // Approve exactly `delivered`, let the escrow pull, reset the approval (R2's funded pass-through,
            // as the legacy `_fundAndRelease`). A reverting escrow parks instead of reverting the callback, so
            // the protocol can never strand a delivery it has already handed over.
            IERC20(token).forceApprove(escrow, delivered);
            // On success the escrow has booked the credit and pulled; on revert the catch parks.
            try IBridgeEscrowV2(escrow).release(payload, token, delivered) {}
            catch Panic(uint256 code) {
                _parkOnRevert(
                    hash, payload, token, delivered, releasableAt, abi.encodeWithSignature("Panic(uint256)", code)
                );
            } catch (bytes memory reason) {
                _parkOnRevert(hash, payload, token, delivered, releasableAt, reason);
            }
            // Reset in both outcomes: on success the escrow pulled, on failure the allowance is unused, and a
            // standing approval on the adapter must never linger.
            IERC20(token).forceApprove(escrow, 0);
        } else {
            _parkRecord(hash, payload, token, delivered, releasableAt);
            emit DeliveryParked(hash, token, delivered, releasableAt);
        }
    }

    //
    // Permissionless release of parked deliveries (R5: the only exit for parked funds)
    //

    /// @notice Releases a parked delivery once its delay has passed. Anyone may call it: the payload's hash must
    ///      be parked here, and the escrow re-validates the payload, the route and its own replay guard.
    /// @dev Ordered so a revert leaves the record intact: the escrow's revert (e.g. release not yet enabled)
    ///      rolls the deletion back with this call, keeping the delivery retryable. The parked token and amount
    ///      are the ones recorded at delivery, never the caller's.
    function releaseParked(bytes calldata payload) external {
        bytes32 hash = keccak256(payload);
        Parked memory record = _parked[hash];
        if (record.token == address(0)) revert NotParked(hash);
        if (block.timestamp < record.releasableAt) revert NotReleasableYet(hash, record.releasableAt);

        delete _parked[hash];
        delete _payloadOf[hash];

        IERC20(record.token).forceApprove(escrow, record.amount);
        IBridgeEscrowV2(escrow).release(payload, record.token, record.amount);
        IERC20(record.token).forceApprove(escrow, 0);
    }

    /// @notice The parked record for `hash`, zeroed if the hash is not parked.
    function parkedOf(bytes32 hash) external view returns (Parked memory record) {
        record = _parked[hash];
    }

    /// @notice The payload bytes parked with `hash`, from which anyone can build the `releaseParked` call.
    function parkedPayload(bytes32 hash) external view returns (bytes memory payload) {
        payload = _payloadOf[hash];
    }

    //
    // Concrete-adapter hooks
    //

    /// @notice Sends `amount` of `token` with the authenticated `payload` through the adapter's protocol. The
    ///      adapter received the tokens from the escrow (balance-checked in `send`) and must forward them all.
    function _send(InvoiceV2Lib.Invoice memory invoice, bytes calldata payload, address token, uint256 amount)
        internal
        virtual;

    //
    // Internals
    //

    /// @dev Parks a delivery that failed to release now, still releasable immediately (its delay has passed), and
    ///      emits the escrow's revert reason so watchers know what to fix before calling `releaseParked` (R5).
    function _parkOnRevert(
        bytes32 hash,
        bytes memory payload,
        address token,
        uint256 amount,
        uint64 releasableAt,
        bytes memory reason
    ) private {
        _parkRecord(hash, payload, token, amount, releasableAt);
        emit DeliveryParkedOnRevert(hash, token, amount, releasableAt, reason);
    }

    /// @dev Writes the parked record and keeps the payload bytes for the later release.
    function _parkRecord(bytes32 hash, bytes memory payload, address token, uint256 amount, uint64 releasableAt)
        private
    {
        _parked[hash] = Parked({token: token, amount: amount, releasableAt: releasableAt});
        _payloadOf[hash] = payload;
    }
}
