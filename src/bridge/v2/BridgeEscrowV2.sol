// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IBridgeAdapterV2} from "./interfaces/IBridgeAdapterV2.sol";
import {IBridgeEscrowV2} from "./interfaces/IBridgeEscrowV2.sol";
import {InvoiceV2Lib} from "./InvoiceV2Lib.sol";

/// @title BridgeEscrowV2
/// @notice Holds the per-fund bridge counters and passes dispatched or released ERC20s through to the bridge.
/// @dev Implements spec §3 and R1, R2, R8 and R9. Native ETH is deliberately out of scope for v2.0.
contract BridgeEscrowV2 is IBridgeEscrowV2, ReentrancyGuard {
    using SafeERC20 for IERC20;

    enum InvoiceStatus {
        None,
        Dispatched,
        Closed
    }

    struct Route {
        uint64 srcChainId;
        uint64 dstChainId;
        bytes32 adapterId;
        bool isSource;
        bool isDestination;
    }

    address public immutable override fund;
    address public immutable override governance;
    uint64 public immutable override epochLength;
    address public override closer;
    uint64 public override nonce;

    mapping(bytes32 adapterId => address adapter) public registeredAdapter;
    mapping(bytes32 routeId => Route route) private _routes;
    mapping(bytes32 routeId => bool exists) private _routeExists;
    bytes32[] private _routeIds;
    mapping(bytes32 routeId => bytes32[] assets) private _assets;

    mapping(bytes32 routeId => mapping(bytes32 asset => address token)) public override registeredToken;
    mapping(bytes32 routeId => bool eligible) public override isDispatchEligible;
    mapping(bytes32 routeId => bool enabled) public override isReleaseEnabled;
    mapping(bytes32 routeId => uint256 count) public override wrongAssetDeliveries;

    mapping(bytes32 routeId => mapping(bytes32 asset => mapping(uint64 epoch => uint256 amount))) private _sentAt;
    mapping(bytes32 routeId => mapping(bytes32 asset => mapping(uint64 epoch => uint256 amount))) private _receivedAt;
    mapping(bytes32 routeId => mapping(bytes32 asset => uint256 amount)) public override sentTotal;
    mapping(bytes32 routeId => mapping(bytes32 asset => uint256 amount)) public override receivedTotal;

    mapping(bytes32 invoiceHash => InvoiceStatus status) public invoiceStatus;
    mapping(bytes32 invoiceHash => bool wasReleased) public released;

    error ZeroAddress();
    error ZeroEpochLength();
    error ZeroAmount();
    error ZeroAmountReceived();
    error ZeroCredit();
    error ChainIdTooLarge(uint256 chainId);
    error TimestampTooLarge(uint256 timestamp);
    error UnauthorizedGovernance(address caller);
    error UnauthorizedFund(address caller);
    error UnauthorizedCloser(address caller);
    error UnauthorizedAdapter(bytes32 adapterId, address caller);
    error AdapterAlreadyRegistered(bytes32 adapterId);
    error AdapterNotRegistered(bytes32 adapterId);
    error AdapterConfigurationMismatch(
        bytes32 expectedAdapterId, address adapter, bytes32 reportedAdapterId, address reportedEscrow
    );
    error RouteNotRegistered(bytes32 routeId);
    error RouteAssetNotRegistered(bytes32 routeId, bytes32 asset);
    error RouteAssetAlreadyRegistered(bytes32 routeId, bytes32 asset);
    error InvalidRoute(uint64 srcChainId, uint64 dstChainId, uint256 currentChainId);
    error RouteNotSource(bytes32 routeId);
    error RouteNotDestination(bytes32 routeId);
    error DispatchNotEligible(bytes32 routeId);
    error ReleaseNotEnabled(bytes32 routeId);
    error ReleaseAlreadyEnabled(bytes32 routeId);
    error SiblingNotSet(bytes32 routeId);
    error TokenNotContract(address token);
    error AdapterReceiptMismatch(uint256 sent, uint256 received);
    error WrongDestinationChain(uint64 destinationChainId, uint256 currentChainId);
    error WrongFund(address invoiceFund);
    error InvoiceAlreadyReleased(bytes32 invoiceHash);
    error InvoiceNotDispatched(bytes32 invoiceHash);
    error InvalidEpochRange(uint64 fromEpoch, uint64 toEpoch);
    error CounterRangeTooLarge(uint256 length);

    modifier onlyGovernance() {
        if (msg.sender != governance) revert UnauthorizedGovernance(msg.sender);
        _;
    }

    modifier onlyFund() {
        if (msg.sender != fund) revert UnauthorizedFund(msg.sender);
        _;
    }

    constructor(address fund_, address governance_, uint64 epochLength_) {
        if (fund_ == address(0) || governance_ == address(0)) revert ZeroAddress();
        if (epochLength_ == 0) revert ZeroEpochLength();
        fund = fund_;
        governance = governance_;
        epochLength = epochLength_;
    }

    /// @dev The adapter's own immutable identity and escrow binding prevent accidental or cross-escrow registration.
    function registerAdapter(bytes32 adapterId, address adapter) external override onlyGovernance {
        if (adapter == address(0)) revert ZeroAddress();
        if (registeredAdapter[adapterId] != address(0)) revert AdapterAlreadyRegistered(adapterId);
        if (adapter.code.length == 0) {
            revert AdapterConfigurationMismatch(adapterId, adapter, bytes32(0), address(0));
        }

        IBridgeAdapterV2 candidate = IBridgeAdapterV2(adapter);
        bytes32 reportedAdapterId = candidate.adapterId();
        address reportedEscrow = candidate.escrow();
        if (reportedAdapterId != adapterId || reportedEscrow != address(this)) {
            revert AdapterConfigurationMismatch(adapterId, adapter, reportedAdapterId, reportedEscrow);
        }
        // The adapter must also expose the base's `trustedSibling` getter: `enableRelease` refuses a route whose
        // adapter sibling is unset, so an adapter without the getter could never release for a route — and would
        // have burned this write-once adapter id here.
        (bool probeOk,) =
            adapter.staticcall(abi.encodeWithSelector(IBridgeAdapterV2.trustedSibling.selector, uint64(0)));
        if (!probeOk) revert AdapterConfigurationMismatch(adapterId, adapter, reportedAdapterId, reportedEscrow);

        registeredAdapter[adapterId] = adapter;
        emit AdapterRegistered(adapterId, adapter);
    }

    /// @dev R8 makes a route/asset token immutable after registration; the destination mapping cannot drift later.
    function registerRoute(uint64 srcChainId, uint64 dstChainId, bytes32 adapterId, bytes32 asset, address token)
        external
        override
        onlyGovernance
    {
        if (token == address(0)) revert ZeroAddress();
        // Write-once (R8): an address without code would brick the route (every dispatch reverts) or classify every
        // real delivery as a wrong-asset delivery, with no way to correct it.
        if (token.code.length == 0) revert TokenNotContract(token);
        if (registeredAdapter[adapterId] == address(0)) revert AdapterNotRegistered(adapterId);

        uint256 currentChainId = block.chainid;
        if (currentChainId > type(uint64).max) revert ChainIdTooLarge(currentChainId);
        bool isSource = srcChainId == currentChainId;
        bool isDestination = dstChainId == currentChainId;
        if (isSource == isDestination) {
            // Covers srcChainId == dstChainId too: equal ids are both this chain or both remote.
            revert InvalidRoute(srcChainId, dstChainId, currentChainId);
        }

        bytes32 routeId = InvoiceV2Lib.routeId(srcChainId, dstChainId, adapterId);
        if (registeredToken[routeId][asset] != address(0)) revert RouteAssetAlreadyRegistered(routeId, asset);

        // The route id hashes (src, dst, adapter), so the same id always means the same route and flags: the
        // record is written once and every later call only registers another asset on it.
        if (!_routeExists[routeId]) {
            _routeExists[routeId] = true;
            Route storage route = _routes[routeId];
            route.srcChainId = srcChainId;
            route.dstChainId = dstChainId;
            route.adapterId = adapterId;
            route.isSource = isSource;
            route.isDestination = isDestination;
            _routeIds.push(routeId);
        }

        registeredToken[routeId][asset] = token;
        _assets[routeId].push(asset);
        emit RouteRegistered(routeId, asset, srcChainId, dstChainId, adapterId, token, isSource);
    }

    function setDispatchEligible(bytes32 routeId, bool on) external override onlyGovernance {
        if (!_routeExists[routeId]) revert RouteNotRegistered(routeId);
        if (!_routes[routeId].isSource) revert RouteNotSource(routeId);

        isDispatchEligible[routeId] = on;
        emit DispatchEligibilityUpdated(routeId, on);
    }

    /// @dev Once a destination accepts a route, it cannot disable release and strand an authenticated delivery (R9).
    ///      The adapter's sibling for the route's source must be set first: siblings are write-once, so enabling an
    ///      unwired route would leave it accepting no source at all, permanently.
    function enableRelease(bytes32 routeId) external override onlyGovernance {
        if (!_routeExists[routeId]) revert RouteNotRegistered(routeId);
        Route storage route = _routes[routeId];
        if (!route.isDestination) revert RouteNotDestination(routeId);
        if (isReleaseEnabled[routeId]) revert ReleaseAlreadyEnabled(routeId);
        if (IBridgeAdapterV2(registeredAdapter[route.adapterId]).trustedSibling(route.srcChainId) == bytes32(0)) {
            revert SiblingNotSet(routeId);
        }

        isReleaseEnabled[routeId] = true;
        emit ReleaseEnabled(routeId);
    }

    function setCloser(address newCloser) external override onlyGovernance {
        address previousCloser = closer;
        closer = newCloser;
        emit CloserUpdated(previousCloser, newCloser);
    }

    /// @dev R1 fixes credit at dispatch from the measured amount; atomically storing it before `send` keeps both sides
    ///      tied to one invoice even if a bridge adapter or token calls back. `msg.value` is the protocol's native fee,
    ///      forwarded untouched to the adapter (which refunds any excess to the fund); the escrow never holds ETH.
    function dispatch(bytes32 adapterId, uint64 dstChainId, bytes32 asset, uint256 amount)
        external
        payable
        override
        onlyFund
        nonReentrant
        returns (bytes32 invoiceHash)
    {
        uint64 srcChainId = _toUint64(block.chainid);

        bytes32 routeId = InvoiceV2Lib.routeId(srcChainId, dstChainId, adapterId);
        address tokenAddress = registeredToken[routeId][asset];
        if (!_routeExists[routeId] || tokenAddress == address(0)) revert RouteAssetNotRegistered(routeId, asset);
        if (!isDispatchEligible[routeId]) revert DispatchNotEligible(routeId);
        if (amount == 0) revert ZeroAmount();

        address adapter = registeredAdapter[adapterId];
        IERC20 token = IERC20(tokenAddress);
        uint256 balanceBefore = token.balanceOf(address(this));
        token.safeTransferFrom(fund, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - balanceBefore;
        if (received == 0) revert ZeroAmountReceived();

        uint256 credit = IBridgeAdapterV2(adapter).quoteCredit(dstChainId, tokenAddress, received);
        if (credit == 0) revert ZeroCredit();

        uint64 dispatchedAt = _toUint64Timestamp(block.timestamp);
        uint64 epoch = InvoiceV2Lib.epochOf(dispatchedAt, epochLength);
        uint64 invoiceNonce = nonce + 1;
        nonce = invoiceNonce;

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.Invoice({
            sourceChainId: srcChainId,
            destinationChainId: dstChainId,
            adapterId: adapterId,
            fund: fund,
            asset: asset,
            nonce: invoiceNonce,
            epoch: epoch,
            credit: credit,
            dispatchedAt: dispatchedAt
        });
        bytes memory payload = InvoiceV2Lib.encode(invoice);
        invoiceHash = keccak256(payload);

        // No duplicate-hash check: the per-escrow nonce makes every payload unique.

        invoiceStatus[invoiceHash] = InvoiceStatus.Dispatched;
        _sentAt[routeId][asset][epoch] += credit;
        sentTotal[routeId][asset] += credit;

        // Measured, not assumed: a token that charges on this hop would leave the adapter short of `received`, and
        // the adapter's balance check could then be met by other deliveries' parked funds.
        uint256 adapterBefore = token.balanceOf(adapter);
        token.safeTransfer(adapter, received);
        uint256 adapterReceived = token.balanceOf(adapter) - adapterBefore;
        if (adapterReceived != received) revert AdapterReceiptMismatch(received, adapterReceived);
        IBridgeAdapterV2(adapter).send{value: msg.value}(payload, tokenAddress, received);

        emit InvoiceDispatched(invoiceHash, routeId, asset, epoch, invoiceNonce, credit, tokenAddress, received);
    }

    /// @dev R2 books the authenticated dispatch credit but forwards the adapter's actual token and delivered amount.
    function release(bytes calldata payload, address token, uint256 delivered) external override nonReentrant {
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        address adapter = registeredAdapter[invoice.adapterId];
        if (msg.sender != adapter) revert UnauthorizedAdapter(invoice.adapterId, msg.sender);
        if (invoice.destinationChainId != block.chainid) {
            revert WrongDestinationChain(invoice.destinationChainId, block.chainid);
        }
        if (invoice.fund != fund) revert WrongFund(invoice.fund);

        bytes32 routeId = InvoiceV2Lib.routeIdOf(invoice);
        address expectedToken = registeredToken[routeId][invoice.asset];
        if (!_routeExists[routeId] || expectedToken == address(0)) {
            revert RouteAssetNotRegistered(routeId, invoice.asset);
        }
        // No `route.isDestination` check: `invoice.destinationChainId == block.chainid` was just checked and the
        // registered route under this id was registered with that destination.
        if (!isReleaseEnabled[routeId]) revert ReleaseNotEnabled(routeId);

        bytes32 invoiceHash = keccak256(payload);
        if (released[invoiceHash]) revert InvoiceAlreadyReleased(invoiceHash);
        released[invoiceHash] = true;
        _receivedAt[routeId][invoice.asset][invoice.epoch] += invoice.credit;
        receivedTotal[routeId][invoice.asset] += invoice.credit;
        if (token != expectedToken) ++wrongAssetDeliveries[routeId];

        IERC20(token).safeTransferFrom(msg.sender, fund, delivered);
        emit InvoiceReleased(invoiceHash, routeId, invoice.asset, invoice.epoch, invoice.credit, token, delivered);
    }

    /// @dev Closing is operations metadata only; R1/R2 counters remain the source and destination accounting record.
    function markClosed(bytes32 invoiceHash) external override {
        if (msg.sender != closer) revert UnauthorizedCloser(msg.sender);
        if (invoiceStatus[invoiceHash] != InvoiceStatus.Dispatched) revert InvoiceNotDispatched(invoiceHash);

        invoiceStatus[invoiceHash] = InvoiceStatus.Closed;
        emit InvoiceClosed(invoiceHash);
    }

    function sentAt(bytes32 routeId, bytes32 asset, uint64 epoch) external view override returns (uint256) {
        return _sentAt[routeId][asset][epoch];
    }

    function receivedAt(bytes32 routeId, bytes32 asset, uint64 epoch) external view override returns (uint256) {
        return _receivedAt[routeId][asset][epoch];
    }

    /// @dev Bounds builder reads to 256 epochs so one query stays predictable and old counters can be derived from
    ///      the total minus a bounded recent window.
    function counterRange(bytes32 routeId, bytes32 asset, bool source, uint64 fromEpoch, uint64 toEpoch)
        external
        view
        override
        returns (uint256[] memory values)
    {
        if (toEpoch < fromEpoch) revert InvalidEpochRange(fromEpoch, toEpoch);
        uint256 length = uint256(toEpoch) - fromEpoch + 1;
        if (length > 256) revert CounterRangeTooLarge(length);

        values = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            uint64 epoch = fromEpoch + uint64(i);
            values[i] = source ? _sentAt[routeId][asset][epoch] : _receivedAt[routeId][asset][epoch];
        }
    }

    function routeCount() external view override returns (uint256) {
        return _routeIds.length;
    }

    function routeAt(uint256 index)
        external
        view
        override
        returns (bytes32 routeId, uint64 srcChainId, uint64 dstChainId, bytes32 adapterId)
    {
        routeId = _routeIds[index];
        Route storage route = _routes[routeId];
        return (routeId, route.srcChainId, route.dstChainId, route.adapterId);
    }

    function assetsOf(bytes32 routeId) external view override returns (bytes32[] memory) {
        return _assets[routeId];
    }

    function _toUint64(uint256 value) private pure returns (uint64) {
        if (value > type(uint64).max) revert ChainIdTooLarge(value);
        return uint64(value);
    }

    function _toUint64Timestamp(uint256 value) private pure returns (uint64) {
        if (value > type(uint64).max) revert TimestampTooLarge(value);
        return uint64(value);
    }
}
