// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {MockBridgeAdapter} from "test/bridge/v2/BridgeEscrowV2.t.sol";

contract BridgeEscrowV2Handler is Test {
    uint64 internal constant SOURCE_CHAIN_ID = 11_111;
    uint64 internal constant DESTINATION_CHAIN_ID = 22_222;
    uint64 internal constant HOUR = 3_600;
    bytes32 internal constant ADAPTER_ID = keccak256("INVARIANT/v2");
    bytes32 internal constant ASSET = keccak256("USDC");

    Mock_ERC20 public token;
    BridgeEscrowV2 public source;
    MockBridgeAdapter public sourceAdapter;
    BridgeEscrowV2 public destination;
    MockBridgeAdapter public destinationAdapter;
    bytes32 public routeId;
    uint256 public expectedSentTotal;
    uint256 public expectedReceivedTotal;
    bool public retired;
    bool public replaySucceeded;
    bool public nonAdapterReleaseSucceeded;

    mapping(uint64 epoch => uint256 amount) public expectedSentAt;
    mapping(uint64 epoch => uint256 amount) public expectedReceivedAt;
    mapping(uint64 epoch => bool tracked) private _epochTracked;
    uint64[] private _epochs;
    bytes[] private _payloads;
    uint256[] private _amounts;
    bool[] private _released;

    constructor() {
        token = new Mock_ERC20("USDC", 6);
        uint256 originalChainId = vm.getChainId();

        vm.chainId(SOURCE_CHAIN_ID);
        source = new BridgeEscrowV2(address(this), address(this), HOUR);
        sourceAdapter = new MockBridgeAdapter(address(source), ADAPTER_ID);
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));
        routeId = InvoiceV2Lib.routeId(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(token));
        source.setDispatchEligible(routeId, true);

        vm.chainId(DESTINATION_CHAIN_ID);
        destination = new BridgeEscrowV2(address(this), address(this), HOUR);
        destinationAdapter = new MockBridgeAdapter(address(destination), ADAPTER_ID);
        destination.registerAdapter(ADAPTER_ID, address(destinationAdapter));
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(token));
        destination.enableRelease(routeId);

        vm.chainId(originalChainId);
        token.mint(address(this), 1e30);
        token.approve(address(source), type(uint256).max);
        // so `tryReleaseFromNonAdapter` would actually succeed if the adapter check were missing
        token.approve(address(destination), type(uint256).max);
    }

    function dispatch(uint256 amountSeed, uint256 timeSeed) external {
        if (retired) return;

        uint256 originalChainId = vm.getChainId();
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(block.timestamp + bound(timeSeed, 1, 3) * HOUR);
        uint256 amount = bound(amountSeed, 1_000_000, 100_000_000);
        bytes32 invoiceHash = source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        uint256 index = sourceAdapter.payloadCount() - 1;
        bytes memory payload = sourceAdapter.payloadAt(index);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        assertEq(invoiceHash, keccak256(payload));
        _trackEpoch(invoice.epoch);
        expectedSentAt[invoice.epoch] += invoice.credit;
        expectedSentTotal += invoice.credit;
        _payloads.push(payload);
        _amounts.push(sourceAdapter.amountAt(index));
        _released.push(false);
        vm.chainId(originalChainId);
    }

    function release(uint256 invoiceSeed) external {
        if (_payloads.length == 0) return;
        uint256 index = bound(invoiceSeed, 0, _payloads.length - 1);
        if (_released[index]) return;

        bytes memory payload = _payloads[index];
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        uint256 originalChainId = vm.getChainId();
        vm.chainId(DESTINATION_CHAIN_ID);
        sourceAdapter.moveTo(address(token), address(destinationAdapter), _amounts[index]);
        destinationAdapter.releaseTo(payload, address(token), _amounts[index]);
        vm.chainId(originalChainId);

        _released[index] = true;
        expectedReceivedAt[invoice.epoch] += invoice.credit;
        expectedReceivedTotal += invoice.credit;
    }

    /// The escrow's replay guard must make a second release of the same payload impossible even with fresh tokens
    /// on the releasing adapter: a success is recorded and fails the invariant. The tokens are MINTED on the
    /// releasing adapter: moving them out of the source adapter would drain the backing of the handler's other
    /// in-flight invoices, so later legitimate releases could revert on the short balance and the replay would
    /// die on `moveTo`'s transfer instead of reaching the escrow's guard.
    function tryReplayRelease(uint256 invoiceSeed) external {
        if (_payloads.length == 0) return;
        uint256 index = bound(invoiceSeed, 0, _payloads.length - 1);
        if (!_released[index]) return;

        bytes memory payload = _payloads[index];
        uint256 originalChainId = vm.getChainId();
        vm.chainId(DESTINATION_CHAIN_ID);
        token.mint(address(destinationAdapter), _amounts[index]);
        try destinationAdapter.releaseTo(payload, address(token), _amounts[index]) {
            replaySucceeded = true;
        } catch {}
        vm.chainId(originalChainId);
    }

    /// `release` must answer only to the registered adapter: a caller with allowance is still refused, so a
    /// success is recorded and fails the invariant.
    function tryReleaseFromNonAdapter(uint256 invoiceSeed) external {
        if (_payloads.length == 0) return;
        uint256 index = bound(invoiceSeed, 0, _payloads.length - 1);
        if (_released[index]) return;

        bytes memory payload = _payloads[index];
        uint256 originalChainId = vm.getChainId();
        vm.chainId(DESTINATION_CHAIN_ID);
        try destination.release(payload, address(token), _amounts[index]) {
            nonAdapterReleaseSucceeded = true;
        } catch {}
        vm.chainId(originalChainId);
    }

    function retire() external {
        if (retired) return;

        uint256 originalChainId = vm.getChainId();
        vm.chainId(SOURCE_CHAIN_ID);
        source.setDispatchEligible(routeId, false);
        vm.chainId(originalChainId);
        retired = true;
    }

    function trackedEpochCount() external view returns (uint256) {
        return _epochs.length;
    }

    function trackedEpochAt(uint256 index) external view returns (uint64) {
        return _epochs[index];
    }

    function payloadCount() external view returns (uint256) {
        return _payloads.length;
    }

    function payloadAt(uint256 index) external view returns (bytes memory) {
        return _payloads[index];
    }

    function amountAt(uint256 index) external view returns (uint256) {
        return _amounts[index];
    }

    function wasReleased(uint256 index) external view returns (bool) {
        return _released[index];
    }

    function _trackEpoch(uint64 epoch) private {
        if (_epochTracked[epoch]) return;
        _epochTracked[epoch] = true;
        _epochs.push(epoch);
    }
}

contract BridgeEscrowV2InvariantTest is Test {
    BridgeEscrowV2Handler internal handler;

    function setUp() public {
        handler = new BridgeEscrowV2Handler();
        targetContract(address(handler));
    }

    /// @dev The handler records only successful dispatch and release credits, so equality also proves counters never
    ///      decrease or move on retirement; each released payload originated from a source dispatch.
    function invariant_countersTrackOnlyUniqueDispatchedReleases() external view {
        BridgeEscrowV2 source = handler.source();
        BridgeEscrowV2 destination = handler.destination();
        bytes32 routeId = handler.routeId();
        bytes32 asset = keccak256("USDC");

        assertEq(source.sentTotal(routeId, asset), handler.expectedSentTotal());
        assertEq(destination.receivedTotal(routeId, asset), handler.expectedReceivedTotal());
        assertLe(destination.receivedTotal(routeId, asset), source.sentTotal(routeId, asset));

        uint256 payloadCount = handler.payloadCount();
        uint256 dispatchedCredit;
        uint256 releasedCredit;
        for (uint256 i; i < payloadCount; ++i) {
            bytes memory payload = handler.payloadAt(i);
            InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
            bytes32 invoiceHash = keccak256(payload);
            dispatchedCredit += invoice.credit;
            assertEq(uint8(source.invoiceStatus(invoiceHash)), uint8(BridgeEscrowV2.InvoiceStatus.Dispatched));

            bool wasReleased = handler.wasReleased(i);
            assertEq(destination.released(invoiceHash), wasReleased);
            if (wasReleased) releasedCredit += invoice.credit;
        }
        assertEq(dispatchedCredit, source.sentTotal(routeId, asset));
        assertEq(releasedCredit, destination.receivedTotal(routeId, asset));

        // the replay and non-adapter actions never succeed
        assertFalse(handler.replaySucceeded(), "a released invoice was released again");
        assertFalse(handler.nonAdapterReleaseSucceeded(), "a non-adapter released an invoice");

        uint256 epochCount = handler.trackedEpochCount();
        for (uint256 i; i < epochCount; ++i) {
            uint64 epoch = handler.trackedEpochAt(i);
            assertEq(source.sentAt(routeId, asset, epoch), handler.expectedSentAt(epoch));
            assertEq(destination.receivedAt(routeId, asset, epoch), handler.expectedReceivedAt(epoch));
        }
    }
}
