// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Vm} from "forge-std/Vm.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {ConfigReader} from "./ConfigReader.sol";
import {InvoiceV2Lib} from "../../src/bridge/v2/InvoiceV2Lib.sol";
import {console2} from "forge-std/console2.sol";

/// @title BridgeV2Config
/// @notice Shared configuration types and JSON readers for the bridge v2 deploy and wiring scripts.
/// @dev Files (under `script/config/bridge-v2/`):
///      - `<chainId>.json`        — protocol constants per chain: CCIP router + chain selectors + finality
///        delays, LayerZero endpoint, Stargate pools + endpoint ids + finality delays. Sources per value in the
///        README next to the files.
///      - `funds/<name>.json`     — per-fund config: fund, governance, epochLength, enabled chains and routes.
///      - deployments are written to `script/config/deployments/bridge-v2/<fundName>/<chainId>.json` by
///        12_DeployBridgeV2 (repo convention: gated on PERSIST_DEPLOYMENTS=1) and read by WireBridgeV2; the
///        fund component scopes the record so several funds can share a chain without overwriting each other.
///
///      Parsing note: every repeated entry (routes, lanes, pools) is read FIELD BY FIELD with stdJson; the count
///      is found by reading index `i`'s ELEMENT until that read reverts — an entry that exists but carries a
///      missing or wrong-typed required field is rejected (`_countEntries`), never silently treated as the end
///      of the array. `vm.parseJson`'s whole-array decode into a struct array was measured (test spike,
///      2026-12-17) to misplace dynamic fields, so it is not used here.
library BridgeV2Config {
    using stdJson for string;

    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice One bridged route of a fund: (source chain, destination chain, adapter), the economic asset and the
    ///         LOCAL token on each end. Both ends register the same (route, asset) mapping; the asset id both
    ///         counters key on is `assetId(asset)`.
    struct Route {
        uint64 srcChainId;
        uint64 dstChainId;
        string adapter; // "CCIP" | "Stargate" (CCTP lands with task 6) — resolved by `adapterId`
        string asset; // economic symbol, e.g. "USDC"; both ends must spell it identically
        address srcToken;
        address dstToken;
    }

    /// @notice A fund: one escrow per chain, all with `governance` as their (immutable) governance.
    struct FundConfig {
        string name;
        address fund; // the fund account; the same address on every chain (spec §9 prerequisite)
        address governance; // the fund's Safe or timelock — every wiring step is its transaction
        uint64 epochLength; // decided: 1 hour
        uint64[] chains; // the chains this fund bridges between; ascending, no duplicates
        Route[] routes;
    }

    /// @notice Protocol constants a chain's adapters are constructed with. All arrays are parallel to `chainIds`
    ///         (the fund's enabled chains, as seen from this chain's file) — the deploy script fills them per
    ///         fund chain and reverts if the file lacks a lane the fund needs.
    struct ProtocolConfig {
        address ccipRouter;
        address lzEndpoint;
        uint64[] chainIds;
        uint64[] ccipSelectors; // CCIP chain selector per chain id
        uint64[] ccipDelays; // CCIP finality delay (seconds) per SOURCE chain id
        uint32[] sgEids; // LayerZero endpoint id per chain id
        uint64[] sgDelays; // Stargate finality delay (seconds) per SOURCE chain id (> 0)
        address[] sgTokens; // Stargate local tokens with a configured pool on this chain
        address[] sgPools; // parallel to `sgTokens`
    }

    // -------------------------------------------------------------------------
    // Paths
    // -------------------------------------------------------------------------

    function protocolPath(Vm vm, uint256 chainId) internal view returns (string memory) {
        return string(abi.encodePacked(vm.projectRoot(), "/script/config/bridge-v2/", vm.toString(chainId), ".json"));
    }

    function fundPath(Vm vm, string memory name) internal view returns (string memory) {
        return string(abi.encodePacked(vm.projectRoot(), "/script/config/bridge-v2/funds/", name, ".json"));
    }

    /// @notice Directory of one fund's bridge v2 deployment records (12_DeployBridgeV2 creates it on persist).
    function deploymentsDir(Vm vm, string memory fundName) internal view returns (string memory) {
        return string(abi.encodePacked(vm.projectRoot(), "/script/config/deployments/bridge-v2/", fundName));
    }

    /// @notice One fund's deployment record on `chainId`.
    function deploymentsPath(Vm vm, string memory fundName, uint256 chainId) internal view returns (string memory) {
        return string(abi.encodePacked(deploymentsDir(vm, fundName), "/", vm.toString(chainId), ".json"));
    }

    /// @notice The resolved RPC of `chainId` (from `script/config/chains/<chainId>.json`), for remote forks.
    function rpcFor(Vm vm, uint256 chainId) internal view returns (string memory) {
        return ConfigReader.readChainConfig(vm, chainId).rpc;
    }

    // -------------------------------------------------------------------------
    // Readers
    // -------------------------------------------------------------------------

    /// @notice Reads `script/config/bridge-v2/funds/<name>.json`.
    function readFundConfig(Vm vm, string memory name) internal view returns (FundConfig memory cfg) {
        // forge-lint: disable-next-line(unsafe-cheatcode)
        string memory json = vm.readFile(fundPath(vm, name));
        cfg.name = name;
        cfg.fund = json.readAddress(".fund");
        cfg.governance = json.readAddress(".governance");
        cfg.epochLength = _toUint64(json.readUint(".epochLength"));
        // Built as standalone locals and assigned to `cfg` last: a via_ir build reads a struct-embedded dynamic
        // array back corrupted while the struct is still being assembled (measured 2026-12-17), so every
        // validation runs on the locals.
        uint64[] memory chains = new uint64[](_countEntries(json, ".chains", "", false));
        for (uint256 i; i < chains.length; ++i) {
            chains[i] = _toUint64(json.readUint(string(abi.encodePacked(".chains[", vm.toString(i), "]"))));
        }
        _requireSortedUniqueChains(chains);

        uint256 count = _countEntries(json, ".routes", "srcChainId", false);
        require(count > 0, string(abi.encodePacked("fund ", name, ": no routes")));
        Route[] memory routes = new Route[](count);
        for (uint256 i; i < count; ++i) {
            string memory base = _routeBase(i);
            routes[i].srcChainId = _toUint64(json.readUint(string(abi.encodePacked(base, "srcChainId"))));
            routes[i].dstChainId = _toUint64(json.readUint(string(abi.encodePacked(base, "dstChainId"))));
            routes[i].adapter = json.readString(string(abi.encodePacked(base, "adapter")));
            routes[i].asset = json.readString(string(abi.encodePacked(base, "asset")));
            routes[i].srcToken = json.readAddress(string(abi.encodePacked(base, "srcToken")));
            routes[i].dstToken = json.readAddress(string(abi.encodePacked(base, "dstToken")));
        }
        _validate(name, cfg.fund, cfg.governance, cfg.epochLength, chains, routes);
        cfg.chains = chains;
        cfg.routes = routes;
    }

    /// @notice Reads `script/config/bridge-v2/<chainId>.json` into parallel arrays over the REMOTE chains of
    ///         `chains` (the current chain itself is excluded: an adapter only ever sends to or receives from
    ///         other chains, and the constructors validate each lane against the live protocol).
    function readProtocolConfig(Vm vm, uint256 chainId, uint64[] memory chains)
        internal
        view
        returns (ProtocolConfig memory cfg)
    {
        // forge-lint: disable-next-line(unsafe-cheatcode)
        string memory json = vm.readFile(protocolPath(vm, chainId));

        cfg.ccipRouter = json.readAddress(".ccip.router");
        cfg.lzEndpoint = json.readAddress(".stargate.endpoint");

        uint256 n;
        for (uint256 i; i < chains.length; ++i) {
            if (uint256(chains[i]) == chainId) continue;
            ++n;
        }
        cfg.chainIds = new uint64[](n);
        cfg.ccipSelectors = new uint64[](n);
        cfg.ccipDelays = new uint64[](n);
        cfg.sgEids = new uint32[](n);
        cfg.sgDelays = new uint64[](n);
        uint256 j;
        for (uint256 i; i < chains.length; ++i) {
            if (uint256(chains[i]) == chainId) continue;
            string memory key = vm.toString(uint256(chains[i]));
            (cfg.ccipSelectors[j], cfg.ccipDelays[j]) = _ccipLane(vm, json, key, chainId);
            (cfg.sgEids[j], cfg.sgDelays[j]) = _sgLane(vm, json, key, chainId);
            cfg.chainIds[j] = chains[i];
            ++j;
        }

        uint256 poolCount = _countEntries(json, ".stargate.pools", "token", true);
        cfg.sgTokens = new address[](poolCount);
        cfg.sgPools = new address[](poolCount);
        for (uint256 i; i < poolCount; ++i) {
            string memory base = string(abi.encodePacked(".stargate.pools[", vm.toString(i), "]."));
            cfg.sgTokens[i] = json.readAddress(string(abi.encodePacked(base, "token")));
            cfg.sgPools[i] = json.readAddress(string(abi.encodePacked(base, "pool")));
        }
    }

    function _ccipLane(Vm vm, string memory json, string memory key, uint256 chainId)
        private
        view
        returns (uint64 selector, uint64 delay)
    {
        uint256 count = _countEntries(json, ".ccip.lanes", "chainId", false);
        for (uint256 i; i < count; ++i) {
            string memory base = string(abi.encodePacked(".ccip.lanes[", vm.toString(i), "]."));
            if (_toUint64(json.readUint(string(abi.encodePacked(base, "chainId")))) == _toUint64(_parseUint(key))) {
                selector = _toUint64(_parseUint(json.readString(string(abi.encodePacked(base, "chainSelector")))));
                delay = _toUint64(json.readUint(string(abi.encodePacked(base, "finalityDelaySeconds"))));
                return (selector, delay);
            }
        }
        revert(
            string(
                abi.encodePacked(
                    "script/config/bridge-v2/", vm.toString(chainId), ".json: no CCIP lane for chain ", key
                )
            )
        );
    }

    function _sgLane(Vm vm, string memory json, string memory key, uint256 chainId)
        private
        view
        returns (uint32 eid, uint64 delay)
    {
        uint256 count = _countEntries(json, ".stargate.lanes", "chainId", false);
        for (uint256 i; i < count; ++i) {
            string memory base = string(abi.encodePacked(".stargate.lanes[", vm.toString(i), "]."));
            if (_toUint64(json.readUint(string(abi.encodePacked(base, "chainId")))) == _toUint64(_parseUint(key))) {
                eid = uint32(json.readUint(string(abi.encodePacked(base, "eid"))));
                delay = _toUint64(json.readUint(string(abi.encodePacked(base, "finalityDelaySeconds"))));
                return (eid, delay);
            }
        }
        revert(
            string(
                abi.encodePacked(
                    "script/config/bridge-v2/", vm.toString(chainId), ".json: no Stargate lane for chain ", key
                )
            )
        );
    }

    function sgPoolFor(ProtocolConfig memory cfg, address token) internal pure returns (address pool) {
        for (uint256 i; i < cfg.sgTokens.length; ++i) {
            if (cfg.sgTokens[i] == token) return cfg.sgPools[i];
        }
        return address(0);
    }

    /// @notice The count of a JSON array, found by probing index `i`'s `field` until the typed read reverts (see
    ///      library header). `field` is the member every entry must carry ("" probes the array element itself);
    ///      `isAddress` selects the address probe for fields that hold addresses. When the typed read fails, the
    ///      element's mere existence distinguishes a MALFORMED entry (it exists: revert — treating it as the end
    ///      of the array would silently drop it and everything after it, and the scripts would deploy or wire an
    ///      incomplete topology on the valid prefix) from a genuine array end (it does not exist: done).
    ///      The failure-path existence check is the same `keyExistsJson` boolean cheatcode the readFundConfig
    ///      header relies on, and deliberately NOT a `try vm.parseJson` over dynamic returndata: a via_ir build
    ///      has been measured (2026-12-17) to hand back corrupted `bytes memory` from cheatcode try blocks.
    function _countEntries(string memory json, string memory arrayKey, string memory field, bool isAddress)
        private
        view
        returns (uint256 count)
    {
        for (uint256 i = 0;; ++i) {
            string memory probe = bytes(field).length == 0
                ? string(abi.encodePacked(arrayKey, "[", vm.toString(i), "]"))
                : string(abi.encodePacked(arrayKey, "[", vm.toString(i), "].", field));
            bool parsed;
            if (isAddress) {
                try vm.parseJsonAddress(json, probe) {
                    parsed = true;
                } catch {}
            } else {
                try vm.parseJsonUint(json, probe) {
                    parsed = true;
                } catch {}
            }
            if (parsed) {
                ++count;
                continue;
            }
            if (!vm.keyExistsJson(json, string(abi.encodePacked(arrayKey, "[", vm.toString(i), "]")))) {
                return count; // genuine end of the array
            }
            revert(
                string(
                    abi.encodePacked(
                        arrayKey, "[", vm.toString(i), "]: malformed entry (missing or wrong-typed ", field, ")"
                    )
                )
            );
        }
    }

    function _routeBase(uint256 i) private pure returns (string memory) {
        return string(abi.encodePacked(".routes[", vm.toString(i), "]."));
    }

    // -------------------------------------------------------------------------
    // Validations and derivations
    // -------------------------------------------------------------------------

    function _validate(
        string memory name,
        address fund,
        address governance,
        uint64 epochLength,
        uint64[] memory chains,
        Route[] memory routes
    ) private pure {
        require(fund != address(0) && governance != address(0), "fund config: zero fund/governance");
        require(epochLength > 0, "fund config: zero epochLength");
        for (uint256 i; i < routes.length; ++i) {
            Route memory r = routes[i];
            require(
                _containsChain(chains, r.srcChainId),
                string(abi.encodePacked("fund ", name, ": route src chain not enabled"))
            );
            require(
                _containsChain(chains, r.dstChainId),
                string(abi.encodePacked("fund ", name, ": route dst chain not enabled"))
            );
            require(r.srcChainId != r.dstChainId, "fund config: route src == dst");
            require(r.srcToken != address(0) && r.dstToken != address(0), "fund config: zero route token");
            require(_isKnownAdapter(r.adapter), "fund config: unknown adapter name");
        }
    }

    /// @dev Sorts ascending (insertion sort, tiny arrays) and rejects duplicates: the adapters' lane arrays are
    ///      derived in this order, so a fund's addresses do not depend on the config file's listing order.
    function _requireSortedUniqueChains(uint64[] memory chains) private pure {
        require(chains.length > 0, "fund config: no chains");
        for (uint256 i = 1; i < chains.length; ++i) {
            uint64 cur = chains[i];
            uint256 j = i;
            while (j != 0 && chains[j - 1] > cur) {
                chains[j] = chains[j - 1];
                --j;
            }
            chains[j] = cur;
        }
        for (uint256 i = 1; i < chains.length; ++i) {
            if (chains[i] == chains[i - 1]) revert("fund config: duplicate chain");
        }
    }

    function _containsChain(uint64[] memory chains, uint64 chainId) private pure returns (bool) {
        for (uint256 i; i < chains.length; ++i) {
            if (chains[i] == chainId) return true;
        }
        return false;
    }

    /// @notice The chain-agnostic adapter id (protocol + version) for a config adapter name.
    /// @dev Whitelist, not a string convention: a typo in config must fail loudly here, not mint a new id.
    ///      CCTP (task 6) maps "CCTP" to its constant here when it lands.
    function adapterId(string memory name) internal pure returns (bytes32) {
        if (_eq(name, "CCIP")) return keccak256(bytes("CCIP/v2"));
        if (_eq(name, "Stargate")) return keccak256(bytes("Stargate/v2"));
        revert(string(abi.encodePacked("unknown bridge v2 adapter: ", name)));
    }

    function _isKnownAdapter(string memory name) private pure returns (bool) {
        return _eq(name, "CCIP") || _eq(name, "Stargate"); // "CCTP" joins when task 6 lands
    }

    /// @notice The counters' asset id: keccak of the config symbol (both ends must spell it identically, R8).
    function assetId(string memory symbol) internal pure returns (bytes32) {
        return keccak256(bytes(symbol));
    }

    function routeId(Route memory r) internal pure returns (bytes32) {
        return InvoiceV2Lib.routeId(r.srcChainId, r.dstChainId, adapterId(r.adapter));
    }

    // -------------------------------------------------------------------------
    // Small helpers
    // -------------------------------------------------------------------------

    function _toUint64(uint256 v) private pure returns (uint64) {
        require(v <= type(uint64).max, "value exceeds uint64");
        return uint64(v);
    }

    function _parseUint(string memory s) private pure returns (uint256 v) {
        bytes memory b = bytes(s);
        require(b.length > 0, "empty number");
        for (uint256 i; i < b.length; ++i) {
            uint8 c = uint8(b[i]);
            require(c >= 0x30 && c <= 0x39, "not a decimal number");
            v = v * 10 + (c - 0x30);
        }
    }

    function _eq(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
