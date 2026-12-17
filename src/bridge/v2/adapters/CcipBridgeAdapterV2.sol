// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {BridgeAdapterV2} from "../BridgeAdapterV2.sol";
import {IBridgeAdapterV2} from "../interfaces/IBridgeAdapterV2.sol";
import {IBridgeEscrowV2} from "../interfaces/IBridgeEscrowV2.sol";
import {InvoiceV2Lib} from "../InvoiceV2Lib.sol";
import {IRouterClient} from "@chainlink/src/v0.8/ccip/interfaces/IRouterClient.sol";
import {IAny2EVMMessageReceiver} from "@chainlink/src/v0.8/ccip/interfaces/IAny2EVMMessageReceiver.sol";
import {Client} from "@chainlink/src/v0.8/ccip/libraries/Client.sol";

/// @title CcipBridgeAdapterV2
/// @notice v2 bridge adapter for Chainlink's Cross-Chain Interoperability Protocol (CCIP). Sends the escrow's
///         payload and token through the chain's CCIP router, and releases inbound messages the router delivers
///         to `ccipReceive` after authenticating the router, the source chain and the source sender.
/// @dev Spec `docs/specs/2026-12-15-crosschain-nav-and-bridge-settlement-design.md` (draft 9) §5 CCIP row and R7:
///      - R1: CCIP delivers the token amount unchanged (fees are separate, paid in native gas), so the credit is
///        simply the sent amount converted to canonical 18-decimal scale.
///      - R4: the router, the source-id → chain-id maps and the gas limit are constructor-set (no setters); the
///        trusted sibling per source is the base's write-once map and is both the outbound receiver and the only
///        accepted inbound source sender. There is no `initialize`; fees are paid in native gas only
///        (`feeToken = address(0)`), from the `msg.value` the escrow forwards in `dispatch`.
///      - R7: CCIP's default is full source-chain finality before destination execution (evidence in
///        `CCIP_FINALITY.md`), so the deployment passes `finalityDelays` of 0 for the lanes in use; a lane
///        without that evidence gets a delay ≥ its source's finality time instead. `ccipReceive` always derives
///        `releasableAt` from `dispatchedAt + finalityDelay`, so the base parks until then either way.
/// @author KPK
contract CcipBridgeAdapterV2 is BridgeAdapterV2, IAny2EVMMessageReceiver {
    using SafeERC20 for IERC20;

    /// @notice Chain-agnostic adapter identity, the key both escrows register.
    bytes32 public constant ADAPTER_ID = keccak256("CCIP/v2");

    /// @notice Gas limit the message requests for `ccipReceive` execution on the destination chain. Measured in
    ///         `test/bridge/v2/CcipBridgeAdapterV2.t.sol` (parked delivery, 387,597 gas including call overhead)
    ///         and `test/bridge/v2/fork/CcipBridgeAdapterV2.fork.t.sol` (immediate release through the real escrow)
    ///         with a margin on top; see CCIP_FINALITY.md.
    uint256 public constant CCIP_DELIVERY_GAS_LIMIT = 500_000;

    /// @notice The CCIP router this chain's messages go through (immutable; R4).
    IRouterClient public immutable router;

    /// @notice CCIP chain selector of each supported chain id, and the reverse (constructor-written, no setters).
    mapping(uint64 chainId => uint64 selector) public chainIdToSelector;
    mapping(uint64 selector => uint64 chainId) public selectorToChainId;

    /// @notice Seconds between a source dispatch and the earliest release of it, per source chain (R7). 0 when the
    ///         lane is documented to execute only after source finality (`CCIP_FINALITY.md`).
    mapping(uint64 srcChainId => uint64 delaySeconds) public finalityDelayOf;

    error ConfigLengthMismatch(uint256 chainIds, uint256 selectors, uint256 finalityDelays);
    error ZeroChainId();
    error ZeroSelector();
    error DuplicateChainId(uint64 chainId);
    error DuplicateChainSelector(uint64 selector);
    error ZeroRouter();
    error RouterNotContract();
    error UnknownChainId(uint64 chainId);
    error UnknownChainSelector(uint64 selector);
    error SiblingNotSet(uint64 destinationChainId);
    error CallerNotRouter(address caller);
    error UntrustedSource(uint64 srcChainId, address sender);
    error WrongTokenAmountCount(uint256 count);
    error InsufficientFee(uint256 provided, uint256 required);
    error ExcessRefundFailed(uint256 amount);
    error PayloadSourceChainMismatch(uint64 authenticatedChainId, uint64 payloadSourceChainId);
    error PayloadAdapterIdMismatch(bytes32 payloadAdapterId);
    error PayloadDestinationChainMismatch(uint64 payloadDestinationChainId, uint256 currentChainId);
    error PayloadFundMismatch(address payloadFund, address escrowFund);

    event CcipMessageSent(
        bytes32 indexed messageId, uint64 indexed destinationChainSelector, bytes32 indexed payloadHash
    );

    /// @dev All configuration is set here and immutable afterwards (R4): the escrow and adapter id by the base,
    ///      the router here, and the chain-id/selector/finality tables here. The base's governance read proves
    ///      the escrow has code.
    constructor(
        address escrow_,
        address router_,
        uint64[] memory chainIds_,
        uint64[] memory selectors_,
        uint64[] memory finalityDelays_
    ) BridgeAdapterV2(escrow_, ADAPTER_ID) {
        if (router_ == address(0)) revert ZeroRouter();
        if (router_.code.length == 0) revert RouterNotContract();
        if (chainIds_.length != selectors_.length || chainIds_.length != finalityDelays_.length) {
            revert ConfigLengthMismatch(chainIds_.length, selectors_.length, finalityDelays_.length);
        }
        router = IRouterClient(router_);

        for (uint256 i; i < chainIds_.length; ++i) {
            if (chainIds_[i] == 0) revert ZeroChainId();
            if (selectors_[i] == 0) revert ZeroSelector();
            if (chainIdToSelector[chainIds_[i]] != 0) revert DuplicateChainId(chainIds_[i]);
            if (selectorToChainId[selectors_[i]] != 0) revert DuplicateChainSelector(selectors_[i]);
            chainIdToSelector[chainIds_[i]] = selectors_[i];
            selectorToChainId[selectors_[i]] = chainIds_[i];
            finalityDelayOf[chainIds_[i]] = finalityDelays_[i];
        }
    }

    //
    // Outbound (escrow-driven)
    //

    /// @inheritdoc IBridgeAdapterV2
    /// @dev CCIP delivers the token amount unchanged on the destination (fees are separate, R1), so the credit is
    ///      the sent amount in canonical 18-decimal scale. `dstChainId` is not consulted: the protocol makes no
    ///      per-destination minimum delivery.
    function quoteCredit(uint64, address token, uint256 amount) external view returns (uint256) {
        return InvoiceV2Lib.toCanonical(amount, IERC20Metadata(token).decimals());
    }

    /// @inheritdoc BridgeAdapterV2
    /// @dev Builds the CCIP message with the destination adapter (the write-once `trustedSibling` of the
    ///      destination chain — a remote address, unknowable at this deployment) as the receiver, the payload
    ///      bytes as the data, and exactly one token amount. Fees are paid in native gas from the `msg.value` the
    ///      escrow forwarded: the router is queried for the fee, the token is approved for exactly the amount,
    ///      the message is sent, and the approval is reset and any value above the fee is refunded to the fund
    ///      (never to an arbitrary caller). Nothing else is left in the adapter: no token balance (the router
    ///      pulled the transfer), no ETH, no standing approval.
    function _send(InvoiceV2Lib.Invoice memory invoice, bytes calldata payload, address token, uint256 amount)
        internal
        override
    {
        uint64 destinationChainId = invoice.destinationChainId;
        // The base exposes the write-once sibling map only through an external getter; `address(this)` staticcalls
        // itself (view) to read it.
        bytes32 sibling = BridgeAdapterV2(address(this)).trustedSibling(destinationChainId);
        if (sibling == bytes32(0)) revert SiblingNotSet(destinationChainId);
        uint64 destinationChainSelector = chainIdToSelector[destinationChainId];
        if (destinationChainSelector == 0) revert UnknownChainId(destinationChainId);

        Client.EVMTokenAmount[] memory tokenAmounts = new Client.EVMTokenAmount[](1);
        tokenAmounts[0] = Client.EVMTokenAmount({token: token, amount: amount});
        Client.EVM2AnyMessage memory message = Client.EVM2AnyMessage({
            receiver: abi.encode(address(uint160(uint256(sibling)))),
            data: payload,
            tokenAmounts: tokenAmounts,
            feeToken: address(0),
            // The delivery gas limit is a constructor-frozen constant (R4); no finality override is set, so the
            // message waits for full source-chain finality (R7, CCIP_FINALITY.md).
            extraArgs: Client._argsToBytes(
                Client.EVMExtraArgsV2({gasLimit: CCIP_DELIVERY_GAS_LIMIT, allowOutOfOrderExecution: true})
            )
        });

        uint256 fee = router.getFee(destinationChainSelector, message);
        if (msg.value < fee) revert InsufficientFee(msg.value, fee);

        IERC20(token).forceApprove(address(router), amount);
        bytes32 messageId = router.ccipSend{value: fee}(destinationChainSelector, message);
        IERC20(token).forceApprove(address(router), 0);

        uint256 excess = msg.value - fee;
        if (excess != 0) {
            (bool refunded,) = IBridgeEscrowV2(escrow).fund().call{value: excess}("");
            if (!refunded) revert ExcessRefundFailed(excess);
        }

        emit CcipMessageSent(messageId, destinationChainSelector, keccak256(payload));
    }

    //
    // Inbound (router-driven)
    //

    /// @inheritdoc IAny2EVMMessageReceiver
    /// @dev Authenticates the router, the source chain (via the constructor-frozen selector map) and the source
    ///      sender (against the write-once `trustedSibling`), requires exactly one delivered token amount, then
    ///      books the delivery through the base with `releasableAt = dispatchedAt + finalityDelay[srcChainId]`
    ///      (R7). The delivered amount is in the destination token's decimals; the escrow books the payload's
    ///      canonical credit and forwards exactly what arrived (R2), so nothing is converted here.
    /// @dev The payload itself is checked against what the authentication proved, before the base's
    ///      park-on-revert path can store it: a delivery the escrow would refuse *forever* must revert here
    ///      (a CCIP failure is retriable), not park into a `releaseParked` that reverts on every call. The
    ///      escrow re-checks all of this, but a parked record is already a strand. The authenticated lane and
    ///      the payload must agree on the source chain (a trusted-but-compromised sibling otherwise releases a
    ///      payload into another enabled route's counters), the payload must be this adapter's and bound to this
    ///      chain, and it must name this escrow's fund.
    function ccipReceive(Client.Any2EVMMessage calldata message) external {
        if (msg.sender != address(router)) revert CallerNotRouter(msg.sender);

        uint64 srcChainId = selectorToChainId[message.sourceChainSelector];
        if (srcChainId == 0) revert UnknownChainSelector(message.sourceChainSelector);

        address sourceSender = abi.decode(message.sender, (address));
        if (bytes32(uint256(uint160(sourceSender))) != BridgeAdapterV2(address(this)).trustedSibling(srcChainId)) {
            revert UntrustedSource(srcChainId, sourceSender);
        }

        if (message.destTokenAmounts.length != 1) revert WrongTokenAmountCount(message.destTokenAmounts.length);
        Client.EVMTokenAmount calldata delivered = message.destTokenAmounts[0];

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(message.data);
        if (invoice.sourceChainId != srcChainId) {
            revert PayloadSourceChainMismatch(srcChainId, invoice.sourceChainId);
        }
        if (invoice.adapterId != ADAPTER_ID) revert PayloadAdapterIdMismatch(invoice.adapterId);
        if (invoice.destinationChainId != block.chainid) {
            revert PayloadDestinationChainMismatch(invoice.destinationChainId, block.chainid);
        }
        address escrowFund = IBridgeEscrowV2(escrow).fund();
        if (invoice.fund != escrowFund) revert PayloadFundMismatch(invoice.fund, escrowFund);

        uint64 releasableAt = invoice.dispatchedAt + finalityDelayOf[srcChainId];
        _deliver(message.data, delivered.token, delivered.amount, releasableAt);
    }

    //
    // ERC165 (the router checks the receiver before executing a token transfer)
    //

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IAny2EVMMessageReceiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}
