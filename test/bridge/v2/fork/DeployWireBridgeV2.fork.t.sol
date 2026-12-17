// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {BridgeV2Config} from "script/utils/BridgeV2Config.sol";
import {SafeTxBuilder} from "script/utils/SafeTxBuilder.sol";
import {DeployBridgeV2} from "script/deploy/06_DeployBridgeV2.s.sol";
import {WireBridgeV2} from "script/manage/WireBridgeV2.s.sol";
import {IBridgeEscrowV2} from "src/bridge/v2/interfaces/IBridgeEscrowV2.sol";
import {BridgeEscrowV2} from "src/bridge/v2/BridgeEscrowV2.sol";
import {CcipBridgeAdapterV2} from "src/bridge/v2/adapters/CcipBridgeAdapterV2.sol";
import {InvoiceV2Lib} from "src/bridge/v2/InvoiceV2Lib.sol";
import {Client} from "@chainlink/src/v0.8/ccip/libraries/Client.sol";
import {IRouterClient} from "@chainlink/src/v0.8/ccip/interfaces/IRouterClient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title DeployWireBridgeV2ForkTest
/// @notice Fork rehearsal of the bridge v2 deploy and wiring scripts (plan task 7, spec §9 rollout step 2): the
///      deploy runs for a test fund on mainnet (real protocol config from script/config/bridge-v2/1.json, real
///      CCIP router and Stargate pool) and on the destination chain SIMULATED on the same fork (the
///      BridgeTestBase.fork.sol pattern — two real forks would not help, because no cross-chain message is
///      deliverable offline either way); the wiring script's batches are executed as the fund's governance in
///      order; then one CCIP transfer dispatches through the real router and releases into the fund, and the
///      counters agree on both escrows.
/// @dev The simulated leg's protocol contracts are stand-ins (a CCIP router and a Stargate pool implemented in
///      this file) because the real Arbitrum contracts have no code on a mainnet fork: the CCIP adapter's
///      constructor validates each lane against the live router and the Stargate adapter each lane against the
///      live pool, and the mainnet router does not answer for Ethereum's own selector. Everything the scripts
///      assert — predicted CREATE2 addresses, constructor bindings, the wiring preflights, the batch contents
///      and the escrow/counter invariants — is exercised for real.
contract DeployWireBridgeV2ForkTest is TestEnvConfigurator {
    uint64 internal constant MAINNET_CHAIN_ID = 1;
    uint64 internal constant ARBITRUM_CHAIN_ID = 42_161;
    uint64 internal constant ETHEREUM_SELECTOR = 5009297550715157269;
    uint64 internal constant ARBITRUM_SELECTOR = 4949039107694359620;
    uint32 internal constant ETHEREUM_EID = 30_101;
    uint32 internal constant ARBITRUM_EID = 30_110;
    uint64 internal constant HOUR = 3_600;
    uint64 internal constant DELAY_ETHEREUM = 900;
    uint64 internal constant DELAY_ARBITRUM = 1800;
    uint256 internal constant AMOUNT = 1000e6;

    address internal constant MAINNET_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant MAINNET_CCIP_ROUTER = 0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D;
    address internal constant MAINNET_LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    address internal constant MAINNET_SG_POOL = 0xc026395860Db2d07ee33e05fE50ed7bD583189C7;

    bytes32 internal constant CCIP_ID = keccak256("CCIP/v2");
    bytes32 internal constant STARGATE_ID = keccak256("Stargate/v2");
    bytes32 internal constant ASSET = keccak256("USDC");
    bytes32 internal constant DISPATCHED_TOPIC =
        keccak256("InvoiceDispatched(bytes32,bytes32,bytes32,uint64,uint64,uint256,address,uint256)");

    address public fund;
    address public governance;

    BridgeEscrowV2 public sourceEscrow;
    CcipBridgeAdapterV2 public sourceCcip;
    address public sourceStargate;
    BridgeEscrowV2 public destinationEscrow;
    CcipBridgeAdapterV2 public destinationCcip;
    address public destinationStargate;

    WireHarness public harness;
    DeployBridgeV2 public deployScript;

    function setUp() public {
        createSelectForkWithCadence(getAlchemyUrl("eth-mainnet"));
        vm.chainId(MAINNET_CHAIN_ID);
        fund = makeAddr("fund");
        governance = makeAddr("governance");
        harness = new WireHarness();
        deployScript = new DeployBridgeV2();

        _deployMainnet();
        vm.chainId(ARBITRUM_CHAIN_ID);
        _deploySimulatedArbitrum();
        vm.chainId(MAINNET_CHAIN_ID);
    }

    function _deployMainnet() internal {
        BridgeV2Config.FundConfig memory fundCfg = _fundConfig();
        BridgeV2Config.ProtocolConfig memory proto =
            BridgeV2Config.readProtocolConfig(vm, MAINNET_CHAIN_ID, fundCfg.chains);
        DeployBridgeV2.Deployments memory d = deployScript.deploy(fundCfg, proto);
        sourceEscrow = BridgeEscrowV2(d.escrow);
        sourceCcip = CcipBridgeAdapterV2(d.ccipAdapter);
        sourceStargate = d.stargateAdapter;
    }

    function _deploySimulatedArbitrum() internal {
        BridgeV2Config.FundConfig memory fundCfg = _fundConfig();
        // Remote-only lane tables (see readProtocolConfig): for the simulated Arbitrum leg that is chain 1,
        // backed by mainnet contracts (and mock stand-ins) that exist on this fork.
        BridgeV2Config.ProtocolConfig memory proto;
        proto.ccipRouter = address(new MockCcipRouter());
        proto.lzEndpoint = MAINNET_LZ_ENDPOINT;
        proto.chainIds = new uint64[](1);
        proto.chainIds[0] = MAINNET_CHAIN_ID;
        proto.ccipSelectors = new uint64[](1);
        proto.ccipSelectors[0] = ETHEREUM_SELECTOR;
        proto.ccipDelays = new uint64[](1);
        proto.ccipDelays[0] = DELAY_ETHEREUM;
        proto.sgEids = new uint32[](1);
        proto.sgEids[0] = ETHEREUM_EID;
        proto.sgDelays = new uint64[](1);
        proto.sgDelays[0] = DELAY_ETHEREUM;
        proto.sgTokens = new address[](1);
        proto.sgTokens[0] = MAINNET_USDC;
        proto.sgPools = new address[](1);
        proto.sgPools[0] = address(new MockStargatePool(MAINNET_USDC, MAINNET_LZ_ENDPOINT));

        DeployBridgeV2.Deployments memory d = deployScript.deploy(fundCfg, proto);
        destinationEscrow = BridgeEscrowV2(d.escrow);
        destinationCcip = CcipBridgeAdapterV2(d.ccipAdapter);
        destinationStargate = d.stargateAdapter;
    }

    function _fundConfig() internal view returns (BridgeV2Config.FundConfig memory cfg) {
        cfg.name = "test";
        cfg.fund = fund;
        cfg.governance = governance;
        cfg.epochLength = HOUR;
        cfg.chains = new uint64[](2);
        cfg.chains[0] = MAINNET_CHAIN_ID;
        cfg.chains[1] = ARBITRUM_CHAIN_ID;
        // The simulated Arbitrum leg holds mainnet USDC (same fork), so both ends key the same token address.
        cfg.routes = new BridgeV2Config.Route[](4);
        cfg.routes[0] = _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP");
        cfg.routes[1] = _route(ARBITRUM_CHAIN_ID, MAINNET_CHAIN_ID, "CCIP");
        cfg.routes[2] = _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "Stargate");
        cfg.routes[3] = _route(ARBITRUM_CHAIN_ID, MAINNET_CHAIN_ID, "Stargate");
    }

    function _route(uint64 src, uint64 dst, string memory adapter)
        internal
        view
        returns (BridgeV2Config.Route memory r)
    {
        r.srcChainId = src;
        r.dstChainId = dst;
        r.adapter = adapter;
        r.asset = "USDC";
        r.srcToken = MAINNET_USDC;
        r.dstToken = MAINNET_USDC;
    }

    function _deployments(address escrow, address ccip, address stargate, uint64 chainId)
        internal
        view
        returns (WireBridgeV2.ChainDeployments memory d)
    {
        d = WireBridgeV2.ChainDeployments(chainId, escrow, ccip, stargate, fund, governance, HOUR);
    }

    /// @notice Full path: destination batch (refuses nothing; sibling set before enableRelease) → dispatch batch
    ///      (refused while the destination is unwired, fine after) → dispatch through the REAL router → the
    ///      destination parks (delay 900s) → releases. Counters agree on both escrows.
    function testFork_wireInOrderAndCountersAgreeThroughRealRouter() public {
        WireBridgeV2.ChainDeployments memory mainnet =
            _deployments(address(sourceEscrow), address(sourceCcip), sourceStargate, MAINNET_CHAIN_ID);
        WireBridgeV2.ChainDeployments memory arbitrum =
            _deployments(address(destinationEscrow), address(destinationCcip), destinationStargate, ARBITRUM_CHAIN_ID);

        // ---- dispatch batch first is REFUSED: the destination is not wired on-chain yet ----
        WireBridgeV2.ChainDeployments[] memory remotesDestination = new WireBridgeV2.ChainDeployments[](1);
        remotesDestination[0] = arbitrum;
        vm.expectRevert();
        harness.dispatchBatch(_fundConfig(), mainnet, remotesDestination);

        // ---- destination batch, executed as governance ----
        WireBridgeV2.ChainDeployments[] memory remotesSource = new WireBridgeV2.ChainDeployments[](1);
        remotesSource[0] = mainnet;
        vm.chainId(ARBITRUM_CHAIN_ID);
        SafeTxBuilder.Transaction[] memory destination =
            harness.destinationBatch(_fundConfig(), arbitrum, remotesSource);
        _assertDestinationBatchOrder(destination);
        _execute(destination);

        // ---- dispatch batch for mainnet, executed as governance (the destination is now fully wired) ----
        vm.chainId(MAINNET_CHAIN_ID);
        SafeTxBuilder.Transaction[] memory dispatch = harness.dispatchBatch(_fundConfig(), mainnet, remotesDestination);
        _assertDispatchBatchOrder(dispatch);
        _execute(dispatch);

        // ---- the fund dispatches one CCIP transfer through the REAL router ----
        deal(MAINNET_USDC, fund, AMOUNT);
        deal(fund, 2 ether);
        vm.startPrank(fund);
        IERC20(MAINNET_USDC).approve(address(sourceEscrow), AMOUNT);
        vm.stopPrank();

        uint256 fundBefore = IERC20(MAINNET_USDC).balanceOf(fund);
        vm.recordLogs();
        uint64 dispatchedAt = uint64(block.timestamp);
        vm.prank(fund);
        sourceEscrow.dispatch{value: 1 ether}(CCIP_ID, ARBITRUM_CHAIN_ID, ASSET, AMOUNT);
        bytes32 invoiceHash = _dispatchedInvoiceHash();
        (bytes memory payload, uint256 credit) = _payload(invoiceHash, dispatchedAt);
        assertEq(IERC20(MAINNET_USDC).balanceOf(fund), fundBefore - AMOUNT, "escrow pulled the amount");

        // ---- the destination leg on the same fork: the (mock) router delivers, the adapter PARKS ----
        vm.chainId(ARBITRUM_CHAIN_ID);
        deal(MAINNET_USDC, address(destinationCcip), AMOUNT);
        vm.prank(address(destinationCcip.router()));
        destinationCcip.ccipReceive(_inbound(payload, AMOUNT));
        assertTrue(
            destinationCcip.parkedOf(invoiceHash).releasableAt == dispatchedAt + DELAY_ETHEREUM, "parks past the delay"
        );

        vm.warp(uint256(dispatchedAt + DELAY_ETHEREUM) + 1);
        destinationCcip.releaseParked(payload);

        bytes32 routeId = InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID);
        assertEq(IERC20(MAINNET_USDC).balanceOf(fund), fundBefore, "fund received the bridged amount");
        assertTrue(destinationCcip.parkedOf(invoiceHash).token == address(0), "parked record consumed");
        assertEq(sourceEscrow.sentTotal(routeId, ASSET), credit, "source booked the credit");
        assertEq(destinationEscrow.receivedTotal(routeId, ASSET), credit, "destination booked the credit");
        assertEq(
            sourceEscrow.sentTotal(routeId, ASSET),
            destinationEscrow.receivedTotal(routeId, ASSET),
            "counters agree on both escrows"
        );
        assertTrue(destinationEscrow.released(invoiceHash), "invoice marked released");
        assertFalse(sourceEscrow.released(invoiceHash), "source has no release bookkeeping");
    }

    function _dispatchedInvoiceHash() internal view returns (bytes32 invoiceHash) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(sourceEscrow) && logs[i].topics[0] == DISPATCHED_TOPIC) {
                invoiceHash = logs[i].topics[1];
            }
        }
        assertTrue(invoiceHash != bytes32(0), "InvoiceDispatched not found");
    }

    function _payload(bytes32 invoiceHash, uint64 dispatchedAt)
        internal
        view
        returns (bytes memory payload, uint256 credit)
    {
        InvoiceV2Lib.Invoice memory invoice = InvoiceV2Lib.Invoice({
            sourceChainId: MAINNET_CHAIN_ID,
            destinationChainId: ARBITRUM_CHAIN_ID,
            adapterId: CCIP_ID,
            fund: fund,
            asset: ASSET,
            nonce: sourceEscrow.nonce(),
            epoch: InvoiceV2Lib.epochOf(dispatchedAt, HOUR),
            credit: InvoiceV2Lib.toCanonical(AMOUNT, 6),
            dispatchedAt: dispatchedAt
        });
        payload = InvoiceV2Lib.encode(invoice);
        assertEq(keccak256(payload), invoiceHash, "rebuilt payload matches the escrow's invoice hash");
        credit = invoice.credit;
    }

    function _inbound(bytes memory payload, uint256 amount)
        internal
        view
        returns (Client.Any2EVMMessage memory message)
    {
        message.sourceChainSelector = ETHEREUM_SELECTOR;
        message.sender = abi.encode(address(sourceCcip));
        message.data = payload;
        message.destTokenAmounts = new Client.EVMTokenAmount[](1);
        message.destTokenAmounts[0] = Client.EVMTokenAmount({token: MAINNET_USDC, amount: amount});
    }

    //
    // Negative cases (each must fail if its rule is removed)
    //

    /// @notice The dispatch-enabling step refuses when the destination is not fully wired ON-CHAIN (live reads).
    function testFork_dispatchBatchRefusesWhenDestinationNotWired() public {
        WireBridgeV2.ChainDeployments[] memory remotesDestination = new WireBridgeV2.ChainDeployments[](1);
        remotesDestination[0] =
            _deployments(address(destinationEscrow), address(destinationCcip), destinationStargate, ARBITRUM_CHAIN_ID);
        vm.chainId(MAINNET_CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)",
                string(
                    abi.encodePacked(
                        "destination not wired: route/asset ",
                        vm.toString(InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID)),
                        " not registered with the expected token; execute the destination batch first"
                    )
                )
            )
        );
        harness.dispatchBatch(
            _fundConfig(),
            _deployments(address(sourceEscrow), address(sourceCcip), sourceStargate, MAINNET_CHAIN_ID),
            remotesDestination
        );
    }

    /// @notice A fund mismatch between chains is refused: the remote escrow's fund() must equal the config fund.
    function testFork_fundMismatchBetweenChainsRefused() public {
        BridgeEscrowV2 otherFundEscrow = new BridgeEscrowV2(makeAddr("otherFund"), governance, HOUR);
        WireBridgeV2.ChainDeployments[] memory remotesSource = new WireBridgeV2.ChainDeployments[](1);
        remotesSource[0] = _deployments(address(otherFundEscrow), address(sourceCcip), sourceStargate, MAINNET_CHAIN_ID);
        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)",
                string(
                    abi.encodePacked(
                        "source chain escrow fund() != config fund (a fund mismatch between chains",
                        " makes every release revert WrongFund, unfixably)"
                    )
                )
            )
        );
        harness.destinationBatch(
            _fundConfig(),
            _deployments(address(destinationEscrow), address(destinationCcip), destinationStargate, ARBITRUM_CHAIN_ID),
            remotesSource
        );
    }

    /// @notice `enableRelease` before the sibling batch reverts `SiblingNotSet` (escrow-enforced ordering).
    function testFork_enableReleaseBeforeSiblingRevertsSiblingNotSet() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationCcip));
        destinationEscrow.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, MAINNET_USDC);
        vm.expectRevert(
            abi.encodeWithSelector(
                BridgeEscrowV2.SiblingNotSet.selector,
                InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID)
            )
        );
        destinationEscrow.enableRelease(InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID));
        vm.stopPrank();
    }

    /// @notice Re-running the deploy is a no-op with the same addresses (and the same bindings).
    function testFork_redeployIsNoOpWithSameAddresses() public {
        BridgeV2Config.FundConfig memory fundCfg = _fundConfig();
        BridgeV2Config.ProtocolConfig memory proto =
            BridgeV2Config.readProtocolConfig(vm, MAINNET_CHAIN_ID, fundCfg.chains);
        DeployBridgeV2.Deployments memory again = deployScript.deploy(fundCfg, proto);
        assertEq(again.escrow, address(sourceEscrow), "same escrow");
        assertEq(again.ccipAdapter, address(sourceCcip), "same CCIP adapter");
        assertEq(again.stargateAdapter, sourceStargate, "same Stargate adapter");
        assertEq(sourceEscrow.fund(), fund, "escrow fund() still config fund");
        assertEq(sourceEscrow.governance(), governance, "escrow governance() still config governance");
        assertEq(sourceCcip.escrow(), address(sourceEscrow), "adapter still bound to the escrow");
    }

    //
    // Batch-content assertions (parse the batch, never snapshot JSON text)
    //

    function _execute(SafeTxBuilder.Transaction[] memory batch) public {
        for (uint256 i; i < batch.length; ++i) {
            vm.prank(governance);
            (bool ok, bytes memory reason) = batch[i].to.call{value: batch[i].value}(batch[i].data);
            require(ok, _failMsg(i, reason));
        }
    }

    function _failMsg(uint256 i, bytes memory reason) internal pure returns (string memory) {
        return string(abi.encodePacked("batch tx ", vm.toString(i), " failed: ", _revertMsg(reason)));
    }

    function _assertDestinationBatchOrder(SafeTxBuilder.Transaction[] memory batch) internal {
        // registerAdapter(CCIP), registerAdapter(Stargate), then per route ENDING here: registerRoute,
        // setTrustedSibling, enableRelease.
        assertEq(batch.length, 8, "destination batch shape");
        _assertRegisterAdapter(batch[0], address(destinationEscrow), CCIP_ID, address(destinationCcip));
        _assertRegisterAdapter(batch[1], address(destinationEscrow), STARGATE_ID, destinationStargate);
        for (uint256 i; i < 2; ++i) {
            uint256 base = 2 + 3 * i;
            BridgeV2Config.Route memory r = i == 0
                ? _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP")
                : _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "Stargate");
            address adapter = i == 0 ? address(destinationCcip) : destinationStargate;
            _assertRegisterRoute(batch[base], r, r.dstToken);
            _assertSetTrustedSibling(
                batch[base + 1],
                adapter,
                r.srcChainId,
                bytes32(uint256(uint160(i == 0 ? address(sourceCcip) : sourceStargate)))
            );
            _assertEnableRelease(
                batch[base + 2], InvoiceV2Lib.routeId(r.srcChainId, r.dstChainId, BridgeV2Config.adapterId(r.adapter))
            );
        }
    }

    function _assertDispatchBatchOrder(SafeTxBuilder.Transaction[] memory batch) internal {
        // registerAdapter(CCIP), registerAdapter(Stargate) on THIS escrow, then per route STARTING here:
        // setTrustedSibling, registerRoute, setDispatchEligible (eligibility LAST).
        assertEq(batch.length, 8, "dispatch batch shape");
        _assertRegisterAdapter(batch[0], address(sourceEscrow), CCIP_ID, address(sourceCcip));
        _assertRegisterAdapter(batch[1], address(sourceEscrow), STARGATE_ID, sourceStargate);
        for (uint256 i; i < 2; ++i) {
            uint256 base = 2 + 3 * i;
            BridgeV2Config.Route memory r = i == 0
                ? _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP")
                : _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "Stargate");
            address adapter = i == 0 ? address(sourceCcip) : sourceStargate;
            _assertSetTrustedSibling(
                batch[base],
                adapter,
                r.dstChainId,
                bytes32(uint256(uint160(i == 0 ? address(destinationCcip) : destinationStargate)))
            );
            _assertRegisterRoute(batch[base + 1], r, r.srcToken);
            _assertSetDispatchEligible(
                batch[base + 2], InvoiceV2Lib.routeId(r.srcChainId, r.dstChainId, BridgeV2Config.adapterId(r.adapter))
            );
        }
    }

    function _assertRegisterAdapter(SafeTxBuilder.Transaction memory t, address escrow, bytes32 id, address adapter)
        internal
        pure
    {
        assertEq(t.to, escrow, "registerAdapter target");
        assertEq(t.data, abi.encodeCall(IBridgeEscrowV2.registerAdapter, (id, adapter)), "registerAdapter calldata");
    }

    function _assertRegisterRoute(SafeTxBuilder.Transaction memory t, BridgeV2Config.Route memory r, address token)
        internal
        pure
    {
        assertEq(
            t.data,
            abi.encodeCall(
                IBridgeEscrowV2.registerRoute,
                (
                    r.srcChainId,
                    r.dstChainId,
                    BridgeV2Config.adapterId(r.adapter),
                    BridgeV2Config.assetId(r.asset),
                    token
                )
            ),
            "registerRoute calldata"
        );
    }

    function _assertSetTrustedSibling(
        SafeTxBuilder.Transaction memory t,
        address adapter,
        uint64 chainId,
        bytes32 sibling
    ) internal pure {
        assertEq(t.to, adapter, "setTrustedSibling target (the adapter, governance-only)");
        assertEq(
            t.data, abi.encodeWithSignature("setTrustedSibling(uint64,bytes32)", chainId, sibling), "sibling calldata"
        );
    }

    function _assertEnableRelease(SafeTxBuilder.Transaction memory t, bytes32 routeId) internal pure {
        assertEq(t.data, abi.encodeCall(IBridgeEscrowV2.enableRelease, (routeId)), "enableRelease calldata");
    }

    function _assertSetDispatchEligible(SafeTxBuilder.Transaction memory t, bytes32 routeId) internal pure {
        assertEq(
            t.data, abi.encodeCall(IBridgeEscrowV2.setDispatchEligible, (routeId, true)), "setDispatchEligible calldata"
        );
    }

    function _revertMsg(bytes memory data) internal pure returns (string memory) {
        if (data.length >= 68 && data[0] == 0x08 && data[1] == 0xc3 && data[2] == 0x79 && data[3] == 0xa0) {
            uint256 len = data.length - 68;
            bytes memory out = new bytes(len);
            for (uint256 i; i < len; ++i) out[i] = data[i + 68];
            return string(out);
        }
        return "custom revert";
    }
}

/// @dev The wire script with the fork-test seam: remote-chain reads switch `vm.chainId` on the SAME fork (the
///      BridgeTestBase pattern) instead of forking real RPCs.
contract WireHarness is WireBridgeV2 {
    function _enterChain(uint256 chainId) internal override {
        vm.chainId(chainId);
    }

    function _exitChain(uint256 homeChainId) internal override {
        vm.chainId(homeChainId);
    }
}

/// @dev Stand-in CCIP router for the simulated destination leg (see the test header): answers
///      `isChainSupported` like the real Arbitrum router would for its lanes; nothing else of it runs.
contract MockCcipRouter is IRouterClient {
    function isChainSupported(uint64) external pure returns (bool) {
        return true;
    }

    function getFee(uint64, Client.EVM2AnyMessage memory) external pure returns (uint256) {
        return 0;
    }

    function ccipSend(uint64, Client.EVM2AnyMessage memory) external payable returns (bytes32) {
        revert("mock router: ccipSend not used on the simulated leg");
    }

    function getSupportedTokens(uint64) external pure returns (address[] memory) {
        return new address[](0);
    }
}

/// @dev Stand-in Stargate pool for the simulated destination leg: the adapter constructor validates the pool's
///      token, endpoint, local eid and per-eid paths; the receive path keys on the pool address.
contract MockStargatePool {
    uint32 internal constant LOCAL_EID = 30_110; // the pool this stand-in represents lives on Arbitrum

    address public immutable token;
    address public immutable endpoint;

    constructor(address token_, address endpoint_) {
        token = token_;
        endpoint = endpoint_;
    }

    function localEid() external pure returns (uint32) {
        return LOCAL_EID;
    }

    /// @dev Non-zero for every eid the simulated adapter configures (the constructor skips the pool's own eid).
    function paths(uint32) external pure returns (uint64) {
        return 1;
    }
}
