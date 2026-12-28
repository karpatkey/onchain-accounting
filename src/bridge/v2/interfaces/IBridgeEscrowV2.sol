// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

interface IBridgeEscrowV2 {
    event AdapterRegistered(bytes32 indexed adapterId, address indexed adapter);
    event RouteRegistered(
        bytes32 indexed routeId,
        bytes32 indexed asset,
        uint64 srcChainId,
        uint64 dstChainId,
        bytes32 adapterId,
        address token,
        bool isSource
    );
    event DispatchEligibilityUpdated(bytes32 indexed routeId, bool eligible);
    event ReleaseEnabled(bytes32 indexed routeId);
    event CloserUpdated(address indexed previousCloser, address indexed newCloser);
    event InvoiceDispatched(
        bytes32 indexed invoiceHash,
        bytes32 indexed routeId,
        bytes32 indexed asset,
        uint64 epoch,
        uint64 nonce,
        uint256 credit,
        address token,
        uint256 amount
    );
    event InvoiceReleased(
        bytes32 indexed invoiceHash,
        bytes32 indexed routeId,
        bytes32 indexed asset,
        uint64 epoch,
        uint256 credit,
        address token,
        uint256 delivered
    );
    event InvoiceClosed(bytes32 indexed invoiceHash);

    function fund() external view returns (address);
    function governance() external view returns (address);
    function epochLength() external view returns (uint64);
    function closer() external view returns (address);
    function nonce() external view returns (uint64);

    function registerAdapter(bytes32 adapterId, address adapter) external;
    /// @notice The write-once per-id adapter slot (zero until registered); the wiring scripts read it live to
    ///         gate a dispatch batch on the destination escrow actually holding the recorded adapter.
    function registeredAdapter(bytes32 adapterId) external view returns (address);
    function registerRoute(uint64 srcChainId, uint64 dstChainId, bytes32 adapterId, bytes32 asset, address token)
        external;
    function setDispatchEligible(bytes32 routeId, bool on) external;
    function enableRelease(bytes32 routeId) external;
    function setCloser(address newCloser) external;

    /// @notice Payable: `msg.value` is the protocol's native messaging fee (CCIP, LayerZero), paid by the fund with
    ///         the call and forwarded to the adapter. The adapter refunds any excess to the fund.
    function dispatch(bytes32 adapterId, uint64 dstChainId, bytes32 asset, uint256 amount)
        external
        payable
        returns (bytes32 invoiceHash);
    function release(bytes calldata payload, address token, uint256 delivered) external;
    function markClosed(bytes32 invoiceHash) external;

    function sentAt(bytes32 routeId, bytes32 asset, uint64 epoch) external view returns (uint256);
    function receivedAt(bytes32 routeId, bytes32 asset, uint64 epoch) external view returns (uint256);
    function sentTotal(bytes32 routeId, bytes32 asset) external view returns (uint256);
    function receivedTotal(bytes32 routeId, bytes32 asset) external view returns (uint256);
    function counterRange(bytes32 routeId, bytes32 asset, bool source, uint64 fromEpoch, uint64 toEpoch)
        external
        view
        returns (uint256[] memory values);

    function routeCount() external view returns (uint256);
    function routeAt(uint256 index)
        external
        view
        returns (bytes32 routeId, uint64 srcChainId, uint64 dstChainId, bytes32 adapterId);
    function assetsOf(bytes32 routeId) external view returns (bytes32[] memory);
    function registeredToken(bytes32 routeId, bytes32 asset) external view returns (address);
    function isDispatchEligible(bytes32 routeId) external view returns (bool);
    function isReleaseEnabled(bytes32 routeId) external view returns (bool);
    function wrongAssetDeliveries(bytes32 routeId) external view returns (uint256);
}
