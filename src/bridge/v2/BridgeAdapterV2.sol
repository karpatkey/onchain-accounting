// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IBridgeAdapterV2} from "./interfaces/IBridgeAdapterV2.sol";
import {IBridgeEscrowV2} from "./interfaces/IBridgeEscrowV2.sol";
import {InvoiceV2Lib} from "./InvoiceV2Lib.sol";

/// @title BridgeAdapterV2
/// @notice Abstract base for v2 bridge adapters. It owns the parts of the spec every adapter shares — the escrow
///         binding, the write-once trusted siblings, inbound authentication of the payload against the protocol's
///         authenticated source, native-fee refunds, and the park-and-release path for deliveries — so a concrete
///         adapter only implements its protocol's outbound send, credit quote and protocol-level callback checks.
/// @dev Spec `docs/specs/2026-12-15-crosschain-nav-and-bridge-settlement-design.md` (draft 9):
///      - R4 (authentication): the escrow is the only `send` caller; `escrow`, `adapterId`, `governance` and `fund`
///        are constructor-set; there is no `initialize`. The trusted sibling per chain is write-once. The escrow
///        refuses `enableRelease` on a route whose sibling is unset, so a sibling is always fixed before its route
///        can release. `_deliver` checks the protocol-authenticated sender against the sibling and the payload
///        against the authenticated source, this adapter, this chain and this fund, before anything is parked.
///      - R2 (funded pass-through): the escrow pulls exactly `delivered` of `token` via an allowance that is reset
///        to zero after every release attempt.
///      - R5 (parked deliveries): a delivery that cannot release now is parked, and `releaseParked` is the only
///        exit for parked funds: no `recoverStuckAssets`, no `emergencyWithdraw`, no completion role. Parked
///        claims are backed: the adapter tracks the parked total per token and reverts any send or delivery that
///        would leave its balance below it, so one delivery can never spend another's parked funds.
///      - R7 (finality): the concrete adapter's constructor writes each source's finality delay via
///        `_setFinalityDelay`; the base parks until `dispatchedAt + finalityDelayOf[srcChainId]`.
///      The base carries no reentrancy guard on purpose: `send` runs inside the escrow's lock, and the delivery
///      state changes are keyed writes made before any external call, guarded by the replay check below.
/// @author KPK
abstract contract BridgeAdapterV2 is IBridgeAdapterV2 {
    using SafeERC20 for IERC20;

    /// @notice A delivery held on the adapter: the token and amount it was delivered with, and the time from which
    ///         `releaseParked` may push it through the escrow (R5). `token != 0` marks a parked record.
    struct Parked {
        address token;
        uint64 releasableAt;
        uint256 amount;
    }

    /// @notice The escrow this adapter serves (immutable; R4).
    address public immutable override escrow;

    /// @notice Chain-agnostic adapter identity (protocol and version), the key both escrows register (immutable).
    bytes32 public immutable override adapterId;

    /// @notice The fund's governance, the same address the escrow enforces on its R9 setters. Read from the escrow
    ///         rather than taken as a constructor argument, so the two can never disagree; the read also proves the
    ///         escrow address has code at deploy time.
    address public immutable governance;

    /// @notice The fund the escrow serves (immutable there too): the only payee of releases and fee refunds.
    address public immutable fund;

    /// @dev Per-chain trusted remote adapter (R4): the authenticated source sender `_deliver` accepts, and the
    ///      destination concrete adapters send to. Write-once.
    mapping(uint64 chainId => bytes32 sibling) private _trustedSibling;

    /// @dev Parked deliveries by payload hash (R5). The payload itself is emitted with the park event, not stored:
    ///      `releaseParked` re-hashes the caller's bytes, so the log is enough to make the release permissionless.
    mapping(bytes32 payloadHash => Parked record) private _parked;

    /// @notice Sum of parked amounts per token: the part of the adapter's balance owed to parked deliveries.
    mapping(address token => uint256 amount) public parkedTotal;

    /// @notice Minimum source-dispatch finality delay for each source chain, in seconds (R7). 0 for a lane final on
    ///         arrival. Written once per chain by the concrete adapter's constructor, through `_setFinalityDelay`.
    mapping(uint64 srcChainId => uint64 delaySeconds) public finalityDelayOf;

    /// @dev Replay guard (defence in depth; the escrow also guards): set on every delivery, immediate or parked,
    ///      so a second delivery of the same payload reverts at the adapter instead of parking funds whose
    ///      release the escrow would refuse forever.
    mapping(bytes32 payloadHash => bool delivered) private _delivered;

    error ZeroEscrow();
    error UnauthorizedGovernance(address caller);
    error ZeroSibling();
    error SiblingNotEvmAddress(bytes32 sibling);
    error SiblingAlreadySet(uint64 chainId, bytes32 sibling);
    error OnlyEscrow(address caller);
    error InsufficientBalance(address token, uint256 required, uint256 balance);
    error SendOverspent(address token, uint256 amount, uint256 spent);
    error UnbackedParkedFunds(address token, uint256 parked, uint256 balance);
    error FeeRefundFailed(address fund, uint256 amount);
    error UntrustedSource(uint64 srcChainId, bytes32 sender);
    error PayloadSourceChainMismatch(uint64 authenticatedChainId, uint64 payloadSourceChainId);
    error PayloadAdapterIdMismatch(bytes32 payloadAdapterId);
    error PayloadDestinationChainMismatch(uint64 payloadDestinationChainId, uint256 currentChainId);
    error PayloadFundMismatch(address payloadFund, address fund);
    error InvalidDelivery(address token, uint256 amount);
    error AlreadyDelivered(bytes32 payloadHash);
    error NotParked(bytes32 payloadHash);
    error NotReleasableYet(bytes32 payloadHash, uint64 releasableAt);

    event TrustedSiblingSet(uint64 indexed chainId, bytes32 sibling);
    event SendRemainderReturned(address indexed token, uint256 amount);
    event DeliveryParked(
        bytes32 indexed payloadHash, address token, uint256 amount, uint64 releasableAt, bytes payload
    );
    event DeliveryParkedOnRevert(
        bytes32 indexed payloadHash, address token, uint256 amount, uint64 releasableAt, bytes payload, bytes reason
    );

    /// @dev R4: no initialize. The escrow and adapter id are the base's whole trusted configuration; a concrete
    ///      adapter's constructor adds its immutable protocol contracts and source-id maps.
    constructor(address escrow_, bytes32 adapterId_) {
        if (escrow_ == address(0)) revert ZeroEscrow();
        escrow = escrow_;
        adapterId = adapterId_;
        governance = IBridgeEscrowV2(escrow_).governance();
        fund = IBridgeEscrowV2(escrow_).fund();
    }

    //
    // Governance
    //

    /// @notice Sets the trusted sibling adapter on `chainId` (R4). Governance only, write-once: no overwrite, no
    ///         clear. The escrow refuses to enable release on a route until its sibling is set, so a set sibling is
    ///         the only one a route ever releases for.
    function setTrustedSibling(uint64 chainId, bytes32 sibling) external {
        if (msg.sender != governance) revert UnauthorizedGovernance(msg.sender);
        if (sibling == bytes32(0)) revert ZeroSibling();
        // Every adapter is an EVM contract, and CCIP truncates the outbound receiver to 20 bytes, so a wider
        // sibling could never be reached — inbound it would also never match the 20-byte authenticated sender.
        if (uint256(sibling) > uint256(type(uint160).max)) revert SiblingNotEvmAddress(sibling);
        bytes32 current = _trustedSibling[chainId];
        if (current != bytes32(0)) revert SiblingAlreadySet(chainId, current);

        _trustedSibling[chainId] = sibling;
        emit TrustedSiblingSet(chainId, sibling);
    }

    /// @inheritdoc IBridgeAdapterV2
    function trustedSibling(uint64 chainId) public view override returns (bytes32) {
        return _trustedSibling[chainId];
    }

    //
    // Outbound (escrow-driven)
    //

    /// @inheritdoc IBridgeAdapterV2
    /// @dev R4: the escrow is the only caller; it measured that this adapter received `amount`. The balance must
    ///      cover `amount` on top of the parked total, the concrete `_send` may only draw on what this dispatch
    ///      brought it (`spent <= amount`), and the balance must still cover the parked total afterwards, so a
    ///      send can never consume other deliveries' funds. Whatever the send did not pull from `amount` (e.g.
    ///      Stargate dust from `_ld2sd` rounding) returns to the fund with an event, and any native value the
    ///      concrete send did not spend (an over-paid fee, a protocol refund to this adapter) follows in the same
    ///      call.
    ///      Constraint on concrete adapters: `_send` must not leave the token balance above its entry value (a
    ///      protocol that returns tokens synchronously). The spend is measured as a decrease, so that case
    ///      underflows and reverts the whole dispatch: fail-closed, but such an adapter needs its own handling.
    function send(bytes calldata payload, address token, uint256 amount) external payable override {
        if (msg.sender != escrow) revert OnlyEscrow(msg.sender);
        uint256 required = parkedTotal[token] + amount;
        uint256 balanceBefore = IERC20(token).balanceOf(address(this));
        if (balanceBefore < required) revert InsufficientBalance(token, required, balanceBefore);
        // Underflow-free: `msg.value` is already part of the balance. A `_send` that spends more than `msg.value`
        // underflows below and reverts, so stray ETH on the adapter is never spent on a fee.
        uint256 nativeBefore = address(this).balance - msg.value;

        _send(InvoiceV2Lib.decode(payload), payload, token, amount);

        // Measured, not assumed: the escrow credited this dispatch with exactly `amount`, so a bigger draw would
        // come from parked or untracked funds.
        uint256 spent = balanceBefore - IERC20(token).balanceOf(address(this));
        if (spent > amount) revert SendOverspent(token, amount, spent);
        uint256 remainder = amount - spent;
        if (remainder != 0) {
            IERC20(token).safeTransfer(fund, remainder);
            emit SendRemainderReturned(token, remainder);
        }
        // Checked after the last token debit: a token that charges the sender an extra fee on transfer (a fee
        // switch turned on later) would otherwise let the refund eat other deliveries' parked balances.
        _requireBacked(token);
        uint256 unspent = address(this).balance - nativeBefore;
        if (unspent != 0) {
            (bool ok,) = fund.call{value: unspent}("");
            if (!ok) revert FeeRefundFailed(fund, unspent);
        }
    }

    //
    // Inbound (concrete adapters call after their protocol-level checks)
    //

    /// @notice Books a delivery whose source the protocol authenticated. Reverts on an untrusted sender, a payload
    ///         that does not match the authenticated source, this adapter, this chain or this fund, a replay, or an
    ///         unbacked amount; otherwise releases now or parks (and emits), so a reverting escrow never reverts the
    ///         protocol callback (R5).
    /// @dev The payload checks run before anything can park: a payload the escrow refuses permanently (wrong
    ///      adapter, chain or fund) would otherwise park into a `releaseParked` that reverts forever.
    /// @param srcChainId Source chain the protocol authenticated (from its own source id).
    /// @param srcSender Source sender the protocol authenticated, left-padded to 32 bytes.
    function _deliver(uint64 srcChainId, bytes32 srcSender, bytes memory payload, address token, uint256 delivered)
        internal
    {
        bytes32 sibling = _trustedSibling[srcChainId];
        if (sibling == bytes32(0) || srcSender != sibling) revert UntrustedSource(srcChainId, srcSender);

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        if (invoice.sourceChainId != srcChainId) revert PayloadSourceChainMismatch(srcChainId, invoice.sourceChainId);
        if (invoice.adapterId != adapterId) revert PayloadAdapterIdMismatch(invoice.adapterId);
        if (invoice.destinationChainId != block.chainid) {
            revert PayloadDestinationChainMismatch(invoice.destinationChainId, block.chainid);
        }
        if (invoice.fund != fund) revert PayloadFundMismatch(invoice.fund, fund);
        // A zero delivery is not rejected: spec §3 books a short delivery at its credit and forwards what arrived, and
        // reverting the protocol callback would leave the transfer neither released nor parked.
        if (token == address(0)) revert InvalidDelivery(token, delivered);

        bytes32 hash = keccak256(payload);
        if (_delivered[hash]) revert AlreadyDelivered(hash);
        _delivered[hash] = true;

        uint64 releasableAt = invoice.dispatchedAt + finalityDelayOf[srcChainId];
        if (releasableAt <= block.timestamp) {
            // Approve exactly `delivered`, let the escrow pull, reset the approval (R2's funded pass-through).
            IERC20(token).forceApprove(escrow, delivered);
            try IBridgeEscrowV2(escrow).release(payload, token, delivered) {}
            catch Panic(uint256 code) {
                _park(hash, token, delivered, releasableAt);
                emit DeliveryParkedOnRevert(
                    hash, token, delivered, releasableAt, payload, abi.encodeWithSignature("Panic(uint256)", code)
                );
            } catch (bytes memory reason) {
                _park(hash, token, delivered, releasableAt);
                emit DeliveryParkedOnRevert(hash, token, delivered, releasableAt, payload, reason);
            }
            IERC20(token).forceApprove(escrow, 0);
        } else {
            _park(hash, token, delivered, releasableAt);
            emit DeliveryParked(hash, token, delivered, releasableAt, payload);
        }
        // An over-reported `delivered` would have been pulled from, or parked against, other deliveries' funds.
        _requireBacked(token);
    }

    //
    // Permissionless release of parked deliveries (R5: the only exit for parked funds)
    //

    /// @notice Releases a parked delivery once its delay has passed. Anyone may call it with the payload bytes from
    ///         the park event; the escrow re-validates the payload, the route and its own replay guard.
    /// @dev A failing release reverts this whole call, restoring the record and the parked total, so the delivery
    ///      stays retryable. The token and amount are the recorded ones, never the caller's.
    function releaseParked(bytes calldata payload) external {
        bytes32 hash = keccak256(payload);
        Parked memory record = _parked[hash];
        if (record.token == address(0)) revert NotParked(hash);
        if (block.timestamp < record.releasableAt) revert NotReleasableYet(hash, record.releasableAt);

        delete _parked[hash];
        parkedTotal[record.token] -= record.amount;

        IERC20(record.token).forceApprove(escrow, record.amount);
        IBridgeEscrowV2(escrow).release(payload, record.token, record.amount);
        IERC20(record.token).forceApprove(escrow, 0);
        // A release that debits more than its record (a sender-side transfer fee) must not draw down the other
        // parked claims: roll it back instead, leaving this delivery parked and retryable.
        _requireBacked(record.token);
    }

    /// @notice The parked record for `hash`, zeroed if the hash is not parked.
    function parkedOf(bytes32 hash) external view returns (Parked memory record) {
        record = _parked[hash];
    }

    //
    // Concrete-adapter hooks
    //

    /// @notice Sends `amount` of `token` with the authenticated `payload` through the adapter's protocol, paying any
    ///         native fee from `msg.value`. The base refunds whatever value is left afterwards.
    function _send(InvoiceV2Lib.Invoice memory invoice, bytes calldata payload, address token, uint256 amount)
        internal
        virtual;

    /// @dev Concrete constructors only: writes the per-source finality delay (R7) every delivery on `chainId`
    ///      parks behind. The map has no setter, so a concrete adapter fixes its delays at construction.
    function _setFinalityDelay(uint64 chainId, uint64 delaySeconds) internal {
        finalityDelayOf[chainId] = delaySeconds;
    }

    //
    // Internals
    //

    function _park(bytes32 hash, address token, uint256 amount, uint64 releasableAt) private {
        _parked[hash] = Parked({token: token, releasableAt: releasableAt, amount: amount});
        parkedTotal[token] += amount;
    }

    function _requireBacked(address token) private view {
        uint256 parked = parkedTotal[token];
        if (parked == 0) return;
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance < parked) revert UnbackedParkedFunds(token, parked, balance);
    }
}
