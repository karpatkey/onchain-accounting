// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {StargateBridgeAdapterV2} from "src/bridge/v2/adapters/StargateBridgeAdapterV2.sol";
import {IStargate, OFTReceipt, MessagingFee, SendParam} from "src/bridge/adapters/interfaces/IStargateInterfaces.sol";

/// @notice Exercises the real Ethereum USDC Stargate pool's quote and send, then simulates its authenticated
///         destination compose callback on the same fork with a second escrow/adapter configured as Arbitrum.
contract StargateBridgeAdapterV2ForkTest is Test {
    uint64 internal constant MAINNET_CHAIN_ID = 1;
    uint64 internal constant ARBITRUM_CHAIN_ID = 42_161;
    uint32 internal constant ETHEREUM_EID = 30_101;
    uint32 internal constant ARBITRUM_EID = 30_110;
    uint64 internal constant EPOCH_LENGTH = 3_600;
    uint64 internal constant FINALITY_DELAY = 3_600;
    uint256 internal constant MAINNET_FORK_BLOCK = 21_000_000;

    address internal constant MAINNET_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant LZ_ENDPOINT_MAINNET = 0x1a44076050125825900e736c501f859c50fE728c;
    address internal constant STARGATE_POOL_USDC_MAINNET = 0xc026395860Db2d07ee33e05fE50ed7bD583189C7;

    bytes32 internal constant ADAPTER_ID = keccak256("Stargate/v2");
    bytes32 internal constant ASSET = keccak256("USDC");
    uint256 internal constant AMOUNT_USDC = 1_000 * 1e6;

    BridgeEscrowV2 internal source;
    StargateBridgeAdapterV2 internal sourceAdapter;
    BridgeEscrowV2 internal destination;
    StargateBridgeAdapterV2 internal destinationAdapter;

    function setUp() public {
        uint256 forkId = vm.createSelectFork(vm.envString("ETH_RPC_URL"), MAINNET_FORK_BLOCK);
        vm.selectFork(forkId);
        vm.chainId(MAINNET_CHAIN_ID);
        vm.deal(address(this), 10 ether);

        source = new BridgeEscrowV2(address(this), address(this), EPOCH_LENGTH);
        sourceAdapter = _deployAdapter(address(source), ARBITRUM_CHAIN_ID, ARBITRUM_EID);
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));
        source.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, ADAPTER_ID, ASSET, MAINNET_USDC);
        source.setDispatchEligible(_routeId(), true);

        vm.chainId(ARBITRUM_CHAIN_ID);
        destination = new BridgeEscrowV2(address(this), address(this), EPOCH_LENGTH);
        destinationAdapter = _deployAdapter(address(destination), MAINNET_CHAIN_ID, ETHEREUM_EID);
        destination.registerAdapter(ADAPTER_ID, address(destinationAdapter));
        destination.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, ADAPTER_ID, ASSET, MAINNET_USDC);
        destinationAdapter.setTrustedSibling(MAINNET_CHAIN_ID, _sibling(address(sourceAdapter)));
        destination.enableRelease(_routeId());

        vm.chainId(MAINNET_CHAIN_ID);
        sourceAdapter.setTrustedSibling(ARBITRUM_CHAIN_ID, _sibling(address(destinationAdapter)));
    }

    function testFork_realUsdcQuoteSendAndFinalityParkRelease() public {
        uint256 sourceTimestamp = vm.getBlockTimestamp();
        uint64 dispatchedAt = uint64(sourceTimestamp);
        uint64 epoch = uint64(sourceTimestamp / EPOCH_LENGTH);
        uint256 credit = sourceAdapter.quoteCredit(ARBITRUM_CHAIN_ID, MAINNET_USDC, AMOUNT_USDC);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.Invoice({
            sourceChainId: MAINNET_CHAIN_ID,
            destinationChainId: ARBITRUM_CHAIN_ID,
            adapterId: ADAPTER_ID,
            fund: address(this),
            asset: ASSET,
            nonce: 1,
            epoch: epoch,
            credit: credit,
            dispatchedAt: dispatchedAt
        });
        bytes memory payload = InvoiceV2Lib.encode(invoice);

        SendParam memory sendParam = SendParam({
            dstEid: ARBITRUM_EID,
            to: _sibling(address(destinationAdapter)),
            amountLD: AMOUNT_USDC,
            minAmountLD: 0,
            extraOptions: _composeOptions(),
            composeMsg: payload,
            oftCmd: bytes("")
        });
        (,, OFTReceipt memory receipt) = IStargate(STARGATE_POOL_USDC_MAINNET).quoteOFT(sendParam);
        sendParam.minAmountLD = receipt.amountReceivedLD;
        MessagingFee memory fee = IStargate(STARGATE_POOL_USDC_MAINNET).quoteSend(sendParam, false);

        deal(MAINNET_USDC, address(this), AMOUNT_USDC);
        IERC20(MAINNET_USDC).approve(address(source), AMOUNT_USDC);
        bytes32 invoiceHash = source.dispatch{value: fee.nativeFee}(ADAPTER_ID, ARBITRUM_CHAIN_ID, ASSET, AMOUNT_USDC);
        assertEq(invoiceHash, keccak256(payload));
        assertEq(receipt.amountReceivedLD, sendParam.minAmountLD);
        assertEq(source.sentAt(_routeId(), ASSET, epoch), credit);
        assertEq(source.sentTotal(_routeId(), ASSET), credit);

        uint256 fundBeforeRelease = IERC20(MAINNET_USDC).balanceOf(address(this));
        deal(MAINNET_USDC, address(destinationAdapter), receipt.amountReceivedLD);
        bytes memory composeMessage =
            _encodeComposeMessage(1, ETHEREUM_EID, receipt.amountReceivedLD, _sibling(address(sourceAdapter)), payload);

        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.prank(LZ_ENDPOINT_MAINNET);
        destinationAdapter.lzCompose(STARGATE_POOL_USDC_MAINNET, bytes32(0), composeMessage, address(0), bytes(""));

        uint64 releasableAt = dispatchedAt + FINALITY_DELAY;
        StargateBridgeAdapterV2.Parked memory parked = destinationAdapter.parkedOf(invoiceHash);
        assertEq(parked.token, MAINNET_USDC);
        assertEq(parked.amount, receipt.amountReceivedLD);
        assertEq(parked.releasableAt, releasableAt);
        assertEq(destination.receivedTotal(_routeId(), ASSET), 0);

        vm.warp(uint256(releasableAt) + 1);
        destinationAdapter.releaseParked(payload);

        assertTrue(destination.released(invoiceHash));
        assertEq(destination.receivedAt(_routeId(), ASSET, epoch), credit);
        assertEq(destination.receivedTotal(_routeId(), ASSET), credit);
        assertEq(source.sentTotal(_routeId(), ASSET), destination.receivedTotal(_routeId(), ASSET));
        assertEq(IERC20(MAINNET_USDC).balanceOf(address(this)), fundBeforeRelease + receipt.amountReceivedLD);
        assertEq(IERC20(MAINNET_USDC).balanceOf(address(destinationAdapter)), 0);
        assertEq(IERC20(MAINNET_USDC).balanceOf(address(destination)), 0);
    }

    function _deployAdapter(address escrow_, uint64 remoteChainId, uint32 remoteEid)
        internal
        returns (StargateBridgeAdapterV2 adapter)
    {
        address[] memory tokens = new address[](1);
        tokens[0] = MAINNET_USDC;
        address[] memory pools = new address[](1);
        pools[0] = STARGATE_POOL_USDC_MAINNET;
        uint64[] memory chainIds = new uint64[](1);
        chainIds[0] = remoteChainId;
        uint32[] memory eids = new uint32[](1);
        eids[0] = remoteEid;
        uint64[] memory delays = new uint64[](1);
        delays[0] = FINALITY_DELAY;
        adapter = new StargateBridgeAdapterV2(escrow_, LZ_ENDPOINT_MAINNET, tokens, pools, chainIds, eids, delays);
    }

    function _composeOptions() internal view returns (bytes memory) {
        return abi.encodePacked(
            uint16(3), uint8(1), uint16(35), uint8(3), uint16(0), sourceAdapter.COMPOSE_GAS_LIMIT(), uint128(0)
        );
    }

    function _encodeComposeMessage(
        uint64 nonce,
        uint32 srcEid,
        uint256 amountLD,
        bytes32 composeFrom,
        bytes memory payload
    ) internal pure returns (bytes memory) {
        return abi.encodePacked(nonce, srcEid, amountLD, composeFrom, payload);
    }

    function _sibling(address adapter) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(adapter)));
    }

    function _routeId() internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, ADAPTER_ID);
    }
}
