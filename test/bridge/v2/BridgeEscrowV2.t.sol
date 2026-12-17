// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {IBridgeAdapterV2} from "src/bridge/v2/interfaces/IBridgeAdapterV2.sol";
import {IBridgeEscrowV2} from "src/bridge/v2/interfaces/IBridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";

contract MockBridgeAdapter is IBridgeAdapterV2 {
    using SafeERC20 for IERC20;

    bytes32 public immutable override adapterId;
    address public immutable override escrow;
    uint256 public fee;
    bytes public lastPayload;
    address public lastToken;
    uint256 public lastAmount;
    uint256 public lastValue;
    bytes[] private _payloads;
    uint256[] private _amounts;

    error OnlyEscrow();

    constructor(address escrow_, bytes32 adapterId_) {
        escrow = escrow_;
        adapterId = adapterId_;
    }

    function setFee(uint256 fee_) external {
        fee = fee_;
    }

    /// The mock trusts any sibling unless a test clears it, so routes can be enabled without wiring.
    bool public siblingUnset;

    function setSiblingUnset(bool unset) external {
        siblingUnset = unset;
    }

    function trustedSibling(uint64) external view override returns (bytes32) {
        return siblingUnset ? bytes32(0) : bytes32(uint256(1));
    }

    function quoteCredit(uint64, address token, uint256 amount) external view override returns (uint256 credit) {
        uint256 net = amount > fee ? amount - fee : 0;
        return InvoiceV2Lib.toCanonical(net, IERC20Metadata(token).decimals());
    }

    function send(bytes calldata payload, address token, uint256 amount) external payable override {
        if (msg.sender != escrow) revert OnlyEscrow();
        lastPayload = payload;
        lastToken = token;
        lastAmount = amount;
        lastValue = msg.value;
        _payloads.push(payload);
        _amounts.push(amount);
    }

    function releaseTo(bytes calldata payload, address token, uint256 delivered) external {
        IERC20(token).forceApprove(escrow, delivered);
        IBridgeEscrowV2(escrow).release(payload, token, delivered);
    }

    function moveTo(address token, address recipient, uint256 amount) external {
        IERC20(token).safeTransfer(recipient, amount);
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
}

contract FeeOnTransferToken is Mock_ERC20 {
    uint16 public feeBps;

    constructor(uint8 decimals_, uint16 feeBps_) Mock_ERC20("FEE", decimals_) {
        feeBps = feeBps_;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0) && feeBps != 0) {
            uint256 fee = amount * feeBps / 10_000;
            super._update(from, to, amount - fee);
            if (fee != 0) super._update(from, address(0), fee);
        } else {
            super._update(from, to, amount);
        }
    }
}

/// @dev An adapter that answers the identity probes but has no usable `trustedSibling` getter: registration must
///      refuse it, or the write-once adapter id would be burned on an adapter no route can ever release for.
contract LegacyAdapter is IBridgeAdapterV2 {
    bytes32 public immutable override adapterId;
    address public immutable override escrow;

    constructor(address escrow_, bytes32 adapterId_) {
        escrow = escrow_;
        adapterId = adapterId_;
    }

    function quoteCredit(uint64, address, uint256) external pure override returns (uint256) {
        return 1;
    }

    function send(bytes calldata, address, uint256) external payable override {}

    /// The getter the escrow probes is broken, exactly like an adapter version without it.
    error TrustedSiblingUnavailable();

    function trustedSibling(uint64) external pure returns (bytes32) {
        revert TrustedSiblingUnavailable();
    }
}

contract BridgeEscrowV2Test is Test {
    uint64 internal constant SOURCE_CHAIN_ID = 11_111;
    uint64 internal constant DESTINATION_CHAIN_ID = 22_222;
    uint64 internal constant OTHER_SOURCE_CHAIN_ID = 33_333;
    uint64 internal constant WRONG_CHAIN_ID = 44_444;
    uint64 internal constant HOUR = 3_600;
    bytes32 internal constant ADAPTER_ID = keccak256("MOCK/v2");
    bytes32 internal constant ASSET = keccak256("USDC");
    bytes32 internal constant SECOND_ASSET = keccak256("WETH");
    bytes32 internal constant FEE_ASSET = keccak256("FEE");
    address internal constant OUTSIDER = address(0xBEEF);
    address internal constant CLOSER = address(0xCAFE);

    Mock_ERC20 internal usdc;
    Mock_ERC20 internal weth;
    BridgeEscrowV2 internal source;
    MockBridgeAdapter internal sourceAdapter;
    BridgeEscrowV2 internal destination;
    MockBridgeAdapter internal destinationAdapter;

    function setUp() public {
        usdc = new Mock_ERC20("USDC", 6);
        weth = new Mock_ERC20("WETH", 18);

        uint256 originalChainId = vm.getChainId();
        vm.chainId(SOURCE_CHAIN_ID);
        source = new BridgeEscrowV2(address(this), address(this), HOUR);
        sourceAdapter = new MockBridgeAdapter(address(source), ADAPTER_ID);
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        source.setDispatchEligible(_routeId(), true);

        vm.chainId(DESTINATION_CHAIN_ID);
        destination = new BridgeEscrowV2(address(this), address(this), HOUR);
        destinationAdapter = new MockBridgeAdapter(address(destination), ADAPTER_ID);
        destination.registerAdapter(ADAPTER_ID, address(destinationAdapter));
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        destination.enableRelease(_routeId());

        vm.chainId(originalChainId);
        source.setCloser(CLOSER);
    }

    function test_dispatchBooksCreditNonceTokensAndEncodedInvoice() public {
        uint256 amount = 8_000_000;
        uint256 adapterFee = 250_000;
        sourceAdapter.setFee(adapterFee);
        (bytes memory payload, bytes32 invoiceHash, uint256 credit) = _dispatch(amount, 7);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);

        assertEq(invoiceHash, InvoiceV2Lib.hash(invoice));
        assertEq(invoice.sourceChainId, SOURCE_CHAIN_ID);
        assertEq(invoice.destinationChainId, DESTINATION_CHAIN_ID);
        assertEq(invoice.adapterId, ADAPTER_ID);
        assertEq(invoice.fund, address(this));
        assertEq(invoice.asset, ASSET);
        assertEq(invoice.nonce, 1);
        assertEq(invoice.epoch, 7);
        assertEq(invoice.credit, (amount - adapterFee) * 1e12);
        assertEq(invoice.dispatchedAt, 7 * HOUR + 17);
        assertEq(credit, invoice.credit);
        assertEq(source.nonce(), 1);
        assertEq(source.sentAt(_routeId(), ASSET, 7), credit);
        assertEq(source.sentTotal(_routeId(), ASSET), credit);
        assertEq(usdc.balanceOf(address(sourceAdapter)), amount);
        assertEq(sourceAdapter.lastToken(), address(usdc));
        assertEq(sourceAdapter.lastAmount(), amount);
        assertEq(uint8(source.invoiceStatus(invoiceHash)), uint8(BridgeEscrowV2.InvoiceStatus.Dispatched));
    }

    function test_dispatchRejectsNonFundUnregisteredAssetAndIneligibleRoute() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedFund.selector);
        vm.prank(OUTSIDER);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, 1_000_000);

        vm.expectPartialRevert(BridgeEscrowV2.RouteAssetNotRegistered.selector);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, SECOND_ASSET, 1_000_000);

        source.setDispatchEligible(_routeId(), false);
        vm.expectPartialRevert(BridgeEscrowV2.DispatchNotEligible.selector);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, 1_000_000);
    }

    function test_dispatchRetirementStopsNewInvoicesButKeepsInFlightRelease() public {
        (bytes memory payload,, uint256 credit) = _dispatch(4_000_000, 3);
        source.setDispatchEligible(_routeId(), false);
        assertFalse(source.isDispatchEligible(_routeId()));

        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(4 * HOUR + 17);
        uint256 retiredAmount = 1_000_000;
        usdc.mint(address(this), retiredAmount);
        usdc.approve(address(source), retiredAmount);
        vm.expectPartialRevert(BridgeEscrowV2.DispatchNotEligible.selector);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, retiredAmount);

        _release(payload, address(usdc), 3_500_000);
        assertTrue(destination.isReleaseEnabled(_routeId()));
        assertEq(destination.receivedTotal(_routeId(), ASSET), credit);
    }

    function test_adapterAndRouteRegistrationAreWriteOnceAndEnumerable() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.AdapterAlreadyRegistered.selector);
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));

        vm.expectPartialRevert(BridgeEscrowV2.RouteAssetAlreadyRegistered.selector);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(weth));

        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, SECOND_ASSET, address(weth));
        assertEq(source.routeCount(), 1);
        (bytes32 routeId, uint64 src, uint64 dst, bytes32 adapterId) = source.routeAt(0);
        assertEq(routeId, _routeId());
        assertEq(src, SOURCE_CHAIN_ID);
        assertEq(dst, DESTINATION_CHAIN_ID);
        assertEq(adapterId, ADAPTER_ID);
        bytes32[] memory assets = source.assetsOf(routeId);
        assertEq(assets.length, 2);
        assertEq(assets[0], ASSET);
        assertEq(assets[1], SECOND_ASSET);
    }

    function test_registrationRequiresARegisteredAdapterAndThisChainAsOneEnd() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.AdapterNotRegistered.selector);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, keccak256("UNKNOWN/v2"), ASSET, address(usdc));

        vm.chainId(WRONG_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.InvalidRoute.selector);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, SECOND_ASSET, address(weth));
    }

    function test_adapterRegistrationChecksIdentityAndEscrowBinding() public {
        vm.chainId(SOURCE_CHAIN_ID);
        bytes32 reportedAdapterId = keccak256("OTHER/v2");
        bytes32 expectedAdapterId = keccak256("MISMATCH/v2");
        MockBridgeAdapter wrongId = new MockBridgeAdapter(address(source), reportedAdapterId);
        vm.expectPartialRevert(BridgeEscrowV2.AdapterConfigurationMismatch.selector);
        source.registerAdapter(expectedAdapterId, address(wrongId));

        bytes32 wrongEscrowId = keccak256("WRONG_ESCROW/v2");
        MockBridgeAdapter wrongEscrow = new MockBridgeAdapter(address(destination), wrongEscrowId);
        vm.expectPartialRevert(BridgeEscrowV2.AdapterConfigurationMismatch.selector);
        source.registerAdapter(wrongEscrowId, address(wrongEscrow));
    }

    function test_governanceSettersEnforceRouteSideAndWriteOnceRelease() public {
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.RouteNotSource.selector);
        destination.setDispatchEligible(_routeId(), true);
        vm.expectPartialRevert(BridgeEscrowV2.ReleaseAlreadyEnabled.selector);
        destination.enableRelease(_routeId());

        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.RouteNotDestination.selector);
        source.enableRelease(_routeId());

        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedGovernance.selector);
        vm.prank(OUTSIDER);
        source.setDispatchEligible(_routeId(), false);
    }

    /// R8/R9 are governance-only, write-once registrations: deleting `onlyGovernance` from any of them must fail
    /// a test, not pass silently.
    function test_governanceOnlySettersRejectOutsiders() public {
        vm.startPrank(OUTSIDER);

        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedGovernance.selector);
        source.registerAdapter(keccak256("OUTSIDER/v2"), address(sourceAdapter));

        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedGovernance.selector);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, SECOND_ASSET, address(weth));

        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedGovernance.selector);
        source.setCloser(OUTSIDER);

        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedGovernance.selector);
        destination.enableRelease(_routeId());

        vm.stopPrank();
        assertEq(source.registeredAdapter(keccak256("OUTSIDER/v2")), address(0), "nothing registered");
        assertEq(source.routeCount(), 1, "no route registered");
        assertEq(destination.isReleaseEnabled(_routeId()), true, "release state unchanged");
    }

    /// Release isolation per adapter: a payload naming adapter B may only release from adapter B itself.
    function test_releaseRejectsAnAdapterCallingForAnotherAdaptersInvoice() public {
        (bytes memory payload,,) = _dispatch(2_000_000, 2);
        vm.chainId(DESTINATION_CHAIN_ID);
        bytes32 otherAdapterId = keccak256("MOCK-B/v2");
        MockBridgeAdapter adapterB = new MockBridgeAdapter(address(destination), otherAdapterId);
        destination.registerAdapter(otherAdapterId, address(adapterB));

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.adapterId = otherAdapterId;
        bytes memory payloadB = InvoiceV2Lib.encode(invoice);

        usdc.mint(address(destinationAdapter), 1_000_000);
        vm.expectRevert(
            abi.encodeWithSelector(
                BridgeEscrowV2.UnauthorizedAdapter.selector, otherAdapterId, address(destinationAdapter)
            )
        );
        destinationAdapter.releaseTo(payloadB, address(usdc), 1_000_000);
        assertFalse(destination.released(keccak256(payloadB)));
    }

    /// An adapter without the `trustedSibling` getter could never release for a route (enableRelease refuses an
    /// unset sibling forever), so registration refuses it instead of burning the write-once adapter id.
    function test_registerAdapterRequiresTheTrustedSiblingGetter() public {
        vm.chainId(SOURCE_CHAIN_ID);
        bytes32 legacyId = keccak256("LEGACY/v2");
        LegacyAdapter legacy = new LegacyAdapter(address(source), legacyId);

        vm.expectPartialRevert(BridgeEscrowV2.AdapterConfigurationMismatch.selector);
        source.registerAdapter(legacyId, address(legacy));
        assertEq(source.registeredAdapter(legacyId), address(0), "write-once id not burned");

        // a retry with a complete adapter still works
        MockBridgeAdapter replacement = new MockBridgeAdapter(address(source), legacyId);
        source.registerAdapter(legacyId, address(replacement));
        assertEq(source.registeredAdapter(legacyId), address(replacement));
    }

    /// Siblings are write-once, so a route enabled before its sibling would accept no source, ever.
    function test_enableReleaseRequiresTheAdapterSibling() public {
        vm.chainId(DESTINATION_CHAIN_ID);
        destination.registerRoute(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET, address(usdc));
        bytes32 routeId = InvoiceV2Lib.routeId(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
        destinationAdapter.setSiblingUnset(true);

        vm.expectPartialRevert(BridgeEscrowV2.SiblingNotSet.selector);
        destination.enableRelease(routeId);
        assertFalse(destination.isReleaseEnabled(routeId));

        destinationAdapter.setSiblingUnset(false);
        destination.enableRelease(routeId);
        assertTrue(destination.isReleaseEnabled(routeId));
    }

    /// Write-once: a token address without code could never be corrected.
    function test_registerRouteRejectsATokenWithoutCode() public {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.TokenNotContract.selector);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, FEE_ASSET, OUTSIDER);
    }

    function test_releaseBooksPayloadEpochAndForwardsExactlyDelivered() public {
        (bytes memory payload, bytes32 invoiceHash, uint256 credit) = _dispatch(10_000_000, 5);
        uint256 delivered = 7_654_321;
        uint256 fundBalanceBefore = usdc.balanceOf(address(this));
        vm.warp(37 * HOUR + 10);

        _release(payload, address(usdc), delivered);

        assertEq(usdc.balanceOf(address(this)), fundBalanceBefore + delivered);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
        assertEq(destination.receivedAt(_routeId(), ASSET, 5), credit);
        assertEq(destination.receivedAt(_routeId(), ASSET, 37), 0);
        assertEq(destination.receivedTotal(_routeId(), ASSET), credit);
        assertTrue(destination.released(invoiceHash));
    }

    function test_releaseRejectsNonAdapterEvenWhenCallerHasApprovedFunds() public {
        (bytes memory payload,,) = _dispatch(2_000_000, 2);
        uint256 delivered = 1_000_000;
        usdc.mint(OUTSIDER, delivered);
        vm.prank(OUTSIDER);
        usdc.approve(address(destination), delivered);

        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedAdapter.selector);
        vm.prank(OUTSIDER);
        destination.release(payload, address(usdc), delivered);
    }

    function test_releaseRejectsWrongDestinationChainAndWrongFund() public {
        (bytes memory payload,,) = _dispatch(2_000_000, 2);
        uint256 delivered = 1_000_000;
        usdc.mint(address(destinationAdapter), delivered * 2);

        vm.chainId(WRONG_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.WrongDestinationChain.selector);
        destinationAdapter.releaseTo(payload, address(usdc), delivered);

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.fund = OUTSIDER;
        bytes memory wrongFundPayload = InvoiceV2Lib.encode(invoice);
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.WrongFund.selector);
        destinationAdapter.releaseTo(wrongFundPayload, address(usdc), delivered);
    }

    function test_releaseRejectsUnregisteredRouteAssetAndDisabledRoute() public {
        (bytes memory payload,,) = _dispatch(2_000_000, 2);
        uint256 delivered = 1_000_000;
        usdc.mint(address(destinationAdapter), delivered * 2);

        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.asset = SECOND_ASSET;
        bytes memory unknownAssetPayload = InvoiceV2Lib.encode(invoice);
        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeEscrowV2.RouteAssetNotRegistered.selector);
        destinationAdapter.releaseTo(unknownAssetPayload, address(usdc), delivered);

        destination.registerRoute(OTHER_SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, SECOND_ASSET, address(weth));
        invoice.sourceChainId = OTHER_SOURCE_CHAIN_ID;
        invoice.asset = SECOND_ASSET;
        invoice.credit = 123;
        bytes memory disabledPayload = InvoiceV2Lib.encode(invoice);
        vm.expectPartialRevert(BridgeEscrowV2.ReleaseNotEnabled.selector);
        destinationAdapter.releaseTo(disabledPayload, address(usdc), delivered);
    }

    function test_replayGuardRejectsASecondFullyFundedRelease() public {
        (bytes memory payload, bytes32 invoiceHash,) = _dispatch(2_000_000, 2);
        uint256 delivered = 1_000_000;
        _release(payload, address(usdc), delivered);
        usdc.mint(address(destinationAdapter), delivered);

        vm.expectPartialRevert(BridgeEscrowV2.InvoiceAlreadyReleased.selector);
        destinationAdapter.releaseTo(payload, address(usdc), delivered);
        assertTrue(destination.released(invoiceHash));
    }

    function test_wrongAssetDeliveryStillReleasesAndCounts() public {
        (bytes memory payload,, uint256 credit) = _dispatch(3_000_000, 6);
        uint256 delivered = 2 ether;
        uint256 balanceBefore = weth.balanceOf(address(this));
        _release(payload, address(weth), delivered);

        assertEq(weth.balanceOf(address(this)), balanceBefore + delivered);
        assertEq(destination.receivedAt(_routeId(), ASSET, 6), credit);
        assertEq(destination.wrongAssetDeliveries(_routeId()), 1);
    }

    /// A token that charges on the escrow→adapter hop would leave the adapter short of what the invoice credits, and
    /// the adapter's balance check could be met by other deliveries' parked funds. The escrow measures the hop and
    /// rejects the dispatch, leaving no counter or nonce behind.
    function test_feeOnTransferDispatchIsRejectedAtTheAdapterHop() public {
        FeeOnTransferToken feeToken = new FeeOnTransferToken(6, 1_000);
        vm.chainId(SOURCE_CHAIN_ID);
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, FEE_ASSET, address(feeToken));
        sourceAdapter.setFee(0);
        uint256 amount = 1_000_000;
        feeToken.mint(address(this), amount);
        feeToken.approve(address(source), amount);

        uint256 escrowReceipt = amount - (amount * 1_000 / 10_000);
        uint256 adapterReceipt = escrowReceipt - (escrowReceipt * 1_000 / 10_000);
        vm.expectRevert(
            abi.encodeWithSelector(BridgeEscrowV2.AdapterReceiptMismatch.selector, escrowReceipt, adapterReceipt)
        );
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, FEE_ASSET, amount);
        assertEq(source.nonce(), 0);
        assertEq(source.sentTotal(_routeId(), FEE_ASSET), 0);
    }

    function test_dispatchRejectsZeroCreditWithoutAdvancingCounters() public {
        uint256 amount = 1_000_000;
        sourceAdapter.setFee(amount);
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(2 * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);

        vm.expectPartialRevert(BridgeEscrowV2.ZeroCredit.selector);
        source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);
        assertEq(source.nonce(), 0);
        assertEq(source.sentTotal(_routeId(), ASSET), 0);
        assertEq(usdc.balanceOf(address(source)), 0);
    }

    function test_counterRangeMatchesReadsAndDerivesOldPartFromTotal() public {
        uint64[3] memory epochs = [uint64(2), uint64(3), uint64(7)];
        bytes[] memory payloads = new bytes[](epochs.length);
        for (uint256 i; i < epochs.length; ++i) {
            (payloads[i],,) = _dispatch((i + 1) * 1_000_000, epochs[i]);
        }

        vm.chainId(DESTINATION_CHAIN_ID);
        for (uint256 i; i < payloads.length; ++i) {
            uint256 delivered = sourceAdapter.amountAt(i);
            usdc.mint(address(destinationAdapter), delivered);
            destinationAdapter.releaseTo(payloads[i], address(usdc), delivered);
        }

        uint256[] memory sent = source.counterRange(_routeId(), ASSET, true, 2, 7);
        uint256[] memory received = destination.counterRange(_routeId(), ASSET, false, 2, 7);
        assertEq(sent.length, 6);
        assertEq(received.length, 6);
        for (uint256 i; i < sent.length; ++i) {
            uint64 epoch = uint64(i + 2);
            assertEq(sent[i], source.sentAt(_routeId(), ASSET, epoch));
            assertEq(received[i], destination.receivedAt(_routeId(), ASSET, epoch));
        }

        uint256 recent;
        for (uint256 i = 1; i < sent.length; ++i) recent += sent[i];
        uint256 oldPart = source.sentTotal(_routeId(), ASSET) - recent;
        assertEq(oldPart, source.sentAt(_routeId(), ASSET, 2));

        vm.expectPartialRevert(BridgeEscrowV2.CounterRangeTooLarge.selector);
        source.counterRange(_routeId(), ASSET, true, 0, 256);
        vm.expectPartialRevert(BridgeEscrowV2.InvalidEpochRange.selector);
        source.counterRange(_routeId(), ASSET, true, 8, 7);
    }

    function test_markClosedChangesNoCounterAndIsCloserOnly() public {
        (bytes memory payload, bytes32 invoiceHash, uint256 credit) = _dispatch(2_000_000, 9);
        uint256 sentBefore = source.sentAt(_routeId(), ASSET, 9);
        uint256 totalBefore = source.sentTotal(_routeId(), ASSET);
        assertEq(InvoiceV2Lib.decode(payload).credit, credit);

        vm.expectPartialRevert(BridgeEscrowV2.UnauthorizedCloser.selector);
        vm.prank(OUTSIDER);
        source.markClosed(invoiceHash);

        vm.prank(CLOSER);
        source.markClosed(invoiceHash);
        assertEq(uint8(source.invoiceStatus(invoiceHash)), uint8(BridgeEscrowV2.InvoiceStatus.Closed));
        assertEq(source.sentAt(_routeId(), ASSET, 9), sentBefore);
        assertEq(source.sentTotal(_routeId(), ASSET), totalBefore);
    }

    function test_constructorRejectsZeroEpochLength() public {
        vm.expectPartialRevert(BridgeEscrowV2.ZeroEpochLength.selector);
        new BridgeEscrowV2(address(this), address(this), 0);
    }

    /// The protocol's native fee is paid by the fund with `dispatch` and must reach the adapter untouched; the escrow
    /// never keeps ETH (it has no way to move it out).
    function test_dispatchForwardsTheNativeFeeToTheAdapter() public {
        uint256 amount = 2_000_000;
        uint256 fee = 0.01 ether;
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(4 * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        vm.deal(address(this), fee);

        source.dispatch{value: fee}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);

        assertEq(sourceAdapter.lastValue(), fee, "fee forwarded to the adapter");
        assertEq(address(sourceAdapter).balance, fee);
        assertEq(address(source).balance, 0, "the escrow keeps no ETH");
    }

    function _dispatch(uint256 amount, uint64 epoch)
        internal
        returns (bytes memory payload, bytes32 invoiceHash, uint256 credit)
    {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(uint256(epoch) * HOUR + 17);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        invoiceHash = source.dispatch(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET, amount);
        payload = sourceAdapter.lastPayload();
        credit = InvoiceV2Lib.decode(payload).credit;
    }

    function _release(bytes memory payload, address token, uint256 delivered) internal {
        vm.chainId(DESTINATION_CHAIN_ID);
        Mock_ERC20(token).mint(address(destinationAdapter), delivered);
        destinationAdapter.releaseTo(payload, token, delivered);
    }

    function _routeId() internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
    }
}
