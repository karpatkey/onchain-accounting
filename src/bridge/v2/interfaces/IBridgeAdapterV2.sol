// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

interface IBridgeAdapterV2 {
    /// Chain-agnostic adapter id (protocol and version), e.g. keccak256("CCIP/v2").
    function adapterId() external view returns (bytes32);

    /// The escrow this adapter serves (immutable).
    function escrow() external view returns (address);

    /// R1: protocol minimum delivery for sending `amount` of `token` to `dstChainId`, in canonical 18 decimals.
    function quoteCredit(uint64 dstChainId, address token, uint256 amount) external view returns (uint256 credit);

    /// R4: the write-once trusted remote adapter on `chainId`, zero if unset. The escrow refuses to enable release on
    /// a route whose source sibling is unset.
    function trustedSibling(uint64 chainId) external view returns (bytes32);

    /// Called by the escrow after it transferred `amount` of `token` to the adapter. Sends `payload` (InvoiceV2Lib-encoded)
    /// with the funds through the protocol, paying the native fee from `msg.value` and refunding the rest to the fund.
    /// Only the escrow may call it.
    function send(bytes calldata payload, address token, uint256 amount) external payable;
}
