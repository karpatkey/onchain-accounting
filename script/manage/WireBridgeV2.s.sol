// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Script} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {console2} from "forge-std/console2.sol";
import {BridgeV2Config} from "../utils/BridgeV2Config.sol";
import {SafeTxBuilder} from "../utils/SafeTxBuilder.sol";
import {IBridgeEscrowV2} from "../../src/bridge/v2/interfaces/IBridgeEscrowV2.sol";
import {BridgeEscrowV2} from "../../src/bridge/v2/BridgeEscrowV2.sol";
import {IBridgeAdapterV2} from "../../src/bridge/v2/interfaces/IBridgeAdapterV2.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @dev The only Safe member the wiring output depends on: the batch is generated FOR a Safe, so the configured
///      governance must answer this (a timelock or EOA cannot sign the batch, and `onlyGovernance` would refuse
///      its executor's direct calls anyway).
interface ISafe {
    function getThreshold() external view returns (uint256);
}

/// @title WireBridgeV2
/// @notice Emits the fund governance's Safe transaction batches that wire one fund's bridge v2 routes, in the
///         spec §9 rollout order, with live preflight assertions — the script refuses (reverts, writing nothing)
///         if any fails.
/// @dev Governance is constructor-immutable on the escrow and adapters, so EVERY wiring step is a transaction of
///      the fund's governance Safe on the chain it runs on; this script broadcasts nothing — it writes one Safe
///      batch for the Safe UI. The output is Safe-only: the escrow's `onlyGovernance` checks the configured
///      governance address itself, so a timelock governance could not execute these direct calls through its
///      Safe either, and a timelock cannot sign a Safe batch — `run()` refuses any governance that does not
///      answer a Safe's `getThreshold()` (a timelock must schedule the wiring calls through its own proposal
///      flow instead).
///
///      Phases (BRIDGE_V2_PHASE, default "destination"), in execution order:
///        1. "destination" — for every fund route ENDING on the current chain (spec §9 per route):
///             a. escrow.registerAdapter — once per adapter the routes use;
///             b. escrow.registerRoute(route, asset, destination token)  (write-once, R8) — once per asset;
///             c. destination adapter.setTrustedSibling(source chain → source adapter) (write-once, R4) —
///                once per (src, dst, adapter) route: several assets on one route share the route's slots;
///             d. escrow.enableRelease(route)                            (write-once, R9) — once per route.
///        2. "dispatch" — for every fund route STARTING on the current chain, a SEPARATE batch that must only be
///           executed after that route's destination batch has executed on-chain:
///             a. source adapter.setTrustedSibling(destination chain → destination adapter) — the send target,
///                once per route;
///             b. escrow.registerRoute(route, asset, source token) — once per asset;
///             c. escrow.setDispatchEligible(route, true) — LAST (R9), once per route.
///
///      Preflight assertions (read live, not from config; remote chains through forks): both escrows' fund()
///      equal the config fund; both escrows' governance()/epochLength() equal the config; each route's two
///      tokens have code and readable decimals(), each checked ON ITS OWN CHAIN (a token address has code on
///      one chain only); each sibling equals the remote adapter's recorded deployed address, re-checked
///      live (adapterId + escrow binding); and for a dispatch batch the destination is already FULLY wired
///      on-chain (route and asset registered with the expected token, release enabled, destination sibling set).
///
///      Re-runs skip steps the chain already executed (write-once calls are never re-emitted) and refuse on any
///      mismatch that write-once storage cannot correct.
///
///      DRY RUN (BRIDGE_V2_DRY_RUN=1): generates batches from the deployment RECORDS alone, before anything is
///      executed on-chain — a fresh `forge script` sandbox cannot see another invocation's deployments, and the
///      remote chains' escrows exist nowhere to fork until they are really deployed. Every preflight that would
///      read live state is replaced by the record's values and SKIPPED where the record carries none (token
///      code/decimals, the dispatch gate), with a loud log per phase. Production runs MUST NOT set this: the
///      live preflights (including the dispatch gate) are what make the generated batches safe to sign.
///
///      Remote reads fork through RPCs resolved from `script/config/chains/<chainId>.json` (the `$ALCHEMY`
///      entries need `ALCHEMY_API_KEY` in the environment). Home chain Base (or another OP-stack chain): run
///      with `--network ethereum` — Foundry refuses cross-family forks from a `base` EVM ('cannot create a
///      `ethereum` fork with an EVM instantiated for `base`'), while an `ethereum` EVM forks Base fine, and
///      every Base route reads an Ethereum or Arbitrum end.
///
///      Run with: BRIDGE_V2_FUND=<name> [BRIDGE_V2_PHASE=destination|dispatch] [BRIDGE_V2_DRY_RUN=1] \
///                  forge script script/manage/WireBridgeV2.s.sol --fork-url <chain rpc>
///      (add `--network ethereum` when the home chain is Base — see above).
contract WireBridgeV2 is Script {
    using BridgeV2Config for *;
    using stdJson for string;

    string internal constant PHASE_DESTINATION = "destination";
    string internal constant PHASE_DISPATCH = "dispatch";

    /// @notice Deployed addresses for one fund on one chain (from
    ///         script/config/deployments/bridge-v2/<fundName>/<chainId>.json); the fund/governance/epochLength
    ///         copies are what the DRY RUN preflights assert against.
    struct ChainDeployments {
        uint64 chainId;
        address escrow;
        address ccipAdapter;
        address stargateAdapter;
        address fund;
        address governance;
        uint64 epochLength;
    }

    /// @dev Set by run() (BRIDGE_V2_DRY_RUN=1); the fork test leaves it false and exercises the live preflights.
    bool internal dryRun;

    function run() external {
        string memory fundName = vm.envString("BRIDGE_V2_FUND");
        BridgeV2Config.FundConfig memory fundCfg = BridgeV2Config.readFundConfig(vm, fundName);
        string memory phase = vm.envOr("BRIDGE_V2_PHASE", string(PHASE_DESTINATION));
        bool destinationPhase = _eq(phase, PHASE_DESTINATION);
        require(destinationPhase || _eq(phase, PHASE_DISPATCH), "BRIDGE_V2_PHASE must be destination|dispatch");
        dryRun = vm.envOr("BRIDGE_V2_DRY_RUN", false);
        _requireSafeGovernance(fundCfg.governance);

        uint256 chainId = block.chainid; // run per chain: --fork-url (or --rpc-url) of that chain
        if (!dryRun) {
            // The batch is built against THIS chain's live state; remote chains are read through forks. Forking
            // the home chain gives every remote read below a fork to restore to (vm.activeFork needs one active).
            vm.selectFork(vm.createSelectFork(BridgeV2Config.rpcFor(vm, chainId)));
        }

        ChainDeployments memory self = readDeployments(vm, fundName, chainId);
        ChainDeployments[] memory remotes = _readRemoteDeployments(fundCfg, chainId, destinationPhase);

        console2.log("\n=== Bridge v2 wiring batch ===");
        console2.log("Fund:", fundName);
        console2.log("Chain id:", chainId);
        console2.log("Phase:", phase);
        console2.log("Governance (signs the batch):", fundCfg.governance);
        if (dryRun) {
            console2.log("DRY RUN: preflights read deployment records, NOT live chain state.");
            console2.log("DRY RUN: production runs must not set BRIDGE_V2_DRY_RUN (live preflights gate the batches).");
        }

        SafeTxBuilder.Transaction[] memory txs =
            destinationPhase ? destinationBatch(fundCfg, self, remotes) : dispatchBatch(fundCfg, self, remotes);
        if (txs.length == 0) {
            console2.log("Nothing to do for this phase: every route of this fund is already wired on-chain.");
            return;
        }

        string memory filename =
            string(abi.encodePacked(vm.toString(chainId), "-", fundName, "-bridge-v2-", phase, ".json"));
        SafeTxBuilder.writeSafeTx(
            vm,
            chainId,
            filename,
            string(abi.encodePacked("Bridge v2 wire (", fundName, ", ", phase, ")")),
            destinationPhase
                ? "Bridge v2 destination-side wiring: register adapters, routes and asset tokens, set the trusted sibling, enable release"
                : "Bridge v2 dispatch-side wiring: set the trusted sibling, register the route, enable dispatch (only AFTER the destination batch executed)",
            fundCfg.governance,
            txs
        );
        console2.log("Execute this batch as the governance Safe AFTER its prerequisites (see BRIDGE_V2_RUNBOOK.md).");
    }

    //
    // Deployment-record input
    //

    /// @dev Public: the fork test round-trips it against DeployBridgeV2.persist (deployment-record I/O).
    function readDeployments(Vm vm, string memory fundName, uint256 chainId)
        public
        view
        returns (ChainDeployments memory d)
    {
        // forge-lint: disable-next-line(unsafe-cheatcode)
        string memory json = vm.readFile(BridgeV2Config.deploymentsPath(vm, fundName, chainId));
        d.chainId = uint64(chainId);
        d.escrow = json.readAddress(".escrow");
        d.ccipAdapter = json.readAddress(".adapters.CCIP");
        d.stargateAdapter = json.readAddress(".adapters.Stargate");
        d.fund = json.readAddress(".fund");
        d.governance = json.readAddress(".governance");
        d.epochLength = uint64(json.readUint(".epochLength"));
        require(d.escrow != address(0), "deployment record: no escrow (run 12_DeployBridgeV2 first)");
    }

    function _readRemoteDeployments(BridgeV2Config.FundConfig memory fundCfg, uint256 chainId, bool destinationPhase)
        private
        view
        returns (ChainDeployments[] memory remotes)
    {
        uint64[] memory wanted = new uint64[](fundCfg.routes.length);
        uint256 n;
        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            uint64 remote = destinationPhase ? r.srcChainId : r.dstChainId;
            if (uint256(remote) == chainId || _contains(wanted, n, remote)) continue;
            wanted[n++] = remote;
        }
        remotes = new ChainDeployments[](n);
        for (uint256 i; i < n; ++i) {
            remotes[i] = readDeployments(vm, fundCfg.name, uint256(wanted[i]));
        }
    }

    //
    // Batch cores (also driven directly by test/bridge/v2/fork/DeployWireBridgeV2.fork.t.sol)
    //

    /// @dev Builds the destination-side batch for `self.chainId`. `remotes` holds the
    ///      SOURCE chains' deployments of the routes in the batch. Any preflight failure reverts the call, so a
    ///      failed run persists nothing.
    function destinationBatch(
        BridgeV2Config.FundConfig memory fundCfg,
        ChainDeployments memory self,
        ChainDeployments[] memory remotes
    ) public returns (SafeTxBuilder.Transaction[] memory) {
        uint256 chainId = uint256(self.chainId); // the home chain comes from the deployments record, not ambient state
        _assertEscrowMatchesConfig(self, fundCfg, "this chain");

        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            if (r.dstChainId != chainId) continue;
            ChainDeployments memory remote = _remoteFor(remotes, r.srcChainId);
            address remoteAdapter = _adapterFor(remote, r.adapter);
            if (!dryRun) {
                _enterChain(r.srcChainId);
                // the source token exists on the source chain only — asserted through its fork, not at home
                _requireTokenReal(r.srcToken, "source token");
                _assertEscrowMatchesConfig(remote, fundCfg, "source chain");
                _assertAdapterLive(remoteAdapter, remote.escrow, BridgeV2Config.adapterId(r.adapter), "source adapter");
                _exitChain(chainId);
            } else {
                require(remoteAdapter != address(0), "source adapter missing from the deployment record");
            }
            if (!dryRun) _requireTokenReal(r.dstToken, "destination token");
        }
        return _buildDestinationTx(fundCfg, self, remotes, chainId);
    }

    /// @dev Builds the source-side dispatch batch. THE ordering rule (spec §9 rollout step 2): every route here
    ///      is refused unless its destination is already FULLY wired ON-CHAIN — read live, not from config.
    function dispatchBatch(
        BridgeV2Config.FundConfig memory fundCfg,
        ChainDeployments memory self,
        ChainDeployments[] memory remotes
    ) public returns (SafeTxBuilder.Transaction[] memory) {
        uint256 chainId = uint256(self.chainId); // the home chain comes from the deployments record, not ambient state
        _assertEscrowMatchesConfig(self, fundCfg, "this chain");

        if (dryRun) {
            console2.log("DRY RUN: the dispatch gate (destination fully wired on-chain) is NOT verified here;");
            console2.log("DRY RUN: production runs verify it live and refuse otherwise.");
        }
        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            if (r.srcChainId != chainId) continue;
            bytes32 routeId = BridgeV2Config.routeId(r);
            ChainDeployments memory remote = _remoteFor(remotes, r.dstChainId);
            address remoteAdapter = _adapterFor(remote, r.adapter);
            if (!dryRun) {
                _enterChain(r.dstChainId);
                _assertEscrowMatchesConfig(remote, fundCfg, "destination chain");
                _requireTokenReal(r.dstToken, "destination token");
                _requireDestinationWired(remote, remoteAdapter, _adapterFor(self, r.adapter), routeId, r);
                _exitChain(chainId);
            } else {
                require(remoteAdapter != address(0), "destination adapter missing from the deployment record");
            }
            if (!dryRun) _requireTokenReal(r.srcToken, "source token");
        }
        return _buildDispatchTx(fundCfg, self, remotes, chainId);
    }

    //
    // Batch assembly (grouped by step, in fund-config route order within each step)
    //

    function _buildDestinationTx(
        BridgeV2Config.FundConfig memory fundCfg,
        ChainDeployments memory self,
        ChainDeployments[] memory remotes,
        uint256 chainId
    ) private view returns (SafeTxBuilder.Transaction[] memory out) {
        _Builder memory b = _Builder(new SafeTxBuilder.Transaction[](4 * fundCfg.routes.length), 0);

        // Step a: escrow.registerAdapter, once per DISTINCT adapter the routes ending here use.
        _adapterRegistrationTxs(b, fundCfg, self, chainId, true);

        // Steps b–d, per route entry: registerRoute per asset, the route-level slots (sibling, release) once
        // per (src, dst, adapter) route — the config expresses several assets on one route as repeated entries.
        bytes32[] memory seenRoutes = new bytes32[](fundCfg.routes.length);
        uint256 nSeen;
        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            if (r.dstChainId != chainId) continue;
            nSeen = _destinationRouteTxs(b, self, remotes, r, seenRoutes, nSeen);
        }
        return _take(b);
    }

    function _buildDispatchTx(
        BridgeV2Config.FundConfig memory fundCfg,
        ChainDeployments memory self,
        ChainDeployments[] memory remotes,
        uint256 chainId
    ) private view returns (SafeTxBuilder.Transaction[] memory out) {
        _Builder memory b = _Builder(new SafeTxBuilder.Transaction[](4 * fundCfg.routes.length), 0);

        // Step a0: escrow.registerAdapter on THIS escrow — the routes' registerRoute below needs it, and the
        // destination batch could only register the destination escrow's set.
        _adapterRegistrationTxs(b, fundCfg, self, chainId, false);

        bytes32[] memory seenRoutes = new bytes32[](fundCfg.routes.length);
        uint256 nSeen;
        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            if (r.srcChainId != chainId) continue;
            nSeen = _dispatchRouteTxs(b, self, remotes, r, seenRoutes, nSeen);
        }
        return _take(b);
    }

    /// @dev Step a in both builders: escrow.registerAdapter for each DISTINCT adapter the routes on this side
    ///      use, plus the write-once refusal when a slot is already registered to a different address. Appends
    ///      to `b` (a memory reference, so mutations persist at the call site).
    /// @param destinationSide true for the destination batch (routes ENDING on `chainId`), false for dispatch.
    function _adapterRegistrationTxs(
        _Builder memory b,
        BridgeV2Config.FundConfig memory fundCfg,
        ChainDeployments memory self,
        uint256 chainId,
        bool destinationSide
    ) private view {
        bytes32[] memory ids = new bytes32[](fundCfg.routes.length);
        address[] memory adapters = new address[](fundCfg.routes.length);
        uint256 nAdapters;
        for (uint256 i; i < fundCfg.routes.length; ++i) {
            BridgeV2Config.Route memory r = fundCfg.routes[i];
            if ((destinationSide ? r.dstChainId : r.srcChainId) != chainId) continue;
            bytes32 id = BridgeV2Config.adapterId(r.adapter);
            address adapter = _adapterFor(self, r.adapter);
            if (_containsBytes32(ids, nAdapters, id)) continue;
            address registered = dryRun ? address(0) : BridgeEscrowV2(self.escrow).registeredAdapter(id);
            if (registered == address(0)) {
                ids[nAdapters] = id;
                adapters[nAdapters++] = adapter;
            } else if (registered != adapter) {
                revert("adapter already registered to a different address (write-once; cannot fix)");
            }
        }
        for (uint256 i; i < nAdapters; ++i) {
            b.txs[b.n++] = SafeTxBuilder.call(
                self.escrow, 0, abi.encodeCall(IBridgeEscrowV2.registerAdapter, (ids[i], adapters[i]))
            );
        }
    }

    /// @dev Steps b–d for ONE route entry ending on the home chain: registerRoute per asset, then — once per
    ///      (src, dst, adapter) route, tracked in `seenRoutes` — the write-once sibling and release.
    /// @return the updated count of tracked routes (nSeen when this route was already handled).
    function _destinationRouteTxs(
        _Builder memory b,
        ChainDeployments memory self,
        ChainDeployments[] memory remotes,
        BridgeV2Config.Route memory r,
        bytes32[] memory seenRoutes,
        uint256 nSeen
    ) private view returns (uint256) {
        bytes32 routeId = BridgeV2Config.routeId(r);
        bytes32 asset = BridgeV2Config.assetId(r.asset);
        address adapter = _adapterFor(self, r.adapter);

        // b. destination registerRoute (write-once, per asset on the route)
        address registeredToken = dryRun ? address(0) : IBridgeEscrowV2(self.escrow).registeredToken(routeId, asset);
        if (registeredToken == address(0)) {
            b.txs[b.n++] = SafeTxBuilder.call(
                self.escrow,
                0,
                abi.encodeCall(
                    IBridgeEscrowV2.registerRoute,
                    (r.srcChainId, r.dstChainId, BridgeV2Config.adapterId(r.adapter), asset, r.dstToken)
                )
            );
        } else if (registeredToken != r.dstToken) {
            revert("route/asset already registered to a different token (write-once; cannot fix)");
        }
        if (_containsBytes32(seenRoutes, nSeen, routeId)) return nSeen; // c./d. already emitted for this route
        seenRoutes[nSeen] = routeId;
        bytes32 sibling = _sibling(_adapterFor(_remoteFor(remotes, r.srcChainId), r.adapter));

        // c. the destination adapter's accepted source (write-once; also what enableRelease demands)
        bytes32 currentSibling = dryRun ? bytes32(0) : IBridgeAdapterV2(adapter).trustedSibling(r.srcChainId);
        if (currentSibling == bytes32(0)) {
            b.txs[b.n++] = SafeTxBuilder.call(
                adapter, 0, abi.encodeWithSignature("setTrustedSibling(uint64,bytes32)", r.srcChainId, sibling)
            );
        } else if (currentSibling != sibling) {
            revert("trusted sibling already set to a different adapter (write-once; cannot fix)");
        }
        // d. release eligibility (write-once, R9; a route-level slot)
        if (dryRun || !IBridgeEscrowV2(self.escrow).isReleaseEnabled(routeId)) {
            b.txs[b.n++] = SafeTxBuilder.call(self.escrow, 0, abi.encodeCall(IBridgeEscrowV2.enableRelease, (routeId)));
        }
        return nSeen + 1;
    }

    /// @dev Steps a–c for ONE route entry starting on the home chain: the write-once sibling (a) and the
    ///      dispatch eligibility (c, LAST) once per (src, dst, adapter) route, registerRoute (b) per asset.
    /// @return the updated count of tracked routes (nSeen when this route was already handled).
    function _dispatchRouteTxs(
        _Builder memory b,
        ChainDeployments memory self,
        ChainDeployments[] memory remotes,
        BridgeV2Config.Route memory r,
        bytes32[] memory seenRoutes,
        uint256 nSeen
    ) private view returns (uint256) {
        bytes32 routeId = BridgeV2Config.routeId(r);
        bytes32 asset = BridgeV2Config.assetId(r.asset);
        address adapter = _adapterFor(self, r.adapter);

        bool firstForRoute = !_containsBytes32(seenRoutes, nSeen, routeId);
        if (firstForRoute) {
            seenRoutes[nSeen] = routeId;
            bytes32 sibling = _sibling(_adapterFor(_remoteFor(remotes, r.dstChainId), r.adapter));
            // a. the source adapter's send target (write-once, once per route)
            bytes32 currentSibling = dryRun ? bytes32(0) : IBridgeAdapterV2(adapter).trustedSibling(r.dstChainId);
            if (currentSibling == bytes32(0)) {
                b.txs[b.n++] = SafeTxBuilder.call(
                    adapter, 0, abi.encodeWithSignature("setTrustedSibling(uint64,bytes32)", r.dstChainId, sibling)
                );
            } else if (currentSibling != sibling) {
                revert("trusted sibling already set to a different adapter (write-once; cannot fix)");
            }
        }
        // b. the source end registers the same (route, asset) with its own token (write-once, per asset)
        address registeredToken = dryRun ? address(0) : IBridgeEscrowV2(self.escrow).registeredToken(routeId, asset);
        if (registeredToken == address(0)) {
            b.txs[b.n++] = SafeTxBuilder.call(
                self.escrow,
                0,
                abi.encodeCall(
                    IBridgeEscrowV2.registerRoute,
                    (r.srcChainId, r.dstChainId, BridgeV2Config.adapterId(r.adapter), asset, r.srcToken)
                )
            );
        } else if (registeredToken != r.srcToken) {
            revert("route/asset already registered to a different token (write-once; cannot fix)");
        }
        if (firstForRoute) {
            // c. dispatch eligibility, LAST (R9; a route-level slot, once per route)
            if (dryRun || !IBridgeEscrowV2(self.escrow).isDispatchEligible(routeId)) {
                b.txs[b.n++] = SafeTxBuilder.call(
                    self.escrow, 0, abi.encodeCall(IBridgeEscrowV2.setDispatchEligible, (routeId, true))
                );
            }
            return nSeen + 1;
        }
        return nSeen;
    }

    struct _Builder {
        SafeTxBuilder.Transaction[] txs;
        uint256 n;
    }

    function _take(_Builder memory b) private pure returns (SafeTxBuilder.Transaction[] memory out) {
        out = new SafeTxBuilder.Transaction[](b.n);
        for (uint256 i; i < b.n; ++i) {
            out[i] = b.txs[i];
        }
    }

    //
    // Live preflights
    //

    /// @dev The batch this script writes is a Safe Transaction Service file whose signer/executor is the
    ///      configured governance itself. A timelock cannot sign a Safe batch, and its controlling Safe cannot
    ///      execute these direct calls either — the escrow and adapters check `msg.sender == governance`, which
    ///      would be the timelock, not the Safe. Refuse everything but a real Safe up front: probe the only
    ///      member every Safe (>= 0.0.1) exposes and no timelock or EOA does.
    function _requireSafeGovernance(address governance) private view {
        (bool ok, bytes memory ret) = governance.staticcall(abi.encodeCall(ISafe.getThreshold, ()));
        require(
            ok && ret.length >= 32 && abi.decode(ret, (uint256)) >= 1,
            "governance must be the fund's Safe: WireBridgeV2 emits Safe batches (a timelock governance must"
            " schedule the wiring calls through its own proposal flow; an EOA governance cannot sign a batch)"
        );
    }

    function _assertEscrowMatchesConfig(
        ChainDeployments memory d,
        BridgeV2Config.FundConfig memory fundCfg,
        string memory side
    ) private view {
        address fund_;
        address governance_;
        uint64 epochLength_;
        if (dryRun) {
            fund_ = d.fund;
            governance_ = d.governance;
            epochLength_ = d.epochLength;
        } else {
            require(d.escrow.code.length > 0, "escrow has no code");
            IBridgeEscrowV2 e = IBridgeEscrowV2(d.escrow);
            fund_ = e.fund();
            governance_ = e.governance();
            epochLength_ = e.epochLength();
        }
        if (fund_ != fundCfg.fund) {
            revert(
                string(
                    abi.encodePacked(
                        side,
                        " escrow fund() != config fund (a fund mismatch between chains",
                        " makes every release revert WrongFund, unfixably)"
                    )
                )
            );
        }
        if (governance_ != fundCfg.governance) {
            revert(string(abi.encodePacked(side, " escrow governance() != config governance")));
        }
        if (epochLength_ != fundCfg.epochLength) {
            revert(string(abi.encodePacked(side, " escrow epochLength() != config epochLength")));
        }
    }

    /// @dev The recorded remote adapter address must BE a live v2 adapter bound to that chain's escrow.
    function _assertAdapterLive(address adapter, address remoteEscrow, bytes32 adapterId, string memory side)
        private
        view
    {
        require(adapter.code.length > 0, string(abi.encodePacked(side, " has no code")));
        if (IBridgeAdapterV2(adapter).adapterId() != adapterId) {
            revert(string(abi.encodePacked(side, " adapterId() != config adapter")));
        }
        if (IBridgeAdapterV2(adapter).escrow() != remoteEscrow) {
            revert(string(abi.encodePacked(side, " adapter escrow() != that chain's deployed escrow")));
        }
    }

    function _requireTokenReal(address token, string memory side) private view {
        require(token.code.length > 0, string(abi.encodePacked(side, " token has no code")));
        (bool ok, bytes memory data) = token.staticcall(abi.encodeCall(IERC20Metadata.decimals, ()));
        require(ok && data.length >= 32, string(abi.encodePacked(side, " token decimals() failed")));
    }

    /// @dev THE dispatch-gate rule: the destination must already be fully wired ON-CHAIN (live reads, not config).
    function _requireDestinationWired(
        ChainDeployments memory remote,
        address remoteAdapter,
        address sourceAdapter,
        bytes32 routeId,
        BridgeV2Config.Route memory r
    ) private view {
        IBridgeEscrowV2 dst = IBridgeEscrowV2(remote.escrow);
        bytes32 asset = BridgeV2Config.assetId(r.asset);
        // The recorded destination adapter must BE the one the destination escrow registered: the deliveries this
        // batch's routes send only release back to the escrow's registered adapter, so a stale record naming a
        // second deployed adapter (same escrow binding, same sibling after a manual set) would pass every check
        // below and permanently send to a contract whose releases the escrow refuses.
        bytes32 adapterId = BridgeV2Config.adapterId(r.adapter);
        if (dst.registeredAdapter(adapterId) != remoteAdapter) {
            revert(
                string(
                    abi.encodePacked(
                        "destination not wired: escrow ",
                        vm.toString(remote.escrow),
                        " has adapter ",
                        vm.toString(adapterId),
                        " registered as ",
                        vm.toString(dst.registeredAdapter(adapterId)),
                        ", not the recorded ",
                        vm.toString(remoteAdapter),
                        "; fix the deployment record or re-run the destination batch"
                    )
                )
            );
        }
        if (dst.registeredToken(routeId, asset) != r.dstToken) {
            revert(
                string(
                    abi.encodePacked(
                        "destination not wired: route/asset ",
                        vm.toString(routeId),
                        " not registered with the expected token; execute the destination batch first"
                    )
                )
            );
        }
        if (!dst.isReleaseEnabled(routeId)) {
            revert(
                string(
                    abi.encodePacked(
                        "destination not wired: release not enabled for route ",
                        vm.toString(routeId),
                        "; execute the destination batch first"
                    )
                )
            );
        }
        if (IBridgeAdapterV2(remoteAdapter).trustedSibling(r.srcChainId) != _sibling(sourceAdapter)) {
            // live-checked so a drifted deployment record cannot pass the gate
            revert(
                "destination not wired: destination adapter's sibling for the source chain is not the source adapter"
            );
        }
    }

    //
    // Cross-chain context (forks in production; overridden to chainId switches in the fork test)
    //

    uint256 private _savedFork;

    function _enterChain(uint256 chainId) internal virtual {
        _savedFork = vm.activeFork();
        vm.selectFork(vm.createSelectFork(BridgeV2Config.rpcFor(vm, chainId)));
    }

    function _exitChain(uint256 homeChainId) internal virtual {
        vm.selectFork(_savedFork);
    }

    //
    // Small helpers
    //

    function _adapterFor(ChainDeployments memory d, string memory adapter) private pure returns (address) {
        if (_eq(adapter, "CCIP")) return d.ccipAdapter;
        if (_eq(adapter, "Stargate")) return d.stargateAdapter;
        revert(string(abi.encodePacked("unknown adapter in deployments: ", adapter)));
    }

    function _sibling(address adapter) private pure returns (bytes32) {
        return bytes32(uint256(uint160(adapter)));
    }

    function _remoteFor(ChainDeployments[] memory remotes, uint64 chainId)
        private
        pure
        returns (ChainDeployments memory)
    {
        for (uint256 i; i < remotes.length; ++i) {
            if (remotes[i].chainId == chainId) return remotes[i];
        }
        revert(
            string(
                abi.encodePacked(
                    "no deployment record for chain ",
                    vm.toString(uint256(chainId)),
                    " (run 12_DeployBridgeV2 there first)"
                )
            )
        );
    }

    function _contains(uint64[] memory arr, uint256 len, uint64 v) private pure returns (bool) {
        for (uint256 i; i < len; ++i) {
            if (arr[i] == v) return true;
        }
        return false;
    }

    /// @dev Shared by the adapter dedup and the per-route write-once dedup (both key on bytes32 ids).
    function _containsBytes32(bytes32[] memory arr, uint256 len, bytes32 v) private pure returns (bool) {
        for (uint256 i; i < len; ++i) {
            if (arr[i] == v) return true;
        }
        return false;
    }

    function _eq(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
