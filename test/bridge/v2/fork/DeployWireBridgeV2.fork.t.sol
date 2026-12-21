// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {BridgeV2Config} from "script/utils/BridgeV2Config.sol";
import {SafeTxBuilder} from "script/utils/SafeTxBuilder.sol";
import {DeployBridgeV2} from "script/deploy/12_DeployBridgeV2.s.sol";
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

    function _remotes(WireBridgeV2.ChainDeployments memory d)
        internal
        pure
        returns (WireBridgeV2.ChainDeployments[] memory r)
    {
        r = new WireBridgeV2.ChainDeployments[](1);
        r[0] = d;
    }

    function _siblingOf(address adapter) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(adapter)));
    }

    function mainnetDeployments() internal view returns (WireBridgeV2.ChainDeployments memory) {
        return _deployments(address(sourceEscrow), address(sourceCcip), sourceStargate, MAINNET_CHAIN_ID);
    }

    function arbitrumDeployments() internal view returns (WireBridgeV2.ChainDeployments memory) {
        return
            _deployments(address(destinationEscrow), address(destinationCcip), destinationStargate, ARBITRUM_CHAIN_ID);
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
    /// @dev On a destination where the destination batch never executed, the escrow's write-once adapter slot is
    ///      the first live check to fail.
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
                        "destination not wired: escrow ",
                        vm.toString(address(destinationEscrow)),
                        " has adapter ",
                        vm.toString(CCIP_ID),
                        " registered as ",
                        vm.toString(address(0)),
                        ", not the recorded ",
                        vm.toString(address(destinationCcip)),
                        "; fix the deployment record or re-run the destination batch"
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

    /// @notice The recorded destination adapter must BE the one the destination escrow registered: a stale record
    ///      naming a second adapter bound to the same escrow (with the same trusted sibling) would otherwise pass
    ///      every other gate check and send this chain's deliveries to a contract whose releases the escrow
    ///      refuses forever (the write-once slot stays with the first adapter).
    function testFork_dispatchBatchRefusesStaleRecordedDestinationAdapter() public {
        // the destination leg fully wired, exactly as the destination batch leaves it
        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationCcip));
        destinationEscrow.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, MAINNET_USDC);
        destinationCcip.setTrustedSibling(MAINNET_CHAIN_ID, _siblingOf(address(sourceCcip)));
        destinationEscrow.enableRelease(InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID));
        vm.stopPrank();

        // a second CCIP adapter, deployed later and bound to the SAME escrow, with the same trusted sibling —
        // indistinguishable from the recorded one by every preflight the gate had before the registered-adapter
        // check
        uint64[] memory chains = new uint64[](1);
        chains[0] = MAINNET_CHAIN_ID;
        uint64[] memory selectors = new uint64[](1);
        selectors[0] = ETHEREUM_SELECTOR;
        uint64[] memory delays = new uint64[](1);
        delays[0] = DELAY_ETHEREUM;
        CcipBridgeAdapterV2 secondAdapter = new CcipBridgeAdapterV2(
            address(destinationEscrow), address(new MockCcipRouter()), chains, selectors, delays
        );
        vm.prank(governance);
        secondAdapter.setTrustedSibling(MAINNET_CHAIN_ID, _siblingOf(address(sourceCcip)));

        WireBridgeV2.ChainDeployments[] memory remotesDestination = new WireBridgeV2.ChainDeployments[](1);
        remotesDestination[0] =
            _deployments(address(destinationEscrow), address(secondAdapter), destinationStargate, ARBITRUM_CHAIN_ID);
        vm.chainId(MAINNET_CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)",
                string(
                    abi.encodePacked(
                        "destination not wired: escrow ",
                        vm.toString(address(destinationEscrow)),
                        " has adapter ",
                        vm.toString(CCIP_ID),
                        " registered as ",
                        vm.toString(address(destinationCcip)),
                        ", not the recorded ",
                        vm.toString(address(secondAdapter)),
                        "; fix the deployment record or re-run the destination batch"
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

    /// @notice Several assets on ONE route (the config schema's repeated (src, dst, adapter) entries): the
    ///      builders emit the route-level write-once calls ONCE, so the batches EXECUTE as governance instead
    ///      of reverting SiblingAlreadySet/ReleaseAlreadyEnabled at the duplicated calls (review finding 3).
    function testFork_twoAssetsOnOneRouteBatchesExecute() public {
        BridgeV2Config.FundConfig memory fundCfg = _fundConfig();
        // one CCIP route 1→42161, two assets on it (both ends key mainnet USDC on this single fork)
        fundCfg.routes = new BridgeV2Config.Route[](2);
        fundCfg.routes[0] = _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP");
        fundCfg.routes[1] = _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP");
        fundCfg.routes[1].asset = "USDC2";
        bytes32 routeId = InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID);

        // destination batch: registerAdapter, registerRoute(USDC), setTrustedSibling, enableRelease,
        // registerRoute(USDC2) — the second entry adds only its own registerRoute
        vm.chainId(ARBITRUM_CHAIN_ID);
        SafeTxBuilder.Transaction[] memory destination =
            harness.destinationBatch(fundCfg, arbitrumDeployments(), _remotes(mainnetDeployments()));
        assertEq(destination.length, 5, "destination batch shape (no duplicate route-level calls)");
        _assertRegisterAdapter(destination[0], address(destinationEscrow), CCIP_ID, address(destinationCcip));
        _assertRegisterRoute(destination[1], fundCfg.routes[0], fundCfg.routes[0].dstToken);
        _assertSetTrustedSibling(
            destination[2], address(destinationCcip), MAINNET_CHAIN_ID, _siblingOf(address(sourceCcip))
        );
        _assertEnableRelease(destination[3], routeId);
        _assertRegisterRoute(destination[4], fundCfg.routes[1], fundCfg.routes[1].dstToken);
        _execute(destination);

        // dispatch batch: registerAdapter, setTrustedSibling, registerRoute(USDC), setDispatchEligible,
        // registerRoute(USDC2)
        vm.chainId(MAINNET_CHAIN_ID);
        SafeTxBuilder.Transaction[] memory dispatch =
            harness.dispatchBatch(fundCfg, mainnetDeployments(), _remotes(arbitrumDeployments()));
        assertEq(dispatch.length, 5, "dispatch batch shape (no duplicate route-level calls)");
        _assertRegisterAdapter(dispatch[0], address(sourceEscrow), CCIP_ID, address(sourceCcip));
        _assertSetTrustedSibling(
            dispatch[1], address(sourceCcip), ARBITRUM_CHAIN_ID, _siblingOf(address(destinationCcip))
        );
        _assertRegisterRoute(dispatch[2], fundCfg.routes[0], fundCfg.routes[0].srcToken);
        _assertSetDispatchEligible(dispatch[3], routeId);
        _assertRegisterRoute(dispatch[4], fundCfg.routes[1], fundCfg.routes[1].srcToken);
        _execute(dispatch);

        // on-chain: one route, both assets registered on both ends, the route-level slots set exactly once
        assertTrue(destinationEscrow.isReleaseEnabled(routeId), "release enabled once per route");
        assertTrue(sourceEscrow.isDispatchEligible(routeId), "dispatch eligible once per route");
        assertEq(
            destinationEscrow.registeredToken(routeId, BridgeV2Config.assetId("USDC2")),
            MAINNET_USDC,
            "second asset registered on the destination"
        );
        assertEq(
            sourceEscrow.registeredToken(routeId, BridgeV2Config.assetId("USDC2")),
            MAINNET_USDC,
            "second asset registered on the source"
        );
        assertEq(
            destinationCcip.trustedSibling(MAINNET_CHAIN_ID),
            _siblingOf(address(sourceCcip)),
            "one trusted sibling on the destination adapter"
        );
        assertEq(
            sourceCcip.trustedSibling(ARBITRUM_CHAIN_ID),
            _siblingOf(address(destinationCcip)),
            "one trusted sibling on the source adapter"
        );
    }

    /// @notice Re-runs after execution emit NOTHING (skip-already-executed); a mutation that re-emits the
    ///      write-once calls unconditionally makes this test fail with a non-empty batch.
    function testFork_rerunAfterExecutionEmitsEmptyBatch() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        _execute(harness.destinationBatch(_fundConfig(), arbitrumDeployments(), _remotes(mainnetDeployments())));
        vm.chainId(MAINNET_CHAIN_ID);
        _execute(harness.dispatchBatch(_fundConfig(), mainnetDeployments(), _remotes(arbitrumDeployments())));

        vm.chainId(ARBITRUM_CHAIN_ID);
        assertEq(
            harness.destinationBatch(_fundConfig(), arbitrumDeployments(), _remotes(mainnetDeployments())).length,
            0,
            "destination re-run"
        );
        vm.chainId(MAINNET_CHAIN_ID);
        assertEq(
            harness.dispatchBatch(_fundConfig(), mainnetDeployments(), _remotes(arbitrumDeployments())).length,
            0,
            "dispatch re-run"
        );
    }

    /// @notice The dispatch gate's release clause: route + asset registered and the sibling set, but release
    ///      NOT enabled → refused. Removing the isReleaseEnabled clause makes this test fail (a batch builds).
    function testFork_dispatchRefusesWhenReleaseNotEnabled() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationCcip));
        destinationEscrow.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, MAINNET_USDC);
        destinationCcip.setTrustedSibling(MAINNET_CHAIN_ID, _siblingOf(address(sourceCcip)));
        vm.stopPrank();

        vm.chainId(MAINNET_CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)",
                string(
                    abi.encodePacked(
                        "destination not wired: release not enabled for route ",
                        vm.toString(InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID)),
                        "; execute the destination batch first"
                    )
                )
            )
        );
        harness.dispatchBatch(_fundConfig(), mainnetDeployments(), _remotes(arbitrumDeployments()));
    }

    /// @notice The dispatch gate's destination-sibling clause: release enabled, but the destination adapter's
    ///      trusted sibling for the source chain is NOT the source adapter → refused.
    function testFork_dispatchRefusesWhenDestinationSiblingNotSourceAdapter() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationCcip));
        destinationEscrow.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, MAINNET_USDC);
        // the wrong adapter as the accepted source: enableRelease accepts any non-zero sibling, the gate may not
        destinationCcip.setTrustedSibling(MAINNET_CHAIN_ID, _siblingOf(address(sourceStargate)));
        destinationEscrow.enableRelease(InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID));
        vm.stopPrank();

        vm.chainId(MAINNET_CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)",
                "destination not wired: destination adapter's sibling for the source chain is not the source adapter"
            )
        );
        harness.dispatchBatch(_fundConfig(), mainnetDeployments(), _remotes(arbitrumDeployments()));
    }

    /// @notice The governance preflight: an escrow whose governance() differs from the config is refused.
    function testFork_governanceMismatchBetweenChainsRefused() public {
        BridgeEscrowV2 otherGovernanceEscrow = new BridgeEscrowV2(fund, makeAddr("otherGovernance"), HOUR);
        WireBridgeV2.ChainDeployments memory badSelf =
            _deployments(address(otherGovernanceEscrow), address(sourceCcip), sourceStargate, MAINNET_CHAIN_ID);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "this chain escrow governance() != config governance"));
        harness.destinationBatch(_fundConfig(), badSelf, _remotes(arbitrumDeployments()));
    }

    /// @notice The epochLength preflight: an escrow whose epochLength() differs from the config is refused.
    function testFork_epochLengthMismatchBetweenChainsRefused() public {
        BridgeEscrowV2 otherEpochEscrow = new BridgeEscrowV2(fund, governance, HOUR + 1);
        WireBridgeV2.ChainDeployments memory badSelf =
            _deployments(address(otherEpochEscrow), address(sourceCcip), sourceStargate, MAINNET_CHAIN_ID);
        vm.expectRevert(
            abi.encodeWithSignature("Error(string)", "this chain escrow epochLength() != config epochLength")
        );
        harness.destinationBatch(_fundConfig(), badSelf, _remotes(arbitrumDeployments()));
    }

    /// @notice The token preflight, code clause: a route token without code is refused on its own chain.
    function testFork_tokenWithoutCodeRefused() public {
        BridgeV2Config.FundConfig memory fundCfg = _fundConfig();
        fundCfg.routes = new BridgeV2Config.Route[](1);
        BridgeV2Config.Route memory r = _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP");
        r.srcToken = makeAddr("tokenWithoutCode");
        fundCfg.routes[0] = r;

        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "source token token has no code"));
        harness.destinationBatch(fundCfg, arbitrumDeployments(), _remotes(mainnetDeployments()));
    }

    /// @notice The token preflight, decimals clause: code without a readable decimals() is refused.
    function testFork_tokenWithoutDecimalsRefused() public {
        BridgeV2Config.FundConfig memory fundCfg = _fundConfig();
        fundCfg.routes = new BridgeV2Config.Route[](1);
        BridgeV2Config.Route memory r = _route(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, "CCIP");
        r.dstToken = makeAddr("tokenWithoutDecimals");
        vm.etch(r.dstToken, hex"00"); // code, but decimals() returns nothing
        fundCfg.routes[0] = r;

        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "destination token token decimals() failed"));
        harness.destinationBatch(fundCfg, arbitrumDeployments(), _remotes(mainnetDeployments()));
    }

    /// @notice Write-once refusal (adapter): a slot registered to a DIFFERENT address is never re-pointed.
    function testFork_destinationBatchRefusesAdapterRegisteredToDifferentAddress() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        // a second, valid CCIP adapter bound to the same escrow (its constructor validates against the mock router)
        uint64[] memory chains = new uint64[](1);
        chains[0] = MAINNET_CHAIN_ID;
        uint64[] memory selectors = new uint64[](1);
        selectors[0] = ETHEREUM_SELECTOR;
        uint64[] memory delays = new uint64[](1);
        delays[0] = DELAY_ETHEREUM;
        CcipBridgeAdapterV2 otherCcip = new CcipBridgeAdapterV2(
            address(destinationEscrow), address(destinationCcip.router()), chains, selectors, delays
        );
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(otherCcip));
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)", "adapter already registered to a different address (write-once; cannot fix)"
            )
        );
        harness.destinationBatch(_fundConfig(), arbitrumDeployments(), _remotes(mainnetDeployments()));
    }

    /// @notice Write-once refusal (route/asset token): a slot registered to a DIFFERENT token is never moved.
    function testFork_destinationBatchRefusesRouteAssetRegisteredToDifferentToken() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        address weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // real code on the mainnet fork, != USDC
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationCcip));
        destinationEscrow.registerRoute(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID, ASSET, weth);
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)", "route/asset already registered to a different token (write-once; cannot fix)"
            )
        );
        harness.destinationBatch(_fundConfig(), arbitrumDeployments(), _remotes(mainnetDeployments()));
    }

    /// @notice Write-once refusal (sibling): a slot set to a DIFFERENT adapter is never re-pointed.
    function testFork_destinationBatchRefusesSiblingSetToDifferentAdapter() public {
        vm.chainId(ARBITRUM_CHAIN_ID);
        vm.startPrank(governance);
        destinationEscrow.registerAdapter(CCIP_ID, address(destinationCcip));
        destinationCcip.setTrustedSibling(MAINNET_CHAIN_ID, _siblingOf(address(sourceStargate)));
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSignature(
                "Error(string)", "trusted sibling already set to a different adapter (write-once; cannot fix)"
            )
        );
        harness.destinationBatch(_fundConfig(), arbitrumDeployments(), _remotes(mainnetDeployments()));
    }

    /// @notice The review's P1, pinned by location: the source token is asserted on the source chain's fork.
    ///      Two forks of the same RPC simulate the two chains; mainnet USDC (the route's source token) is
    ///      etched AWAY on the home ("Arbitrum") fork and the Arbitrum USDC address etched IN with a
    ///      decimals(), so a check on the wrong chain reverts 'source token token has no code'.
    function testFork_sourceTokenCheckedOnItsOwnChain() public {
        uint256 homeFork = vm.activeFork();
        address arbUsdc = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
        vm.etch(MAINNET_USDC, hex""); // no code on the home chain
        vm.etch(arbUsdc, hex"600660005260206000f3"); // decimals() = 6 on the home chain
        vm.chainId(ARBITRUM_CHAIN_ID);

        // the source leg: a second fork of the same RPC, where mainnet USDC is real
        uint256 sourceFork = createForkWithCadence(getAlchemyUrl("eth-mainnet"));
        vm.selectFork(sourceFork);
        BridgeEscrowV2 remoteEscrow = new BridgeEscrowV2(fund, governance, HOUR);
        uint64[] memory remoteChains = new uint64[](1);
        remoteChains[0] = ARBITRUM_CHAIN_ID;
        uint64[] memory remoteSelectors = new uint64[](1);
        remoteSelectors[0] = ARBITRUM_SELECTOR;
        uint64[] memory remoteDelays = new uint64[](1);
        remoteDelays[0] = DELAY_ARBITRUM;
        CcipBridgeAdapterV2 remoteCcip = new CcipBridgeAdapterV2(
            address(remoteEscrow), MAINNET_CCIP_ROUTER, remoteChains, remoteSelectors, remoteDelays
        );

        vm.selectFork(homeFork);
        vm.chainId(ARBITRUM_CHAIN_ID);

        BridgeV2Config.FundConfig memory fundCfg;
        fundCfg.name = "test";
        fundCfg.fund = fund;
        fundCfg.governance = governance;
        fundCfg.epochLength = HOUR;
        fundCfg.chains = new uint64[](2);
        fundCfg.chains[0] = MAINNET_CHAIN_ID;
        fundCfg.chains[1] = ARBITRUM_CHAIN_ID;
        fundCfg.routes = new BridgeV2Config.Route[](1);
        fundCfg.routes[0] = BridgeV2Config.Route({
            srcChainId: MAINNET_CHAIN_ID,
            dstChainId: ARBITRUM_CHAIN_ID,
            adapter: "CCIP",
            asset: "USDC",
            srcToken: MAINNET_USDC, // code only on the source fork
            dstToken: arbUsdc // code only on the home fork
        });

        WireBridgeV2.ChainDeployments memory home =
            _deployments(address(destinationEscrow), address(destinationCcip), destinationStargate, ARBITRUM_CHAIN_ID);
        WireBridgeV2.ChainDeployments[] memory remotes = new WireBridgeV2.ChainDeployments[](1);
        remotes[0] = WireBridgeV2.ChainDeployments(
            uint64(MAINNET_CHAIN_ID), address(remoteEscrow), address(remoteCcip), address(0), fund, governance, HOUR
        );

        ForkSwitchingHarness forkHarness = new ForkSwitchingHarness(homeFork, sourceFork, MAINNET_CHAIN_ID);
        SafeTxBuilder.Transaction[] memory batch = forkHarness.destinationBatch(fundCfg, home, remotes);
        assertEq(batch.length, 4, "destination batch for the single route");
        _assertRegisterAdapter(batch[0], address(destinationEscrow), CCIP_ID, address(destinationCcip));
        _assertRegisterRoute(batch[1], fundCfg.routes[0], arbUsdc);
        _assertSetTrustedSibling(batch[2], address(destinationCcip), MAINNET_CHAIN_ID, _siblingOf(address(remoteCcip)));
        _assertEnableRelease(batch[3], InvoiceV2Lib.routeId(MAINNET_CHAIN_ID, ARBITRUM_CHAIN_ID, CCIP_ID));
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
            for (uint256 i; i < len; ++i) {
                out[i] = data[i + 68];
            }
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

/// @dev A REAL two-fork seam: remote-chain reads select a different fork of the same RPC instead of only
///      switching chainId. Code is fork state, not per-chainId state, so this is the only seam under which a
///      token can have code on one simulated chain and none on the other — it pins WHERE the preflights read.
contract ForkSwitchingHarness is WireBridgeV2 {
    uint256 internal immutable homeFork;
    uint256 internal immutable remoteFork;
    uint256 internal immutable remoteChainId;

    constructor(uint256 homeFork_, uint256 remoteFork_, uint64 remoteChainId_) {
        homeFork = homeFork_;
        remoteFork = remoteFork_;
        remoteChainId = remoteChainId_;
    }

    function _enterChain(uint256 chainId) internal override {
        vm.selectFork(chainId == remoteChainId ? remoteFork : homeFork);
        vm.chainId(chainId);
    }

    function _exitChain(uint256 homeChainId) internal override {
        vm.selectFork(homeFork);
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

/// @dev Not a fork test: parse assertions over the SHIPPED chain config files and the sample fund. The fork
///      test's simulated Arbitrum leg is hand-built with mocks, so these are the only tests pinning the real
///      files' contents (review finding 6: they must fail when a parse or a file value drifts).
contract BridgeV2ConfigFilesTest is Test {
    uint64 internal constant ETHEREUM_SELECTOR = 5009297550715157269;
    uint64 internal constant ARBITRUM_SELECTOR = 4949039107694359620;
    uint64 internal constant BASE_SELECTOR = 1_597_152_548_966_019_8786;
    address internal constant MAINNET_CCIP_ROUTER = 0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D;
    address internal constant ARBITRUM_CCIP_ROUTER = 0x141fa059441E0ca23ce184B6A78bafD2A517DdE8;
    address internal constant BASE_CCIP_ROUTER = 0x881e3A65B4d4a04dD529061dd0071cf975F58bCD;
    address internal constant LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    address internal constant MAINNET_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant ARBITRUM_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant ARBITRUM_SG_POOL = 0xe8CDF27AcD73a434D661C84887215F7598e7d0d3;
    address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_SG_POOL = 0x27a16dc786820B16E5c9028b75B99F6f604b5d26;

    function _allChains() internal pure returns (uint64[] memory chains) {
        chains = new uint64[](3);
        chains[0] = 1;
        chains[1] = 42_161;
        chains[2] = 8_453;
    }

    /// @notice The shipped Arbitrum file parses: remote-only lanes (Ethereum, Base) with the right selectors,
    ///      delays and eids, and the native-USDC Stargate pool.
    function test_readProtocolConfigArbitrum() public {
        BridgeV2Config.ProtocolConfig memory cfg = BridgeV2Config.readProtocolConfig(vm, 42_161, _allChains());
        assertEq(cfg.ccipRouter, ARBITRUM_CCIP_ROUTER, "CCIP router");
        assertEq(cfg.lzEndpoint, LZ_ENDPOINT, "LayerZero endpoint");
        assertEq(cfg.chainIds.length, 2, "the current chain's lane is excluded");
        assertEq(cfg.chainIds[0], 1, "remote chain 1");
        assertEq(cfg.chainIds[1], 8_453, "remote chain 8453");
        assertEq(cfg.ccipSelectors[0], ETHEREUM_SELECTOR, "Ethereum selector");
        assertEq(cfg.ccipSelectors[1], BASE_SELECTOR, "Base selector");
        assertEq(cfg.ccipDelays[0], 900, "Ethereum finality delay");
        assertEq(cfg.ccipDelays[1], 1800, "Base finality delay");
        assertEq(cfg.sgEids[0], 30_101, "Ethereum eid");
        assertEq(cfg.sgEids[1], 30_184, "Base eid");
        assertEq(cfg.sgDelays[0], 900, "Stargate Ethereum delay");
        assertEq(cfg.sgDelays[1], 1800, "Stargate Base delay");
        assertEq(cfg.sgTokens.length, 1, "one Stargate pool");
        assertEq(cfg.sgTokens[0], ARBITRUM_USDC, "the pool's token is Circle's native USDC");
        assertEq(cfg.sgPools[0], ARBITRUM_SG_POOL, "the pool address");
    }

    /// @notice The shipped Base file parses the same way.
    function test_readProtocolConfigBase() public {
        BridgeV2Config.ProtocolConfig memory cfg = BridgeV2Config.readProtocolConfig(vm, 8_453, _allChains());
        assertEq(cfg.ccipRouter, BASE_CCIP_ROUTER, "CCIP router");
        assertEq(cfg.lzEndpoint, LZ_ENDPOINT, "LayerZero endpoint");
        assertEq(cfg.chainIds.length, 2, "the current chain's lane is excluded");
        assertEq(cfg.chainIds[0], 1, "remote chain 1");
        assertEq(cfg.chainIds[1], 42_161, "remote chain 42161");
        assertEq(cfg.ccipSelectors[0], ETHEREUM_SELECTOR, "Ethereum selector");
        assertEq(cfg.ccipSelectors[1], ARBITRUM_SELECTOR, "Arbitrum selector");
        assertEq(cfg.ccipDelays[0], 900, "Ethereum finality delay");
        assertEq(cfg.ccipDelays[1], 1800, "Arbitrum finality delay");
        assertEq(cfg.sgEids[0], 30_101, "Ethereum eid");
        assertEq(cfg.sgEids[1], 30_110, "Arbitrum eid");
        assertEq(cfg.sgDelays[0], 900, "Stargate Ethereum delay");
        assertEq(cfg.sgDelays[1], 1800, "Stargate Arbitrum delay");
        assertEq(cfg.sgTokens.length, 1, "one Stargate pool");
        assertEq(cfg.sgTokens[0], BASE_USDC, "the pool's token is Circle's native USDC");
        assertEq(cfg.sgPools[0], BASE_SG_POOL, "the pool address");
    }

    /// @notice The shipped sample fund parses and validates: chains sorted+unique, eight well-formed routes,
    ///      and every mirrored route pair keys the same route id (R8: both ends spell the asset identically).
    function test_readFundConfigSample() public {
        BridgeV2Config.FundConfig memory cfg = BridgeV2Config.readFundConfig(vm, "sample");
        assertEq(cfg.name, "sample", "name");
        assertEq(cfg.fund, 0x000000000000000000000000000000000000F00D, "fund");
        assertEq(cfg.governance, 0x000000000000000000000000000000000000bEEF, "governance");
        assertEq(cfg.epochLength, 3_600, "epochLength");
        assertEq(cfg.chains.length, 3, "chains");
        assertEq(cfg.chains[0], 1, "chain 1");
        assertEq(cfg.chains[1], 8_453, "chain 8453 (sorted ascending)");
        assertEq(cfg.chains[2], 42_161, "chain 42161 (sorted ascending)");
        assertEq(cfg.routes.length, 8, "routes");

        assertEq(cfg.routes[0].srcChainId, 1, "route 0 src");
        assertEq(cfg.routes[0].dstChainId, 42_161, "route 0 dst");
        assertEq(cfg.routes[0].adapter, "CCIP", "route 0 adapter");
        assertEq(cfg.routes[0].asset, "USDC", "route 0 asset");
        assertEq(cfg.routes[0].srcToken, MAINNET_USDC, "route 0 srcToken");
        assertEq(cfg.routes[0].dstToken, ARBITRUM_USDC, "route 0 dstToken");
        assertEq(cfg.routes[2].dstChainId, 8_453, "route 2 dst");
        assertEq(cfg.routes[2].dstToken, BASE_USDC, "route 2 dstToken");
        assertEq(cfg.routes[4].adapter, "Stargate", "route 4 adapter");
        assertEq(cfg.routes[4].dstToken, ARBITRUM_USDC, "route 4 dstToken");

        assertEq(
            BridgeV2Config.routeId(cfg.routes[0]),
            InvoiceV2Lib.routeId(1, 42_161, keccak256(bytes("CCIP/v2"))),
            "route 0 id"
        );
        assertEq(
            BridgeV2Config.routeId(cfg.routes[1]),
            InvoiceV2Lib.routeId(42_161, 1, keccak256(bytes("CCIP/v2"))),
            "the mirrored route is its own direction"
        );
        assertEq(BridgeV2Config.assetId(cfg.routes[0].asset), BridgeV2Config.assetId(cfg.routes[1].asset), "same asset");
    }
}

/// @dev Not a fork test: the deployment-record I/O round trip. DeployBridgeV2.persist creates the fund's record
///      directory (a fresh checkout ships none — review finding 5) and the per-fund path keeps two funds'
///      records on ONE chain apart (review finding 4).
contract BridgeV2DeployRecordTest is Test {
    function test_persistRoundTripTwoFundsOneChain() public {
        DeployBridgeV2 deployer = new DeployBridgeV2();

        BridgeV2Config.FundConfig memory alpha;
        alpha.name = "persist-test-alpha";
        alpha.fund = makeAddr("alpha fund");
        alpha.governance = makeAddr("alpha governance");
        alpha.epochLength = 3_600;
        BridgeV2Config.FundConfig memory beta;
        beta.name = "persist-test-beta";
        beta.fund = makeAddr("beta fund");
        beta.governance = makeAddr("beta governance");
        beta.epochLength = 1_800;

        DeployBridgeV2.Deployments memory da =
            DeployBridgeV2.Deployments(makeAddr("alpha escrow"), makeAddr("alpha ccip"), makeAddr("alpha stargate"));
        DeployBridgeV2.Deployments memory db =
            DeployBridgeV2.Deployments(makeAddr("beta escrow"), makeAddr("beta ccip"), makeAddr("beta stargate"));

        vm.setEnv("PERSIST_DEPLOYMENTS", "true");
        deployer.persist(1, alpha, da);
        deployer.persist(1, beta, db); // the SAME chain: the per-fund path keeps both records alive
        vm.setEnv("PERSIST_DEPLOYMENTS", "false");

        WireBridgeV2 wire = new WireBridgeV2();
        WireBridgeV2.ChainDeployments memory ra = wire.readDeployments(vm, alpha.name, 1);
        WireBridgeV2.ChainDeployments memory rb = wire.readDeployments(vm, beta.name, 1);
        assertEq(ra.chainId, 1, "alpha chain id");
        assertEq(ra.escrow, da.escrow, "alpha escrow survives beta's persist");
        assertEq(ra.ccipAdapter, da.ccipAdapter, "alpha CCIP adapter survives");
        assertEq(ra.stargateAdapter, da.stargateAdapter, "alpha Stargate adapter survives");
        assertEq(ra.fund, alpha.fund, "alpha fund");
        assertEq(ra.governance, alpha.governance, "alpha governance");
        assertEq(ra.epochLength, alpha.epochLength, "alpha epochLength");
        assertEq(rb.chainId, 1, "beta chain id");
        assertEq(rb.escrow, db.escrow, "beta escrow");
        assertEq(rb.ccipAdapter, db.ccipAdapter, "beta CCIP adapter");
        assertEq(rb.stargateAdapter, db.stargateAdapter, "beta Stargate adapter");
        assertEq(rb.fund, beta.fund, "beta fund");
        assertEq(rb.governance, beta.governance, "beta governance");
        assertEq(rb.epochLength, beta.epochLength, "beta epochLength");
        assertFalse(
            keccak256(abi.encode(ra)) == keccak256(abi.encode(rb)), "the two funds' records are distinct records"
        );

        // cleanup: the test wrote into the repo tree under unique fund names — remove the two record dirs again
        vm.removeDir(string.concat(vm.projectRoot(), "/script/config/deployments/bridge-v2/", alpha.name), true);
        vm.removeDir(string.concat(vm.projectRoot(), "/script/config/deployments/bridge-v2/", beta.name), true);
    }
}
