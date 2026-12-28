// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {BridgeV2Config} from "../utils/BridgeV2Config.sol";
import {DeploySalts} from "./DeploySalts.sol";
import {BridgeEscrowV2} from "../../src/bridge/v2/BridgeEscrowV2.sol";
import {BridgeAdapterV2} from "../../src/bridge/v2/BridgeAdapterV2.sol";
import {IBridgeAdapterV2} from "../../src/bridge/v2/interfaces/IBridgeAdapterV2.sol";
import {CcipBridgeAdapterV2} from "../../src/bridge/v2/adapters/CcipBridgeAdapterV2.sol";
import {StargateBridgeAdapterV2} from "../../src/bridge/v2/adapters/StargateBridgeAdapterV2.sol";

/// @title DeployBridgeV2
/// @notice Deploys one fund's bridge v2 escrow and its CCIP and Stargate adapters on the current chain, through the
///         canonical CREATE2 deployer (ADR 0012 D7), asserting every predicted address and every constructor
///         binding before writing the deployment record the wiring script reads.
/// @dev Spec §9 rollout step 2 and the plan's task 7. No factory contract (the three creation codes exceed the
///      24,576-byte limit); each contract is deployed with salt = keccak256(abi.encode(name, version, fund,
///      block.chainid)) — the fund is part of the preimage, so two funds never share an address, and the chain
///      is part of it so one fund's two legs are distinct contracts even when rehearsed on one fork (the escrow
///      itself takes no chain-specific constructor argument); the per-chain constructor arguments make the
///      address predictable from (salt, initcode) before deployment.
///
///      Governance is constructor-immutable (the fund's Safe or timelock): the deploy is the ONLY permissionless
///      step. Every wiring step is a governance transaction — see script/manage/WireBridgeV2.s.sol and
///      script/deploy/BRIDGE_V2_RUNBOOK.md.
///
///      Idempotent: re-running with the same config deploys nothing (code already exists at every predicted
///      address) and re-asserts the live bindings against the config.
///
///      Run with: BRIDGE_V2_FUND=<name> forge script script/deploy/12_DeployBridgeV2.s.sol \
///                   --rpc-url <chain rpc> --broadcast [--account/--private-key ...]
///      Add PERSIST_DEPLOYMENTS=1 to write script/config/deployments/bridge-v2/<fund>/<chainId>.json (repo
///      convention, one record per fund so several funds can share a chain); the fund directory is created,
///      so a fresh checkout needs no setup.
contract DeployBridgeV2 is Script {
    using BridgeV2Config for *;

    /// @notice Canonical CREATE2 deployer (same on every chain): 0x4e59b44847b379578588920cA78FbF26c0B4956C.
    address internal constant CANONICAL_CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    string internal constant ESCROW_NAME = "BridgeEscrowV2";
    string internal constant CCIP_NAME = "CcipBridgeAdapterV2";
    string internal constant STARGATE_NAME = "StargateBridgeAdapterV2";

    /// @notice The deployed set for one fund on one chain; the wiring script's input.
    struct Deployments {
        address escrow;
        address ccipAdapter;
        address stargateAdapter;
    }

    function run() external {
        string memory fundName = vm.envString("BRIDGE_V2_FUND");
        BridgeV2Config.FundConfig memory fundCfg = BridgeV2Config.readFundConfig(vm, fundName);
        uint256 chainId = block.chainid;
        BridgeV2Config.ProtocolConfig memory proto = BridgeV2Config.readProtocolConfig(vm, chainId, fundCfg.chains);

        console2.log("\n=== Bridge v2 deploy (canonical CREATE2, per fund) ===");
        console2.log("Fund:", fundName);
        console2.log("Fund account:", fundCfg.fund);
        console2.log("Governance:", fundCfg.governance);
        console2.log("Chain id:", chainId);
        console2.log("Epoch length:", fundCfg.epochLength);

        vm.startBroadcast();
        Deployments memory d = deploy(fundCfg, proto);
        vm.stopBroadcast();

        persist(chainId, fundCfg, d);
        console2.log("\n=== Next steps ===");
        console2.log("1. Run this script on every other chain of the fund.");
        console2.log("2. Wire the routes with script/manage/WireBridgeV2.s.sol (Safe batches, in the runbook order).");
        console2.log("====================");
    }

    //
    // Deployment core (also driven directly by test/bridge/v2/fork/DeployWireBridgeV2.fork.t.sol)
    //

    /// @dev Runs on the current chain: deploys (or re-asserts) the escrow, then the CCIP and the Stargate adapter,
    ///      asserting each predicted address and each constructor binding. Callers wrap this in vm.startBroadcast.
    function deploy(BridgeV2Config.FundConfig memory fundCfg, BridgeV2Config.ProtocolConfig memory proto)
        public
        returns (Deployments memory d)
    {
        d.escrow = _create2Deploy(
            ESCROW_NAME,
            keccak256(abi.encode(ESCROW_NAME, DeploySalts.BRIDGE_V2_ESCROW, fundCfg.fund, block.chainid)),
            type(BridgeEscrowV2).creationCode,
            abi.encode(fundCfg.fund, fundCfg.governance, fundCfg.epochLength)
        );
        _assertEscrow(d.escrow, fundCfg);

        // The adapters' lane tables cover the fund's REMOTE chains only (see readProtocolConfig).
        uint64[] memory chains = proto.chainIds;
        // The escrow's salt and constructor arguments carry only (name, version, fund, chain) and
        // (fund, governance, epochLength), so an adapter-config change (router, selectors, delays, pools or the
        // adapter bytecode itself) moves the adapters but NOT the escrow they bind to — and `registerAdapter` is
        // write-once per id, so the new adapters could never be registered there. Refuse BEFORE deploying them;
        // a deliberate adapter change must bump `DeploySalts.BRIDGE_V2_ESCROW` for a fresh escrow set, re-deployed
        // on every chain (its registrations then start empty again).
        _refuseStrandedAdapters(d.escrow, fundCfg, proto, chains);
        // Selector/finality tables parallel to `chains`, straight from this chain's protocol config
        // (readProtocolConfig reverts if the file lacks a lane a fund chain needs).
        d.ccipAdapter = _create2Deploy(
            CCIP_NAME,
            keccak256(abi.encode(CCIP_NAME, DeploySalts.BRIDGE_V2_CCIP_ADAPTER, fundCfg.fund, block.chainid)),
            type(CcipBridgeAdapterV2).creationCode,
            abi.encode(d.escrow, proto.ccipRouter, chains, proto.ccipSelectors, proto.ccipDelays)
        );
        _assertAdapter(d.ccipAdapter, fundCfg, d.escrow, BridgeV2Config.adapterId("CCIP"));

        (address[] memory tokens, address[] memory pools, uint64[] memory eids, uint64[] memory sgDelays) =
            _stargateArgs(fundCfg, proto);
        d.stargateAdapter = _create2Deploy(
            STARGATE_NAME,
            keccak256(abi.encode(STARGATE_NAME, DeploySalts.BRIDGE_V2_STARGATE_ADAPTER, fundCfg.fund, block.chainid)),
            type(StargateBridgeAdapterV2).creationCode,
            abi.encode(d.escrow, proto.lzEndpoint, tokens, pools, chains, eids, sgDelays)
        );
        _assertAdapter(d.stargateAdapter, fundCfg, d.escrow, BridgeV2Config.adapterId("Stargate"));

        // CCTP (task 6): add the third immutable adapter HERE, same pattern — CREATE2 under
        // keccak256(abi.encode("<name>", <new DeploySalts constant>, fund, block.chainid))), escrow/fund/governance asserted, and
        // the deployment record (persisted JSON and the fork test) extended with it. Nothing else changes.
    }

    /// @dev The write-once guard described at the call site: for each adapter id this deploy is about to use,
    ///      refuse when the escrow already holds a DIFFERENT address there. A same-config re-run passes (the
    ///      registered address IS the predicted one, or the slot is still empty), so idempotence is unaffected.
    function _refuseStrandedAdapters(
        address escrow,
        BridgeV2Config.FundConfig memory fundCfg,
        BridgeV2Config.ProtocolConfig memory proto,
        uint64[] memory chains
    ) private view {
        _refuseStrandedAdapter(
            BridgeEscrowV2(escrow),
            BridgeV2Config.adapterId("CCIP"),
            computeCreate2Address(
                CANONICAL_CREATE2_DEPLOYER,
                keccak256(abi.encode(CCIP_NAME, DeploySalts.BRIDGE_V2_CCIP_ADAPTER, fundCfg.fund, block.chainid)),
                abi.encodePacked(
                    type(CcipBridgeAdapterV2).creationCode,
                    abi.encode(escrow, proto.ccipRouter, chains, proto.ccipSelectors, proto.ccipDelays)
                )
            ),
            "CCIP"
        );

        (address[] memory tokens, address[] memory pools, uint64[] memory eids, uint64[] memory sgDelays) =
            _stargateArgs(fundCfg, proto);
        _refuseStrandedAdapter(
            BridgeEscrowV2(escrow),
            BridgeV2Config.adapterId("Stargate"),
            computeCreate2Address(
                CANONICAL_CREATE2_DEPLOYER,
                keccak256(
                    abi.encode(STARGATE_NAME, DeploySalts.BRIDGE_V2_STARGATE_ADAPTER, fundCfg.fund, block.chainid)
                ),
                abi.encodePacked(
                        type(StargateBridgeAdapterV2).creationCode,
                        abi.encode(escrow, proto.lzEndpoint, tokens, pools, chains, eids, sgDelays)
                    )
            ),
            "Stargate"
        );
    }

    function _refuseStrandedAdapter(BridgeEscrowV2 escrow, bytes32 adapterId, address predicted, string memory name)
        private
        view
    {
        address registered = escrow.registeredAdapter(adapterId);
        if (registered == address(0) || registered == predicted) return;
        revert(
            string(
                abi.encodePacked(
                    "escrow ",
                    vm.toString(address(escrow)),
                    " already registered ",
                    name,
                    " adapter ",
                    vm.toString(adapterId),
                    " as ",
                    vm.toString(registered),
                    ", but this config deploys ",
                    vm.toString(predicted),
                    " (registration is write-once; the new adapter could never be registered): restore the",
                    " previous adapter config, or bump DeploySalts.BRIDGE_V2_ESCROW and re-deploy the fund's",
                    " escrow set on every chain"
                )
            )
        );
    }

    /// @dev CREATE2 through the canonical deployer with calldata = salt || initcode (Arachnid format); asserts the
    ///      resulting address equals the prediction. Idempotent: existing code at the predicted address is returned
    ///      unchanged (no re-deploy; the caller's assertions cover the binding).
    function _create2Deploy(string memory name, bytes32 salt, bytes memory creationCode, bytes memory ctorArgs)
        private
        returns (address deployed)
    {
        bytes memory initCode = abi.encodePacked(creationCode, ctorArgs);
        deployed = computeCreate2Address(CANONICAL_CREATE2_DEPLOYER, salt, initCode);
        if (deployed.code.length == 0) {
            (bool ok,) = CANONICAL_CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
            require(ok, string(abi.encodePacked(name, ": CREATE2 deploy failed")));
        }
        require(deployed.code.length > 0, string(abi.encodePacked(name, ": no code at predicted CREATE2 address")));
        console2.log(string(abi.encodePacked("[", name, "] at:")), deployed);
    }

    function computeCreate2Address(address deployer, bytes32 salt, bytes memory initCode)
        public
        pure
        returns (address)
    {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, keccak256(initCode))))));
    }

    //
    // Constructor arguments from config
    //

    function _stargateArgs(BridgeV2Config.FundConfig memory fundCfg, BridgeV2Config.ProtocolConfig memory proto)
        private
        view
        returns (address[] memory tokens, address[] memory pools, uint64[] memory eids, uint64[] memory delays)
    {
        // Pools for the DISTINCT local tokens the fund's Stargate routes touch on this chain.
        uint256 chainId = block.chainid;
        address[] memory distinct = new address[](fundCfg.routes.length);
        uint256 count;
        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            address local = r.srcChainId == chainId ? r.srcToken : (r.dstChainId == chainId ? r.dstToken : address(0));
            if (local == address(0) || !_isStargate(r.adapter)) continue;
            if (_contains(distinct, count, local)) continue;
            distinct[count++] = local;
        }
        tokens = new address[](count);
        pools = new address[](count);
        for (uint256 i; i < count; ++i) {
            address pool = proto.sgPoolFor(distinct[i]);
            require(
                pool != address(0),
                string(
                    abi.encodePacked(
                        "no Stargate pool configured for token ",
                        vm.toString(distinct[i]),
                        " on chain ",
                        vm.toString(chainId)
                    )
                )
            );
            tokens[i] = distinct[i];
            pools[i] = pool;
        }
        eids = new uint64[](proto.sgEids.length);
        for (uint256 i; i < proto.sgEids.length; ++i) {
            eids[i] = uint64(proto.sgEids[i]);
        }
        delays = proto.sgDelays;
    }

    //
    // Post-deploy assertions (also the idempotence re-assertions)
    //

    function _assertEscrow(address escrow, BridgeV2Config.FundConfig memory fundCfg) private view {
        BridgeEscrowV2 e = BridgeEscrowV2(escrow);
        require(e.fund() == fundCfg.fund, "escrow fund() != config fund");
        require(e.governance() == fundCfg.governance, "escrow governance() != config governance");
        require(e.epochLength() == fundCfg.epochLength, "escrow epochLength() != config epochLength");
    }

    function _assertAdapter(
        address adapter,
        BridgeV2Config.FundConfig memory fundCfg,
        address escrow,
        bytes32 adapterId
    ) private view {
        IBridgeAdapterV2 a = IBridgeAdapterV2(adapter);
        BridgeAdapterV2 base = BridgeAdapterV2(adapter); // governance/fund are the base's public immutables
        require(a.adapterId() == adapterId, "adapter adapterId() != expected");
        require(a.escrow() == escrow, "adapter escrow() != deployed escrow");
        require(base.fund() == fundCfg.fund, "adapter fund() != config fund");
        require(base.governance() == fundCfg.governance, "adapter governance() != config governance");
    }

    function _isStargate(string memory name) private pure returns (bool) {
        return keccak256(bytes(name)) == keccak256(bytes("Stargate"));
    }

    function _contains(address[] memory arr, uint256 len, address v) private pure returns (bool) {
        for (uint256 i; i < len; ++i) {
            if (arr[i] == v) return true;
        }
        return false;
    }

    //
    // Deployment record (the wiring script's input)
    //

    /// @dev Public for the fork test, which round-trips it through WireBridgeV2.readDeployments. Creates the
    ///      fund's record directory first: a fresh checkout ships no deployments/bridge-v2/<fund>/ directory.
    function persist(uint256 chainId, BridgeV2Config.FundConfig memory fundCfg, Deployments memory d) public {
        string memory path = BridgeV2Config.deploymentsPath(vm, fundCfg.name, chainId);
        string memory json = string(
            abi.encodePacked(
                '{"chainId":',
                vm.toString(chainId),
                ',"fund":"',
                vm.toString(fundCfg.fund),
                '","governance":"',
                vm.toString(fundCfg.governance),
                '","epochLength":',
                vm.toString(uint256(fundCfg.epochLength)),
                ',"escrow":"',
                vm.toString(d.escrow),
                '","adapters":{"CCIP":"',
                vm.toString(d.ccipAdapter),
                '","Stargate":"',
                vm.toString(d.stargateAdapter),
                '"}}'
            )
        );
        if (vm.envOr("PERSIST_DEPLOYMENTS", false)) {
            vm.createDir(BridgeV2Config.deploymentsDir(vm, fundCfg.name), true);
            vm.writeFile(path, json);
            console2.log("Deployment record written to:", path);
        } else {
            console2.log("Deployment record (NOT persisted; set PERSIST_DEPLOYMENTS=1 to write):");
            console2.log(json);
        }
    }
}
