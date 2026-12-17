// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
import {BridgeAdapterV2} from "src/bridge/v2/BridgeAdapterV2.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {StargateBridgeAdapterV2} from "src/bridge/v2/adapters/StargateBridgeAdapterV2.sol";
import {
    ILayerZeroComposer,
    IStargate,
    OFTFeeDetail,
    OFTLimit,
    OFTReceipt,
    MessagingFee,
    MessagingReceipt,
    SendParam,
    Ticket
} from "src/bridge/adapters/interfaces/IStargateInterfaces.sol";

contract MockStargatePoolV2 is IStargate {
    using SafeERC20 for IERC20;

    address public immutable override token;
    address public immutable endpoint;
    uint16 public immutable feeBps;
    uint256 public immutable nativeFee;
    uint64 public sendNonce;
    SendParam private _lastSendParam;
    MessagingFee private _lastFee;
    address public lastRefundAddress;
    uint256 public lastNativeValue;
    uint256 public nativeRefund;
    mapping(uint32 eid => uint64 credit) public paths;

    constructor(address token_, address endpoint_, uint16 feeBps_, uint256 nativeFee_) {
        token = token_;
        endpoint = endpoint_;
        feeBps = feeBps_;
        nativeFee = nativeFee_;
    }

    /// Stargate pools are not LayerZero OApps: the constructor guard reads the pool's own `endpoint` and path
    /// table. A zero `localEid` means no configured eid is exempt, so setUp must set a path for every eid.
    function localEid() external pure returns (uint32) {
        return 0;
    }

    function setPath(uint32 eid, uint64 credit) external {
        paths[eid] = credit;
    }

    function setNativeRefund(uint256 amount) external {
        nativeRefund = amount;
    }

    function quoteSend(SendParam calldata, bool payInLzToken) external view override returns (MessagingFee memory fee) {
        require(!payInLzToken, "native fee only");
        fee = MessagingFee({nativeFee: nativeFee, lzTokenFee: 0});
    }

    function quoteOFT(SendParam calldata sendParam)
        external
        view
        override
        returns (OFTLimit memory limit, OFTFeeDetail[] memory feeDetails, OFTReceipt memory receipt)
    {
        limit = OFTLimit({minAmountLD: 0, maxAmountLD: type(uint256).max});
        feeDetails = new OFTFeeDetail[](0);
        receipt = _receipt(sendParam.amountLD);
    }

    function sendToken(SendParam calldata sendParam, MessagingFee calldata fee, address refundAddress)
        external
        payable
        override
        returns (MessagingReceipt memory msgReceipt, OFTReceipt memory oftReceipt, Ticket memory ticket)
    {
        require(msg.value == fee.nativeFee, "unexpected native value");
        IERC20(token).safeTransferFrom(msg.sender, address(this), sendParam.amountLD);
        _lastSendParam = sendParam;
        _lastFee = fee;
        lastRefundAddress = refundAddress;
        lastNativeValue = msg.value;
        ++sendNonce;
        if (nativeRefund != 0) {
            require(nativeRefund <= msg.value, "refund exceeds sent fee");
            (bool success,) = payable(refundAddress).call{value: nativeRefund}("");
            require(success, "refund failed");
        }

        oftReceipt = _receipt(sendParam.amountLD);
        msgReceipt = MessagingReceipt({
            guid: keccak256(abi.encode(sendNonce, sendParam.to, sendParam.composeMsg)), nonce: sendNonce, fee: fee
        });
        ticket = Ticket({ticketId: 0, passengerBytes: bytes("")});
    }

    function lastSendParam() external view returns (SendParam memory) {
        return _lastSendParam;
    }

    function lastFee() external view returns (MessagingFee memory) {
        return _lastFee;
    }

    function quoteReceived(uint256 amountLD) external view returns (uint256) {
        return _receipt(amountLD).amountReceivedLD;
    }

    function _receipt(uint256 amountLD) private view returns (OFTReceipt memory) {
        return OFTReceipt({amountSentLD: amountLD, amountReceivedLD: amountLD * (10_000 - feeBps) / 10_000});
    }
}

contract MockLayerZeroEndpointV2 {
    function deliver(address receiver, address from, bytes calldata message) external {
        ILayerZeroComposer(receiver).lzCompose(from, bytes32(0), message, address(0), bytes(""));
    }
}

contract StargateBridgeAdapterV2Test is Test {
    uint64 internal constant SOURCE_CHAIN_ID = 11_111;
    uint64 internal constant DESTINATION_CHAIN_ID = 22_222;
    uint64 internal constant OTHER_SOURCE_CHAIN_ID = 33_333;
    uint64 internal constant OTHER_DESTINATION_CHAIN_ID = 44_444;
    uint32 internal constant SOURCE_EID = 40_111;
    uint32 internal constant DESTINATION_EID = 40_222;
    uint64 internal constant HOUR = 3_600;
    uint64 internal constant FINALITY_DELAY = 1_800;
    uint256 internal constant NATIVE_FEE = 0.01 ether;
    bytes32 internal constant ADAPTER_ID = keccak256("Stargate/v2");
    bytes32 internal constant ASSET_6 = keccak256("USDC");
    bytes32 internal constant ASSET_18 = keccak256("WETH");
    bytes32 internal constant ASSET_CROSS_DECIMALS = keccak256("CROSS-DECIMALS");
    address internal constant OUTSIDER = address(0xBEEF);

    Mock_ERC20 internal usdc;
    Mock_ERC20 internal token18;
    MockStargatePoolV2 internal pool6;
    MockStargatePoolV2 internal pool18;
    MockLayerZeroEndpointV2 internal endpoint;
    BridgeEscrowV2 internal source;
    StargateBridgeAdapterV2 internal sourceAdapter;
    BridgeEscrowV2 internal destination;
    StargateBridgeAdapterV2 internal destinationAdapter;

    function setUp() public {
        usdc = new Mock_ERC20("USDC", 6);
        token18 = new Mock_ERC20("WETH", 18);
        endpoint = new MockLayerZeroEndpointV2();
        pool6 = new MockStargatePoolV2(address(usdc), address(endpoint), 1_000, NATIVE_FEE);
        pool18 = new MockStargatePoolV2(address(token18), address(endpoint), 1_000, NATIVE_FEE);
        // both pools must be able to send to every configured eid (the constructor guard reads the path table)
        pool6.setPath(SOURCE_EID, type(uint64).max);
        pool6.setPath(DESTINATION_EID, type(uint64).max);
        pool18.setPath(SOURCE_EID, type(uint64).max);
        pool18.setPath(DESTINATION_EID, type(uint64).max);
        vm.deal(address(this), 100 ether);

        uint256 originalChainId = vm.getChainId();

        vm.chainId(SOURCE_CHAIN_ID);
        source = new BridgeEscrowV2(address(this), address(this), HOUR);
        sourceAdapter = _deployAdapter(
            address(source),
            _addresses(address(usdc), address(token18)),
            _addresses(address(pool6), address(pool18)),
            DESTINATION_CHAIN_ID,
            DESTINATION_EID
        );
        source.registerAdapter(ADAPTER_ID, address(sourceAdapter));
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET_6, address(usdc));
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET_18, address(token18));
        source.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET_CROSS_DECIMALS, address(token18));

        vm.chainId(DESTINATION_CHAIN_ID);
        destination = new BridgeEscrowV2(address(this), address(this), HOUR);
        destinationAdapter = _deployAdapter(
            address(destination),
            _addresses(address(usdc), address(token18)),
            _addresses(address(pool6), address(pool18)),
            SOURCE_CHAIN_ID,
            SOURCE_EID
        );
        destination.registerAdapter(ADAPTER_ID, address(destinationAdapter));
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET_6, address(usdc));
        destination.registerRoute(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET_18, address(token18));
        // On this route the destination's home token is 6-decimal USDC, while the source sends 18-decimal WETH.
        destination.registerRoute(
            SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID, ASSET_CROSS_DECIMALS, address(usdc)
        );
        destinationAdapter.setTrustedSibling(SOURCE_CHAIN_ID, _sibling(address(sourceAdapter)));
        destination.enableRelease(_routeId(ASSET_6));

        vm.chainId(SOURCE_CHAIN_ID);
        sourceAdapter.setTrustedSibling(DESTINATION_CHAIN_ID, _sibling(address(destinationAdapter)));
        source.setDispatchEligible(_routeId(ASSET_6), true);

        vm.chainId(originalChainId);
    }

    function test_quoteCreditCanonicalizesSixAndEighteenDecimalOftMinimums() public view {
        uint256 amount6 = 2_000_000;
        uint256 amount18 = 4 ether;
        uint256 minimum6 = pool6.quoteReceived(amount6);
        uint256 minimum18 = pool18.quoteReceived(amount18);

        assertEq(
            sourceAdapter.quoteCredit(DESTINATION_CHAIN_ID, address(usdc), amount6),
            InvoiceV2Lib.toCanonical(minimum6, 6)
        );
        assertEq(
            sourceAdapter.quoteCredit(DESTINATION_CHAIN_ID, address(token18), amount18),
            InvoiceV2Lib.toCanonical(minimum18, 18)
        );
    }

    function test_dispatchPinsOftMinimumAndCarriesInvoiceBytesUnchanged() public {
        uint256 amount6 = 2_000_000;
        bytes memory payload6 = _dispatch(ASSET_6, address(usdc), amount6);
        SendParam memory sent6 = pool6.lastSendParam();
        uint256 expectedMinimum6 = pool6.quoteReceived(amount6);
        InvoiceV2Lib.Invoice memory invoice6 = InvoiceV2Lib.decode(payload6);

        assertEq(sent6.minAmountLD, expectedMinimum6, "minAmountLD is the in-tx quote");
        assertEq(sent6.composeMsg, payload6, "invoice payload is not rewritten");
        assertEq(keccak256(sent6.composeMsg), keccak256(payload6));
        assertEq(sent6.extraOptions, _expectedComposeOptions(), "LayerZero lzCompose gas option");
        assertEq(invoice6.credit, InvoiceV2Lib.toCanonical(expectedMinimum6, 6));
        assertEq(source.sentTotal(_routeId(ASSET_6), ASSET_6), invoice6.credit);
        assertEq(usdc.allowance(address(sourceAdapter), address(pool6)), 0, "pool approval reset");

        uint256 amount18 = 4 ether;
        bytes memory payload18 = _dispatch(ASSET_18, address(token18), amount18);
        SendParam memory sent18 = pool18.lastSendParam();
        uint256 expectedMinimum18 = pool18.quoteReceived(amount18);
        InvoiceV2Lib.Invoice memory invoice18 = InvoiceV2Lib.decode(payload18);

        assertEq(sent18.minAmountLD, expectedMinimum18, "18-decimal minAmountLD is the in-tx quote");
        assertEq(sent18.composeMsg, payload18, "18-decimal invoice payload is unchanged");
        assertEq(invoice18.credit, InvoiceV2Lib.toCanonical(expectedMinimum18, 18));
        assertEq(source.sentTotal(_routeId(ASSET_18), ASSET_18), invoice18.credit);
    }

    function test_sendRejectsAnUnsetSibling() public {
        bytes memory payload = _dispatch(ASSET_6, address(usdc), 1_000_000);
        StargateBridgeAdapterV2 unsetSiblingAdapter = _deployAdapter(
            address(source),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            DESTINATION_CHAIN_ID,
            DESTINATION_EID
        );
        usdc.mint(address(unsetSiblingAdapter), 1_000_000);

        vm.expectPartialRevert(StargateBridgeAdapterV2.UntrustedSibling.selector);
        vm.prank(address(source));
        unsetSiblingAdapter.send(payload, address(usdc), 1_000_000);
    }

    function test_sendRejectsWhenRequotedCreditDiffersFromInvoice() public {
        uint256 amount = 1_000_000;
        bytes memory payload = _dispatch(ASSET_6, address(usdc), amount);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.credit += 1;
        usdc.mint(address(sourceAdapter), amount);

        vm.expectPartialRevert(StargateBridgeAdapterV2.QuotedCreditMismatch.selector);
        vm.prank(address(source));
        sourceAdapter.send(InvoiceV2Lib.encode(invoice), address(usdc), amount);
    }

    function test_dispatchRejectsInsufficientNativeFee() public {
        uint256 amount = 1_000_000;
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        vm.chainId(SOURCE_CHAIN_ID);

        vm.expectPartialRevert(StargateBridgeAdapterV2.InsufficientNativeFee.selector);
        source.dispatch{value: NATIVE_FEE - 1}(ADAPTER_ID, DESTINATION_CHAIN_ID, ASSET_6, amount);
    }

    function test_dispatchRefundsExcessNativeFeeToTheFund() public {
        uint256 amount = 1_000_000;
        uint256 excess = 0.2 ether;
        uint256 protocolRefund = 0.003 ether;
        pool6.setNativeRefund(protocolRefund);
        usdc.mint(address(this), amount);
        usdc.approve(address(source), amount);
        uint256 balanceBefore = address(this).balance;

        _dispatchWithValue(ASSET_6, address(usdc), amount, NATIVE_FEE + excess);

        assertEq(address(this).balance, balanceBefore - NATIVE_FEE + protocolRefund, "all unspent fee reaches fund");
        assertEq(pool6.lastNativeValue(), NATIVE_FEE, "only the quoted fee reaches Stargate");
        assertEq(pool6.lastRefundAddress(), address(sourceAdapter));
        assertEq(address(sourceAdapter).balance, 0, "no native fee remains on adapter");
    }

    function test_lzComposeRejectsUnauthenticatedCallerPoolEidAndSibling() public {
        bytes memory payload = _dispatch(ASSET_6, address(usdc), 1_000_000);
        uint256 delivered = pool6.quoteReceived(1_000_000);
        bytes32 sibling = _sibling(address(sourceAdapter));
        bytes memory validMessage = _composeMessage(SOURCE_EID, delivered, sibling, payload);

        vm.expectPartialRevert(StargateBridgeAdapterV2.OnlyEndpoint.selector);
        vm.prank(OUTSIDER);
        destinationAdapter.lzCompose(address(pool6), bytes32(0), validMessage, address(0), bytes(""));

        vm.expectPartialRevert(StargateBridgeAdapterV2.UnregisteredPool.selector);
        endpoint.deliver(address(destinationAdapter), OUTSIDER, validMessage);

        bytes memory unknownEid = _composeMessage(SOURCE_EID + 1, delivered, sibling, payload);
        vm.expectPartialRevert(StargateBridgeAdapterV2.UnknownSourceEid.selector);
        endpoint.deliver(address(destinationAdapter), address(pool6), unknownEid);

        bytes memory wrongSibling = _composeMessage(SOURCE_EID, delivered, keccak256("wrong sibling"), payload);
        vm.expectPartialRevert(BridgeAdapterV2.UntrustedSource.selector);
        endpoint.deliver(address(destinationAdapter), address(pool6), wrongSibling);
    }

    function test_lzComposeRejectsPayloadSourceDifferentFromAuthenticatedEid() public {
        bytes memory payload = _dispatch(ASSET_6, address(usdc), 1_000_000);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.sourceChainId = OTHER_SOURCE_CHAIN_ID;

        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeAdapterV2.PayloadSourceChainMismatch.selector);
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, 0, _sibling(address(sourceAdapter)), InvoiceV2Lib.encode(invoice))
        );
    }

    function test_lzComposeRejectsPayloadForDifferentAdapterId() public {
        bytes memory payload = _dispatch(ASSET_6, address(usdc), 1_000_000);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.adapterId = keccak256("CCIP/v2");

        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeAdapterV2.PayloadAdapterIdMismatch.selector);
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, 0, _sibling(address(sourceAdapter)), InvoiceV2Lib.encode(invoice))
        );
    }

    function test_lzComposeRejectsPayloadForDifferentDestinationChain() public {
        bytes memory payload = _dispatch(ASSET_6, address(usdc), 1_000_000);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        invoice.destinationChainId = OTHER_DESTINATION_CHAIN_ID;

        vm.chainId(DESTINATION_CHAIN_ID);
        vm.expectPartialRevert(BridgeAdapterV2.PayloadDestinationChainMismatch.selector);
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, 0, _sibling(address(sourceAdapter)), InvoiceV2Lib.encode(invoice))
        );
    }

    function test_validComposeParksUntilFinalityThenReleasesOnceAtPayloadCredit() public {
        uint256 amount = 1_000_000;
        bytes memory payload = _dispatch(ASSET_6, address(usdc), amount);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        uint256 delivered = pool6.quoteReceived(amount);
        uint64 releasableAt = invoice.dispatchedAt + FINALITY_DELAY;
        bytes32 payloadHash = keccak256(payload);

        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationAdapter), delivered);
        uint256 fundBefore = usdc.balanceOf(address(this));
        uint256 gasBefore = gasleft();
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, delivered, _sibling(address(sourceAdapter)), payload)
        );
        uint256 parkGas = gasBefore - gasleft();

        // the measured parking must fit the gas limit the compose options request
        emit log_named_uint("lzCompose park gas (unit, includes call overhead)", parkGas);
        assertTrue(parkGas <= destinationAdapter.COMPOSE_GAS_LIMIT(), "parking must fit the message gas limit");
        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(payloadHash);
        assertEq(record.token, address(usdc));
        assertEq(record.amount, delivered);
        assertEq(record.releasableAt, releasableAt);
        assertEq(destination.receivedTotal(_routeId(ASSET_6), ASSET_6), 0);
        assertEq(usdc.balanceOf(address(this)), fundBefore);

        vm.expectPartialRevert(BridgeAdapterV2.NotReleasableYet.selector);
        destinationAdapter.releaseParked(payload);

        vm.warp(uint256(releasableAt) + 1);
        vm.prank(OUTSIDER);
        destinationAdapter.releaseParked(payload);

        assertTrue(destination.released(payloadHash));
        assertEq(destination.receivedAt(_routeId(ASSET_6), ASSET_6, invoice.epoch), invoice.credit);
        assertEq(destination.receivedTotal(_routeId(ASSET_6), ASSET_6), invoice.credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered);
        assertEq(usdc.balanceOf(address(destinationAdapter)), 0);
        assertEq(usdc.allowance(address(destinationAdapter), address(destination)), 0);

        vm.expectPartialRevert(BridgeAdapterV2.NotParked.selector);
        destinationAdapter.releaseParked(payload);
    }

    function test_zeroDeliveryStillParksBooksCreditAndReleasesNothing() public {
        uint256 amount = 1_000_000;
        bytes memory payload = _dispatch(ASSET_6, address(usdc), amount);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        uint64 releasableAt = invoice.dispatchedAt + FINALITY_DELAY;

        vm.chainId(DESTINATION_CHAIN_ID);
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, 0, _sibling(address(sourceAdapter)), payload)
        );

        BridgeAdapterV2.Parked memory record = destinationAdapter.parkedOf(keccak256(payload));
        assertEq(record.token, address(usdc));
        assertEq(record.amount, 0);
        assertEq(record.releasableAt, releasableAt);
        assertEq(destination.receivedTotal(_routeId(ASSET_6), ASSET_6), 0);

        uint256 fundBefore = usdc.balanceOf(address(this));
        vm.warp(uint256(releasableAt) + 1);
        destinationAdapter.releaseParked(payload);

        assertTrue(destination.released(keccak256(payload)));
        assertEq(destination.receivedTotal(_routeId(ASSET_6), ASSET_6), invoice.credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore);
    }

    function test_eighteenToSixDecimalDeliveryForwardsDestinationUnitsAndBooksCanonicalCredit() public {
        uint256 amount18 = 10 ether;
        bytes memory payload = _dispatch(ASSET_CROSS_DECIMALS, address(token18), amount18);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        uint256 delivered6 = 9_000_000;
        uint64 releasableAt = invoice.dispatchedAt + FINALITY_DELAY;

        assertEq(invoice.credit, 9 ether, "source quote is canonical 18 decimals");

        vm.chainId(DESTINATION_CHAIN_ID);
        usdc.mint(address(destinationAdapter), delivered6);
        uint256 fundBefore = usdc.balanceOf(address(this));
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, delivered6, _sibling(address(sourceAdapter)), payload)
        );
        vm.warp(uint256(releasableAt) + 1);
        destinationAdapter.releaseParked(payload);

        assertEq(destination.receivedTotal(_routeId(ASSET_CROSS_DECIMALS), ASSET_CROSS_DECIMALS), invoice.credit);
        assertEq(usdc.balanceOf(address(this)), fundBefore + delivered6, "destination 6-decimal units forwarded");
    }

    function test_shortCrossDecimalDeliveryBooksCreditAndForwardsWhatArrived() public {
        uint256 amount18 = 10 ether;
        bytes memory payload = _dispatch(ASSET_CROSS_DECIMALS, address(token18), amount18);
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.decode(payload);
        uint256 shortDelivered6 = 5_000_000;
        uint64 releasableAt = invoice.dispatchedAt + FINALITY_DELAY;

        vm.chainId(DESTINATION_CHAIN_ID);
        vm.warp(uint256(releasableAt) + 1);
        usdc.mint(address(destinationAdapter), shortDelivered6);
        uint256 fundBefore = usdc.balanceOf(address(this));
        endpoint.deliver(
            address(destinationAdapter),
            address(pool6),
            _composeMessage(SOURCE_EID, shortDelivered6, _sibling(address(sourceAdapter)), payload)
        );

        assertEq(
            destination.receivedAt(_routeId(ASSET_CROSS_DECIMALS), ASSET_CROSS_DECIMALS, invoice.epoch), invoice.credit
        );
        assertEq(usdc.balanceOf(address(this)), fundBefore + shortDelivered6, "only the shortfall-adjusted delivery");
    }

    function test_protocolPoolsAndSourceMapsHaveNoSetters() public {
        _assertUnknownSelector(abi.encodeWithSignature("setEndpoint(address)", OUTSIDER));
        _assertUnknownSelector(abi.encodeWithSignature("setStargatePool(address,address)", OUTSIDER, OUTSIDER));
        _assertUnknownSelector(abi.encodeWithSignature("setPoolForToken(address,address)", OUTSIDER, OUTSIDER));
        _assertUnknownSelector(abi.encodeWithSignature("setEidMapping(uint64,uint32)", SOURCE_CHAIN_ID, SOURCE_EID));
        _assertUnknownSelector(abi.encodeWithSignature("setEidForChainId(uint64,uint32)", SOURCE_CHAIN_ID, SOURCE_EID));
        _assertUnknownSelector(abi.encodeWithSignature("setChainIdForEid(uint32,uint64)", SOURCE_EID, SOURCE_CHAIN_ID));
        _assertUnknownSelector(
            abi.encodeWithSignature("setFinalityDelay(uint64,uint64)", SOURCE_CHAIN_ID, FINALITY_DELAY)
        );
        _assertUnknownSelector(
            abi.encodeWithSignature("setFinalityDelayForChainId(uint64,uint64)", SOURCE_CHAIN_ID, FINALITY_DELAY)
        );
    }

    /// @dev Raw constructor for the guard tests below; `_deployAdapter` adds its single-eid defaults on top.
    function _deploy(
        address escrow_,
        address endpoint_,
        address[] memory tokens_,
        address[] memory pools_,
        uint64[] memory chainIds_,
        uint32[] memory eids_,
        uint64[] memory delays_
    ) internal returns (StargateBridgeAdapterV2) {
        return new StargateBridgeAdapterV2(escrow_, endpoint_, tokens_, pools_, chainIds_, eids_, delays_);
    }

    function _chainIds(uint64 chainId) internal pure returns (uint64[] memory ids) {
        ids = new uint64[](1);
        ids[0] = chainId;
    }

    function _eids(uint32 eid) internal pure returns (uint32[] memory values) {
        values = new uint32[](1);
        values[0] = eid;
    }

    function _delays(uint64 delay) internal pure returns (uint64[] memory values) {
        values = new uint64[](1);
        values[0] = delay;
    }

    function _twoDelays(uint64 delay) internal pure returns (uint64[] memory values) {
        values = new uint64[](2);
        values[0] = delay;
        values[1] = delay;
    }

    function _twoIds(uint64 a, uint64 b) internal pure returns (uint64[] memory values) {
        values = new uint64[](2);
        values[0] = a;
        values[1] = b;
    }

    function _twoEids(uint32 a, uint32 b) internal pure returns (uint32[] memory values) {
        values = new uint32[](2);
        values[0] = a;
        values[1] = b;
    }

    function test_constructorRejectsZeroEndpoint() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.ZeroEndpoint.selector);
        _deploy(
            address(source),
            address(0),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsInvalidArrayLengths() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.InvalidArrayLengths.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _twoIds(DESTINATION_CHAIN_ID, SOURCE_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsInvalidToken() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.InvalidToken.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(0)),
            _addresses(address(pool6)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsInvalidPool() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.InvalidPool.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(OUTSIDER),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    /// The pool must receive through the same endpoint the adapter composes on, read live from the pool.
    function test_constructorRejectsPoolForADifferentEndpoint() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.PoolEndpointMismatch.selector);
        _deploy(
            address(source),
            OUTSIDER,
            _addresses(address(token18)),
            _addresses(address(pool18)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );

        StargateBridgeAdapterV2 adapter = _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
        assertEq(address(adapter.endpoint()), address(endpoint));
    }

    /// A typo'd eid has no path on the pool: every outbound send on it would revert `Path_InsufficientCredit`.
    function test_constructorRejectsPoolWithoutAPathToTheEid() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.PoolPathMissing.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(SOURCE_EID + 7),
            _delays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsInvalidChainConfiguration() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.InvalidChainConfiguration.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _chainIds(0),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    /// Stargate keeps its non-zero rule: a lane with no delay would release a pre-finality delivery.
    function test_constructorRejectsZeroFinalityDelay() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.ZeroFinalityDelay.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(0)
        );
    }

    function test_constructorRejectsDuplicateChainId() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.DuplicateChainId.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _twoIds(DESTINATION_CHAIN_ID, DESTINATION_CHAIN_ID),
            _twoEids(DESTINATION_EID, DESTINATION_EID + 1),
            _twoDelays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsDuplicateEid() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.DuplicateEid.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc)),
            _addresses(address(pool6)),
            _twoIds(DESTINATION_CHAIN_ID, DESTINATION_CHAIN_ID + 1),
            _twoEids(DESTINATION_EID, DESTINATION_EID),
            _twoDelays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsDuplicateToken() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.DuplicateToken.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc), address(usdc)),
            _addresses(address(pool6), address(pool18)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsDuplicatePool() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.DuplicatePool.selector);
        _deploy(
            address(source),
            address(endpoint),
            _addresses(address(usdc), address(token18)),
            _addresses(address(pool6), address(pool6)),
            _chainIds(DESTINATION_CHAIN_ID),
            _eids(DESTINATION_EID),
            _delays(FINALITY_DELAY)
        );
    }

    function test_constructorRejectsPoolForDifferentToken() public {
        vm.expectPartialRevert(StargateBridgeAdapterV2.PoolTokenMismatch.selector);
        _deployAdapter(
            address(source),
            _addresses(address(usdc)),
            _addresses(address(pool18)),
            DESTINATION_CHAIN_ID,
            DESTINATION_EID
        );
    }

    function _deployAdapter(
        address escrow_,
        address[] memory tokens_,
        address[] memory pools_,
        uint64 chainId_,
        uint32 eid_
    ) internal returns (StargateBridgeAdapterV2 adapter) {
        uint64[] memory chainIds = new uint64[](1);
        chainIds[0] = chainId_;
        uint32[] memory eids = new uint32[](1);
        eids[0] = eid_;
        uint64[] memory delays = new uint64[](1);
        delays[0] = FINALITY_DELAY;
        adapter = new StargateBridgeAdapterV2(escrow_, address(endpoint), tokens_, pools_, chainIds, eids, delays);
    }

    function _dispatch(bytes32 asset, address token, uint256 amount) internal returns (bytes memory payload) {
        MockStargatePoolV2 pool = token == address(usdc) ? pool6 : pool18;
        return _dispatchWithValue(asset, token, amount, pool.nativeFee());
    }

    function _dispatchWithValue(bytes32 asset, address token, uint256 amount, uint256 value)
        internal
        returns (bytes memory payload)
    {
        vm.chainId(SOURCE_CHAIN_ID);
        vm.warp(100 * HOUR + 17);
        MockStargatePoolV2 pool = token == address(usdc) ? pool6 : pool18;
        IERC20(token).approve(address(source), amount);
        if (IERC20(token).balanceOf(address(this)) < amount) {
            if (token == address(usdc)) usdc.mint(address(this), amount - IERC20(token).balanceOf(address(this)));
            else token18.mint(address(this), amount - IERC20(token).balanceOf(address(this)));
        }

        source.dispatch{value: value}(ADAPTER_ID, DESTINATION_CHAIN_ID, asset, amount);
        payload = pool.lastSendParam().composeMsg;
    }

    function _expectedComposeOptions() internal view returns (bytes memory) {
        return abi.encodePacked(
            uint16(3), uint8(1), uint16(35), uint8(3), uint16(0), sourceAdapter.COMPOSE_GAS_LIMIT(), uint128(0)
        );
    }

    function _composeMessage(uint32 srcEid, uint256 amountLD, bytes32 composeFrom, bytes memory payload)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(uint64(1), srcEid, amountLD, composeFrom, payload);
    }

    function _addresses(address first) internal pure returns (address[] memory values) {
        values = new address[](1);
        values[0] = first;
    }

    function _addresses(address first, address second) internal pure returns (address[] memory values) {
        values = new address[](2);
        values[0] = first;
        values[1] = second;
    }

    function _sibling(address adapter) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(adapter)));
    }

    function _routeId(bytes32) internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(SOURCE_CHAIN_ID, DESTINATION_CHAIN_ID, ADAPTER_ID);
    }

    function _assertUnknownSelector(bytes memory callData) internal {
        (bool success,) = address(sourceAdapter).call(callData);
        assertFalse(success);
    }
    receive() external payable {}
}
