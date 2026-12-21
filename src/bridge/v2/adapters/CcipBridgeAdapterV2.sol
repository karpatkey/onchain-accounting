// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {BridgeAdapterV2} from "../BridgeAdapterV2.sol";
import {IBridgeAdapterV2} from "../interfaces/IBridgeAdapterV2.sol";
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
///      - R7: the finality-gating evidence in `CCIP_FINALITY.md` is documentation-only, so the deployment passes
///        non-zero `finalityDelays` equal to the Stargate adapter's per-source delays, and the base parks every
///        delivery until `dispatchedAt + finalityDelayOf[srcChainId]` exactly as Stargate's does. If CCIP is
///        finality-gated as documented, a message usually arrives after that time and releases immediately; no
///        finality override is set in `extraArgs`, so the message itself waits for full source-chain finality
///        besides the delay.
/// @author KPK
contract CcipBridgeAdapterV2 is BridgeAdapterV2, IAny2EVMMessageReceiver {
    using SafeERC20 for IERC20;

    /// @notice Chain-agnostic adapter identity, the key both escrows register.
    bytes32 public constant ADAPTER_ID = keccak256("CCIP/v2");

    /// @notice Gas limit the message requests for `ccipReceive` execution on the destination chain. Measured in
    ///         `test/bridge/v2/CcipBridgeAdapterV2.t.sol` (parked delivery, 146,511 gas including call overhead)
    ///         and `test/bridge/v2/fork/CcipBridgeAdapterV2.fork.t.sol` (immediate release through the real escrow, 242,116 gas)
    ///         with a margin on top; see CCIP_FINALITY.md.
    uint256 public constant CCIP_DELIVERY_GAS_LIMIT = 500_000;

    /// @notice The CCIP router this chain's messages go through (immutable; R4).
    IRouterClient public immutable router;

    /// @notice CCIP chain selector of each supported chain id, and the reverse (constructor-written, no setters).
    mapping(uint64 chainId => uint64 selector) public chainIdToSelector;
    mapping(uint64 selector => uint64 chainId) public selectorToChainId;

    error ConfigLengthMismatch(uint256 chainIds, uint256 selectors, uint256 finalityDelays);
    error ZeroChainId();
    error ZeroSelector();
    error ZeroFinalityDelay(uint64 chainId);
    error UnsupportedChainSelector(uint64 selector);
    error DuplicateChainId(uint64 chainId);
    error DuplicateChainSelector(uint64 selector);
    error ZeroRouter();
    error RouterNotContract();
    error UnknownChainId(uint64 chainId);
    error UnknownChainSelector(uint64 selector);
    error SiblingNotSet(uint64 destinationChainId);
    error CallerNotRouter(address caller);
    error WrongTokenAmountCount(uint256 count);
    error InsufficientFee(uint256 provided, uint256 required);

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
            // Cross-check the lane against the live router: a selector the router cannot send to would strand
            // every outbound transfer, and a wrong router (no real onRamps at all) fails every configured remote
            // lane here. The router never sends to its own chain, so the deployment chain's selector — the
            // receive-only entry this adapter authenticates inbound sources with — is exempt.
            if (chainIds_[i] != block.chainid && !router.isChainSupported(selectors_[i])) {
                revert UnsupportedChainSelector(selectors_[i]);
            }
            // The same R7 floor the Stargate constructor enforces: a zero delay would release every inbound
            // delivery the moment it arrives (the base parks until `dispatchedAt + delay`), and the map has no
            // setter — an immutable adapter can never be repaired, so the deployment itself must refuse it.
            if (finalityDelays_[i] == 0) revert ZeroFinalityDelay(chainIds_[i]);
            chainIdToSelector[chainIds_[i]] = selectors_[i];
            selectorToChainId[selectors_[i]] = chainIds_[i];
            _setFinalityDelay(chainIds_[i], finalityDelays_[i]);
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
    ///      escrow forwarded: the router is queried for the fee, the token is approved for exactly the amount, the
    ///      message is sent and the approval reset. The base refunds the value above the fee to the fund.
    function _send(InvoiceV2Lib.Invoice memory invoice, bytes calldata payload, address token, uint256 amount)
        internal
        override
    {
        uint64 destinationChainId = invoice.destinationChainId;
        bytes32 sibling = trustedSibling(destinationChainId);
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

        emit CcipMessageSent(messageId, destinationChainSelector, keccak256(payload));
    }

    //
    // Inbound (router-driven)
    //

    /// @inheritdoc IAny2EVMMessageReceiver
    /// @dev Authenticates the router and the source chain (via the constructor-frozen selector map) and requires
    ///      exactly one delivered token amount; the base then checks the CCIP-authenticated sender against the
    ///      trusted sibling and the payload against that source, this adapter, this chain and this fund, before it
    ///      releases or parks. Reverting is safe here: a failed CCIP message can be manually re-executed.
    function ccipReceive(Client.Any2EVMMessage calldata message) external {
        if (msg.sender != address(router)) revert CallerNotRouter(msg.sender);

        uint64 srcChainId = selectorToChainId[message.sourceChainSelector];
        if (srcChainId == 0) revert UnknownChainSelector(message.sourceChainSelector);
        if (message.destTokenAmounts.length != 1) revert WrongTokenAmountCount(message.destTokenAmounts.length);

        address sourceSender = abi.decode(message.sender, (address));
        Client.EVMTokenAmount calldata delivered = message.destTokenAmounts[0];
        _deliver(srcChainId, bytes32(uint256(uint160(sourceSender))), message.data, delivered.token, delivered.amount);
    }

    //
    // ERC165 (the router checks the receiver before executing a token transfer)
    //

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IAny2EVMMessageReceiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}
