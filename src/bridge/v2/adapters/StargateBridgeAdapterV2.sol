// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BridgeAdapterV2} from "src/bridge/v2/BridgeAdapterV2.sol";
import {IBridgeEscrowV2} from "src/bridge/v2/interfaces/IBridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {
    ILayerZeroComposer,
    IStargate,
    OFTComposeMsgCodec,
    OFTReceipt,
    MessagingFee,
    SendParam
} from "src/bridge/adapters/interfaces/IStargateInterfaces.sol";

/// @title StargateBridgeAdapterV2
/// @notice Immutable Stargate V2/OFT adapter for escrow bridge v2.
/// @dev Quotes and sends the same source-local Stargate minimum, carries the authenticated invoice unchanged, and
///      parks inbound deliveries until the immutable source-chain finality delay has passed.
contract StargateBridgeAdapterV2 is BridgeAdapterV2, ILayerZeroComposer {
    using SafeERC20 for IERC20;
    using OFTComposeMsgCodec for bytes;

    bytes32 public constant STARGATE_ADAPTER_ID = keccak256("Stargate/v2");

    // LayerZero V2 Type 3 executor option: worker 1, lzCompose option 3, index 0, gas and zero value.
    uint16 private constant _TYPE_3 = 3;
    uint8 private constant _EXECUTOR_WORKER_ID = 1;
    uint8 private constant _LZ_COMPOSE_OPTION = 3;
    uint16 private constant _COMPOSE_INDEX = 0;
    uint16 private constant _COMPOSE_OPTION_DATA_LENGTH = 34;

    /// @dev The parked mainnet-fork callback measured 387,250 gas; 500,000 leaves about 23% headroom.
    uint128 public constant COMPOSE_GAS_LIMIT = 500_000;

    /// @notice LayerZero V2 endpoint allowed to call `lzCompose`.
    address public immutable endpoint;

    /// @notice Stargate pool for each local token. Both maps are constructor-populated and have no setters.
    mapping(address token => address pool) public poolForToken;
    mapping(address pool => address token) public tokenForPool;

    /// @notice LayerZero endpoint id for each configured remote EVM chain.
    mapping(uint64 chainId => uint32 eid) public eidForChainId;

    /// @notice EVM chain id for each configured LayerZero endpoint id.
    mapping(uint32 eid => uint64 chainId) public chainIdForEid;

    /// @notice Minimum source-dispatch finality delay for each source chain, in seconds.
    mapping(uint64 chainId => uint64 seconds_) public finalityDelayForChainId;

    error ZeroEndpoint();
    error InvalidArrayLengths();
    error InvalidToken(address token);
    error InvalidPool(address pool);
    error PoolTokenMismatch(address pool, address expectedToken, address actualToken);
    error DuplicateToken(address token);
    error DuplicatePool(address pool);
    error InvalidChainConfiguration(uint64 chainId, uint32 eid);
    error DuplicateChainId(uint64 chainId);
    error DuplicateEid(uint32 eid);
    error ZeroFinalityDelay(uint64 chainId);
    error UnknownToken(address token);
    error UnknownChain(uint64 chainId);
    error UntrustedSibling(uint64 dstChainId);
    error InsufficientNativeFee(uint256 supplied, uint256 required);
    error FeeRefundFailed(address fund, uint256 amount);
    error OnlyEndpoint(address caller);
    error InvalidComposeMessage();
    error UnregisteredPool(address pool);
    error UnknownSourceEid(uint32 eid);
    error UntrustedComposeFrom(uint64 srcChainId, bytes32 supplied, bytes32 expected);
    error SourceChainMismatch(uint64 expected, uint64 actual);
    error AdapterIdMismatch(bytes32 expected, bytes32 actual);
    error DestinationChainMismatch(uint256 expected, uint64 actual);
    error QuotedCreditMismatch(uint256 expected, uint256 actual);
    error InsufficientDeliveredBalance(address token, uint256 delivered, uint256 balance);

    constructor(
        address escrow_,
        address endpoint_,
        address[] memory tokens_,
        address[] memory pools_,
        uint64[] memory chainIds_,
        uint32[] memory eids_,
        uint64[] memory finalityDelays_
    ) BridgeAdapterV2(escrow_, STARGATE_ADAPTER_ID) {
        if (endpoint_ == address(0)) revert ZeroEndpoint();
        if (
            tokens_.length != pools_.length || chainIds_.length != eids_.length
                || eids_.length != finalityDelays_.length
        ) {
            revert InvalidArrayLengths();
        }
        endpoint = endpoint_;

        for (uint256 i; i < tokens_.length; ++i) {
            address token = tokens_[i];
            address pool = pools_[i];
            if (token == address(0) || token.code.length == 0) revert InvalidToken(token);
            if (pool == address(0) || pool.code.length == 0) revert InvalidPool(pool);
            if (poolForToken[token] != address(0)) revert DuplicateToken(token);
            if (tokenForPool[pool] != address(0)) revert DuplicatePool(pool);

            address actualToken = IStargate(pool).token();
            if (actualToken != token) revert PoolTokenMismatch(pool, token, actualToken);

            poolForToken[token] = pool;
            tokenForPool[pool] = token;
        }

        for (uint256 i; i < chainIds_.length; ++i) {
            uint64 chainId = chainIds_[i];
            uint32 eid = eids_[i];
            if (chainId == 0 || eid == 0) revert InvalidChainConfiguration(chainId, eid);
            if (finalityDelays_[i] == 0) revert ZeroFinalityDelay(chainId);
            if (eidForChainId[chainId] != 0) revert DuplicateChainId(chainId);
            if (chainIdForEid[eid] != 0) revert DuplicateEid(eid);

            eidForChainId[chainId] = eid;
            chainIdForEid[eid] = chainId;
            finalityDelayForChainId[chainId] = finalityDelays_[i];
        }
    }

    /// @notice Returns Stargate's minimum delivered amount in canonical 18-decimal units.
    /// @dev The quote uses the same destination, token, amount and options as `_send`.
    function quoteCredit(uint64 dstChainId, address token, uint256 amount) external view override returns (uint256) {
        SendParam memory sendParam = _buildSendParam(dstChainId, token, amount, bytes(""));
        uint256 minimumAmountLD = _quoteMinimum(poolForToken[token], sendParam);
        return InvoiceV2Lib.toCanonical(minimumAmountLD, IERC20Metadata(token).decimals());
    }

    /// @inheritdoc ILayerZeroComposer
    function lzCompose(address from, bytes32, bytes calldata message, address, bytes calldata)
        external
        payable
        override
    {
        if (msg.sender != endpoint) revert OnlyEndpoint(msg.sender);
        if (message.length < OFTComposeMsgCodec.composeFromEnd()) revert InvalidComposeMessage();

        address token = tokenForPool[from];
        if (token == address(0)) revert UnregisteredPool(from);

        uint32 srcEid = message.srcEid();
        uint64 srcChainId = chainIdForEid[srcEid];
        if (srcChainId == 0) revert UnknownSourceEid(srcEid);

        bytes32 composeFrom = message.composeFrom();
        bytes32 expectedSibling = this.trustedSibling(srcChainId);
        if (expectedSibling == bytes32(0) || composeFrom != expectedSibling) {
            revert UntrustedComposeFrom(srcChainId, composeFrom, expectedSibling);
        }

        bytes memory payload = message.composeMsg();
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        if (invoice.sourceChainId != srcChainId) revert SourceChainMismatch(srcChainId, invoice.sourceChainId);
        if (invoice.adapterId != adapterId) revert AdapterIdMismatch(adapterId, invoice.adapterId);
        if (invoice.destinationChainId != block.chainid) {
            revert DestinationChainMismatch(block.chainid, invoice.destinationChainId);
        }

        uint256 delivered = message.amountLD();
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance < delivered) revert InsufficientDeliveredBalance(token, delivered, balance);

        uint64 releasableAt = invoice.dispatchedAt + finalityDelayForChainId[srcChainId];
        _deliver(payload, token, delivered, releasableAt);
    }

    /// @notice Accepts protocol refunds of unused native messaging fees.
    receive() external payable {}

    function _send(InvoiceV2Lib.Invoice memory invoice, bytes calldata payload, address token, uint256 amount)
        internal
        override
    {
        uint256 nativeBalanceBefore = address(this).balance - msg.value;

        SendParam memory sendParam = _buildSendParam(invoice.destinationChainId, token, amount, payload);
        if (sendParam.to == bytes32(0)) revert UntrustedSibling(invoice.destinationChainId);

        address pool = poolForToken[token];
        uint256 minimumAmountLD = _quoteMinimum(pool, sendParam);
        uint256 quotedCredit = InvoiceV2Lib.toCanonical(minimumAmountLD, IERC20Metadata(token).decimals());
        if (quotedCredit != invoice.credit) revert QuotedCreditMismatch(invoice.credit, quotedCredit);
        sendParam.minAmountLD = minimumAmountLD;

        IStargate stargate = IStargate(pool);
        MessagingFee memory fee = stargate.quoteSend(sendParam, false);
        if (msg.value < fee.nativeFee) revert InsufficientNativeFee(msg.value, fee.nativeFee);

        IERC20(token).forceApprove(pool, amount);
        stargate.sendToken{value: fee.nativeFee}(sendParam, fee, address(this));
        IERC20(token).forceApprove(pool, 0);

        uint256 refund = address(this).balance - nativeBalanceBefore;
        if (refund != 0) {
            address fund_ = IBridgeEscrowV2(escrow).fund();
            (bool success,) = payable(fund_).call{value: refund}("");
            if (!success) revert FeeRefundFailed(fund_, refund);
        }
    }

    function _buildSendParam(uint64 dstChainId, address token, uint256 amount, bytes memory payload)
        private
        view
        returns (SendParam memory sendParam)
    {
        uint32 dstEid = eidForChainId[dstChainId];
        if (dstEid == 0) revert UnknownChain(dstChainId);
        if (poolForToken[token] == address(0)) revert UnknownToken(token);

        sendParam = SendParam({
            dstEid: dstEid,
            to: this.trustedSibling(dstChainId),
            amountLD: amount,
            minAmountLD: 0,
            extraOptions: _composeOptions(),
            composeMsg: payload,
            oftCmd: bytes("")
        });
    }

    function _quoteMinimum(address pool, SendParam memory sendParam) private view returns (uint256 minimumAmountLD) {
        (,, OFTReceipt memory receipt) = IStargate(pool).quoteOFT(sendParam);
        minimumAmountLD = receipt.amountReceivedLD;
    }

    function _composeOptions() private pure returns (bytes memory) {
        return abi.encodePacked(
            _TYPE_3,
            _EXECUTOR_WORKER_ID,
            uint16(_COMPOSE_OPTION_DATA_LENGTH + 1),
            _LZ_COMPOSE_OPTION,
            _COMPOSE_INDEX,
            COMPOSE_GAS_LIMIT,
            uint128(0)
        );
    }
}
