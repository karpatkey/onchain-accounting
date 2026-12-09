// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {BaseDeployScript} from "../utils/BaseDeployScript.sol";
import {ConfigReader} from "../utils/ConfigReader.sol";
import {IExtsload, PoolKey} from "../../src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {V4StateLibrary} from "../../src/balances/MetaBalanceAdapters/uniswap/v4/V4StateLibrary.sol";
import {IBalances} from "../../src/balances/IBalances.sol";
import {IBridgeEscrow} from "../../src/bridge/IBridgeEscrow.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {MANAGER} from "../../src/constants.sol";
import {console2} from "forge-std/console2.sol";

/// @dev The members of `FablesSickleRangesMetaBalanceAdapter` this script calls.
interface IFablesPoolKeyRegistry {
    function registerPoolKeys(PoolKey[] calldata keys) external;
    function poolKeyOf(bytes32 instance) external view returns (PoolKey memory key, bool registered);
    function instanceOf(bytes32 poolId) external view returns (bytes32);
    function POOL_MANAGER() external view returns (IExtsload);
}

/// @title Configure
/// @notice Post-deployment configuration for NAVCalculator and BridgeEscrow, broadcast directly by the deployer EOA.
/// @dev EOA flow (no Safe): the caller must hold DEFAULT_ADMIN_ROLE + MANAGER on the proxies (granted by the atomic
///      deployer in 02 when chainConfig.admin == chainConfig.manager == the deployer EOA). For each enabled+deployed
///      balance adapter it calls `addBalanceAdapters` (idempotent) and, for meta-adapters (ADR 0010), `addMetaInstances`/`removeMetaInstances`
///      with the configured instance set; for each enabled+deployed bridge adapter it authorizes it on BridgeEscrow,
///      then authorizes the configured bridge accounts (`authorizeAccount`) and registers the configured bridge assets
///      (`registerAsset`) from `contracts-deployment-config/bridge-escrow/<chainId>.json`.
///      Idempotent: skips adapters already registered, adapters/accounts already authorized, and assets already
///      registered to the same address, so it can be re-run safely.
///      Run with: forge script script/deploy/06_Configure.s.sol --rpc-url $RPC_URL --account $DEPLOYER_NAME --broadcast
contract Configure is BaseDeployScript {
    function run() public override {
        setUp();
        validateAddresses();

        console2.log("\n=== Post-Deployment Configuration (EOA broadcast) ===");

        address navProxy = readDeployedAddress("NAVCalculatorProxy");
        address bridgeProxy = readDeployedAddress("BridgeEscrowProxy");

        if (navProxy == address(0)) {
            console2.log("WARNING: NAVCalculator not deployed, skipping NAV configuration");
        }
        if (bridgeProxy == address(0)) {
            console2.log("WARNING: BridgeEscrow not deployed, skipping Bridge configuration");
        }
        if (navProxy == address(0) && bridgeProxy == address(0)) {
            console2.log("ERROR: No contracts deployed to configure!");
            return;
        }
        if (navProxy != address(0)) {
            require(navProxy.code.length > 0, "No code at NAVCalculator proxy. Provide --rpc-url.");
        }
        if (bridgeProxy != address(0)) {
            require(bridgeProxy.code.length > 0, "No code at BridgeEscrow proxy. Provide --rpc-url.");
        }

        vm.startBroadcast();
        if (navProxy != address(0)) {
            _ensureManager(navProxy);
            _configureBalanceAdapters(navProxy);
        }
        if (bridgeProxy != address(0)) {
            _ensureManager(bridgeProxy); // registerAsset is MANAGER-gated; covers the legacy-02 path that grants only admin
            _authorizeBridgeAdapters(bridgeProxy);
            _authorizeBridgeAccounts(bridgeProxy);
            _registerBridgeAssets(bridgeProxy);
        }
        vm.stopBroadcast();

        console2.log("\n=== Configuration complete ===");
    }

    /// @notice Idempotently ensures `chainConfig.manager` holds MANAGER on `proxy` (covers the legacy 02 path that
    ///         doesn't grant it; the atomic path already did). Used for both the NAV and BridgeEscrow proxies — the
    ///         MANAGER-gated calls that follow (NAV meta-instance reconcile; BridgeEscrow `registerAsset`) need it.
    ///         Requires the caller to hold DEFAULT_ADMIN_ROLE.
    function _ensureManager(address proxy) internal {
        address manager = chainConfig.manager;
        if (manager == address(0)) return;
        if (!IAccessControl(proxy).hasRole(MANAGER, manager)) {
            IAccessControl(proxy).grantRole(MANAGER, manager);
            console2.log("[OK] Granted MANAGER to:", manager);
        }
    }

    /// @notice Registers balance adapters on NAVCalculator (idempotent), driven by the explicit NAV-config files:
    ///         PLAIN adapters from `nav-config/balance-adapters/<id>.json` (→ addBalanceAdapters) and META adapters
    ///         from `nav-config/meta-balance-adapters/<id>.json` (→ addMetaBalanceAdapter + instance reconcile, ADR
    ///         0010). The split is config-driven; the on-chain contracts still enforce it (addBalanceAdapters reverts
    ///         MetaAdapterNotAllowed for a meta-adapter, addMetaBalanceAdapter reverts NotMetaAdapter for a plain one).
    function _configureBalanceAdapters(address navProxy) internal {
        uint256 added;
        uint256 configured;

        // PLAIN balance adapters → addBalanceAdapters, plus an EXPLICIT deregistration pass.
        //
        // ⚠️ **The asymmetry this closes.** Meta instances reconcile BIDIRECTIONALLY below: the script diffs the
        // on-chain set against the configured set and calls `removeMetaInstances` for the difference. Plain adapters
        // had no equivalent — this loop only ever called `addBalanceAdapters`, so a retired adapter stayed registered
        // forever. That is not theoretical: the pre-split `Cap` adapter is registered on the live mainnet NAV today,
        // and #285 replaces it with two per-leg adapters. Without deregistration an INCREMENTAL deploy would leave
        // all three registered and DOUBLE-COUNT both Cap legs — the cUSD leg from `Cap` and `CapStablecoin`, the
        // stcUSD leg from `Cap` and `CapSavings`. A fresh proxy does not bite, which is why it was easy to miss.
        //
        // ⚠️ **Why the removal set is DECLARED and not DERIVED.** `removeBalanceAdapters` has existed all along
        // (`INAVCalculator:628`); the reason to be careful is choosing WHAT to remove. "In the deployment record but
        // not enabled in plain nav-config" looks like the natural mirror of the meta diff and is catastrophically
        // wrong: measured against the live chain-1 NAV, that set contains `ERC20Default` (registered by
        // `initialize()`, present in no nav-config) and all sixteen META adapters (they live in the sibling
        // `meta-balance-adapters` file). Deriving the set would have deregistered seventeen live adapters. So an
        // operator writes `"deregister": true` against the key, and the worst a bug in this pass can do is nothing.
        string[] memory plain = ConfigReader.getEnabledAdapters(vm, currentChainId, "navBalanceAdapters");
        for (uint256 i = 0; i < plain.length; i++) {
            if (!ConfigReader.isAdapterEnabled(vm, currentChainId, "navBalanceAdapters", plain[i])) {
                if (!ConfigReader.isAdapterDeregisterRequested(vm, currentChainId, "navBalanceAdapters", plain[i])) {
                    continue;
                }
                address retired = _readAdapterDeployed("balanceAdapters", plain[i]);
                if (retired == address(0)) {
                    console2.log("[SKIP] deregister requested but no recorded address:", plain[i]);
                    continue;
                }
                if (!IBalances(navProxy).isAdapterRegistered(retired)) {
                    console2.log("[SKIP] deregister requested but not registered:", plain[i], retired);
                    continue;
                }
                address[] memory drop = new address[](1);
                drop[0] = retired;
                (bool rok, bytes memory rdata) =
                    navProxy.call(abi.encodeWithSignature("removeBalanceAdapters(address[])", drop));
                if (!rok) {
                    revert(
                        string(abi.encodePacked("removeBalanceAdapters failed for ", plain[i], ": ", _revertMsg(rdata)))
                    );
                }
                console2.log("[OK] Deregistered retired balance adapter:", plain[i], retired);
                continue;
            }
            address deployed = _readAdapterDeployed("balanceAdapters", plain[i]);
            if (deployed == address(0)) continue;
            if (IBalances(navProxy).isAdapterRegistered(deployed)) {
                console2.log("[SKIP] Already registered:", plain[i], deployed);
                continue;
            }
            address[] memory one = new address[](1);
            one[0] = deployed;
            (bool ok, bytes memory data) = navProxy.call(abi.encodeWithSignature("addBalanceAdapters(address[])", one));
            if (!ok) {
                revert(string(abi.encodePacked("addBalanceAdapters failed for ", plain[i], ": ", _revertMsg(data))));
            }
            console2.log("[OK] Added balance adapter:", plain[i], deployed);
            added++;
        }

        // META balance adapters → addMetaBalanceAdapter (atomic register + seed), then reconcile the instance set.
        string[] memory meta = ConfigReader.getEnabledAdapters(vm, currentChainId, "navMetaBalanceAdapters");
        for (uint256 i = 0; i < meta.length; i++) {
            if (!ConfigReader.isAdapterEnabled(vm, currentChainId, "navMetaBalanceAdapters", meta[i])) continue;
            address deployed = _readAdapterDeployed("balanceAdapters", meta[i]);
            if (deployed == address(0)) continue;

            bytes32[] memory desired = _readMetaInstances(meta[i]);
            _registerAndAssertFablesPoolKeys(meta[i], deployed, desired);
            if (!IBalances(navProxy).isAdapterRegistered(deployed)) {
                (bool ok, bytes memory data) = navProxy.call(
                    abi.encodeWithSignature("addMetaBalanceAdapter(address,bytes32[])", deployed, desired)
                );
                if (!ok) {
                    revert(
                        string(abi.encodePacked("addMetaBalanceAdapter failed for ", meta[i], ": ", _revertMsg(data)))
                    );
                }
                console2.log("[OK] Added meta balance adapter:", meta[i], deployed);
                added++;
            } else {
                console2.log("[SKIP] Already registered:", meta[i], deployed);
            }

            // Reconcile the on-chain set to the configured set. addMetaInstances / removeMetaInstances are incremental
            // and all-or-nothing, so we diff against the current set (rather than blindly add) to stay idempotent
            // across re-runs. For an adapter just registered via addMetaBalanceAdapter the set is already seeded, so
            // the diff below is a no-op.
            bytes32[] memory current = IBalances(navProxy).getMetaInstances(deployed);
            bytes32[] memory toRemove = _metaDiff(current, desired);
            bytes32[] memory toAdd = _metaDiff(desired, current);

            if (toRemove.length > 0) {
                (bool ok, bytes memory data) =
                    navProxy.call(abi.encodeWithSignature("removeMetaInstances(address,bytes32[])", deployed, toRemove));
                if (!ok) {
                    revert(string(abi.encodePacked("removeMetaInstances failed for ", meta[i], ": ", _revertMsg(data))));
                }
            }
            if (toAdd.length > 0) {
                (bool ok, bytes memory data) =
                    navProxy.call(abi.encodeWithSignature("addMetaInstances(address,bytes32[])", deployed, toAdd));
                if (!ok) {
                    revert(string(abi.encodePacked("addMetaInstances failed for ", meta[i], ": ", _revertMsg(data))));
                }
            }
            if (toAdd.length > 0 || toRemove.length > 0) {
                console2.log("[OK] Reconciled meta instances for:", meta[i], desired.length);
                configured++;
            }
        }
        console2.log("--- Balance adapters: added", added, "; meta sets configured", configured);
    }

    /// @notice Returns the coordinates in `a` that are not present in `b` (set difference a \ b).
    function _metaDiff(bytes32[] memory a, bytes32[] memory b) private pure returns (bytes32[] memory diff) {
        bytes32[] memory tmp = new bytes32[](a.length);
        uint256 count;
        for (uint256 i = 0; i < a.length; i++) {
            bool found;
            for (uint256 j = 0; j < b.length; j++) {
                if (a[i] == b[j]) {
                    found = true;
                    break;
                }
            }
            if (!found) tmp[count++] = a[i];
        }
        diff = new bytes32[](count);
        for (uint256 i = 0; i < count; i++) {
            diff[i] = tmp[i];
        }
    }

    /// @notice Authorizes each enabled+deployed bridge adapter on BridgeEscrow (idempotent via isAuthorizedAdapter),
    ///         then wires its `trustedRemoteAdapter` allowlist (ADR 0012, D2 + D7).
    /// @dev The escrow fallback dispatcher was removed (ADR 0012 D1), so there is no `authorizeAdapterWithCallback`
    ///      anymore — plain `authorizeAdapter(address)` is the only authorization call. After authorizing, each
    ///      adapter's per-source-chain trusted sibling is set: with CREATE2 same-address (D7) the sibling adapter on
    ///      every remote chain has the SAME address as this one, so `remote = bytes32(uint256(uint160(adapter)))`.
    function _authorizeBridgeAdapters(address bridgeProxy) internal {
        string[] memory adapterNames = _bridgeAdapterNames();
        uint256 authorized;
        for (uint256 i = 0; i < adapterNames.length; i++) {
            if (!ConfigReader.isAdapterEnabled(vm, currentChainId, "bridgeAdapters", adapterNames[i])) continue;

            address deployed = _readAdapterDeployed("bridgeAdapters", adapterNames[i]);
            if (deployed == address(0)) continue;

            if (IBridgeEscrow(bridgeProxy).isAuthorizedAdapter(deployed)) {
                console2.log("[SKIP] Bridge adapter already authorized:", adapterNames[i], deployed);
            } else {
                (bool ok, bytes memory data) =
                    bridgeProxy.call(abi.encodeWithSignature("authorizeAdapter(address)", deployed));
                if (!ok) {
                    revert(
                        string(
                            abi.encodePacked(
                                "authorize bridge adapter failed for ", adapterNames[i], ": ", _revertMsg(data)
                            )
                        )
                    );
                }
                console2.log("[OK] Authorized bridge adapter:", adapterNames[i], deployed);
                authorized++;
            }

            _wireTrustedRemoteAdapters(adapterNames[i], deployed);
        }
        console2.log("--- Bridge adapters authorized:", authorized);
    }

    /// @notice Authorizes each account in `contracts-deployment-config/bridge-escrow/<chainId>.json` `.accounts` on
    ///         BridgeEscrow (`authorizeAccount`, DEFAULT_ADMIN_ROLE), idempotent via `isAuthorizedAccount`.
    /// @dev An account must be authorized to call `depositAndBridge` (source) AND to receive a release (destination),
    ///      so it must be authorized on BOTH ends of every lane it uses, at the same address on each chain. The numbered
    ///      flow otherwise never authorizes any account (02 initializes the escrow with an empty account set), so
    ///      without this step `depositAndBridge` reverts `NotAuthorized`. `authorizeAccount` is not on `IBridgeEscrow`,
    ///      so it is dispatched via low-level call (same pattern as `authorizeAdapter`). Runs before 07, while the
    ///      deployer still holds DEFAULT_ADMIN_ROLE.
    function _authorizeBridgeAccounts(address bridgeProxy) internal {
        address[] memory accounts = ConfigReader.readBridgeEscrowAccounts(vm, currentChainId);
        uint256 authorized;
        for (uint256 i = 0; i < accounts.length; i++) {
            address account = accounts[i];
            if (account == address(0)) continue;
            if (IBridgeEscrow(bridgeProxy).isAuthorizedAccount(account)) {
                console2.log("[SKIP] Bridge account already authorized:", account);
                continue;
            }
            (bool ok, bytes memory data) =
                bridgeProxy.call(abi.encodeWithSignature("authorizeAccount(address)", account));
            if (!ok) {
                revert(
                    string(
                        abi.encodePacked(
                            "authorize bridge account failed for ", vm.toString(account), ": ", _revertMsg(data)
                        )
                    )
                );
            }
            console2.log("[OK] Authorized bridge account:", account);
            authorized++;
        }
        console2.log("--- Bridge accounts authorized:", authorized);
    }

    /// @notice Registers each logical bridge asset in `contracts-deployment-config/bridge-escrow/<chainId>.json`
    ///         `.assets` (symbol -> local token address) on BridgeEscrow (`registerAsset`, MANAGER_ROLE), idempotent.
    /// @dev The symbol is part of the cross-chain invoice identity, so both ends of a lane must register the SAME
    ///      logical symbol mapped to each chain's local token address. The numbered flow otherwise never registers a
    ///      bridge asset (only the standalone manage/RegisterBridgeEscrow.s.sol does, hardcoded to USDC), so without
    ///      this step `depositAndBridge`'s symbol lookup fails. `registerAsset` is not on `IBridgeEscrow`, so it is
    ///      dispatched via low-level call. Skips a symbol already mapped to the same address; a symbol already mapped
    ///      to a DIFFERENT address is re-registered here (BridgeEscrow.registerAsset repoints it, reverting on-chain
    ///      only if that symbol has active BRIDGING invoices). Native-asset registration (BridgeEscrow's `address(0)`
    ///      sentinel) is intentionally NOT supported via this config path: the config layer treats an all-zero address
    ///      as an unset placeholder (`ConfigReader._isPlaceholder`), so a `0x0` asset value is skipped, not registered
    ///      as native — consistent with the repo-wide 0x0-is-placeholder convention.
    function _registerBridgeAssets(address bridgeProxy) internal {
        string[] memory symbols = ConfigReader.readBridgeEscrowAssetSymbols(vm, currentChainId);
        uint256 registered;
        for (uint256 i = 0; i < symbols.length; i++) {
            string memory symbol = symbols[i];
            address asset = ConfigReader.readBridgeEscrowAssetAddress(vm, currentChainId, symbol);
            if (asset == address(0)) {
                // Unset/placeholder (or an all-zero value, which the config layer treats as unset). Native assets are
                // not registerable via config by convention — see the function docstring.
                console2.log(
                    "[WARN] Bridge asset has no configured address (unset/placeholder); skipping symbol:", symbol
                );
                continue;
            }
            if (IBridgeEscrow(bridgeProxy).assetRegistry(symbol) == asset) {
                console2.log("[SKIP] Bridge asset already registered:", symbol, asset);
                continue;
            }
            (bool ok, bytes memory data) =
                bridgeProxy.call(abi.encodeWithSignature("registerAsset(string,address)", symbol, asset));
            if (!ok) {
                revert(string(abi.encodePacked("register bridge asset failed for ", symbol, ": ", _revertMsg(data))));
            }
            console2.log("[OK] Registered bridge asset:", symbol, asset);
            registered++;
        }
        console2.log("--- Bridge assets registered:", registered);
    }

    /// @notice Sets `setTrustedRemoteAdapter(sourceKey, remote)` on `adapter` for each configured remote chain
    ///         (ADR 0012, D2 + D7).
    /// @dev sourceKey: every adapter (CCIP, Across, Stargate, Gnosis, CCTP, Superchain) keys its
    ///      `trustedRemoteAdapter` mapping by the remote chain's STANDARD chain id — the adapters translate
    ///      protocol-specific source identifiers (CCIP selector, LayerZero eid, CCTP domain, AMB/OP xDomain source)
    ///      back to the standard chain id internally before the lookup, so the config-driven key is the plain chain
    ///      id. remote: with CREATE2 same-address (D7) the sibling adapter on every remote chain shares this
    ///      adapter's address, so the trusted remote identity is `bytes32(uint256(uint160(adapter)))`.
    ///      Idempotent: re-runs simply re-set the same value. The remote-chain list is read from the adapter's
    ///      `remoteChains` array in `contracts-deployment-config/bridge-adapters/<chainId>.json`.
    function _wireTrustedRemoteAdapters(string memory adapterName, address adapter) internal {
        uint256[] memory remoteChains =
            ConfigReader.readAdapterUintArray(vm, currentChainId, "bridgeAdapters", adapterName, "remoteChains");
        if (remoteChains.length == 0) {
            console2.log("[WARN] No remoteChains configured for adapter; trustedRemoteAdapter left unset:", adapterName);
            return;
        }

        // CREATE2 same-address: the trusted sibling on every remote chain is this adapter's own address.
        bytes32 remote = bytes32(uint256(uint160(adapter)));

        for (uint256 i = 0; i < remoteChains.length; i++) {
            uint256 remoteChainId = remoteChains[i];
            if (remoteChainId == 0 || remoteChainId == currentChainId) continue; // skip self / invalid
            (bool ok, bytes memory data) = adapter.call(
                abi.encodeWithSignature("setTrustedRemoteAdapter(uint64,bytes32)", uint64(remoteChainId), remote)
            );
            if (!ok) {
                revert(
                    string(
                        abi.encodePacked(
                            "setTrustedRemoteAdapter failed for ",
                            adapterName,
                            " sourceKey ",
                            vm.toString(remoteChainId),
                            ": ",
                            _revertMsg(data)
                        )
                    )
                );
            }
            console2.log("[OK] trustedRemoteAdapter set:", adapterName, remoteChainId);
        }
    }

    /// @notice Bridge adapter name list — kept in sync with `05_DeployBridgeAdapters.s.sol`.
    function _bridgeAdapterNames() internal pure returns (string[] memory names) {
        names = new string[](6);
        names[0] = "CCIP";
        names[1] = "Across";
        names[2] = "Stargate";
        names[3] = "Gnosis";
        names[4] = "CCTP";
        names[5] = "Superchain";
    }

    /// @notice Reads a meta-adapter's configured instance coordinates from config: `instances` (address list,
    ///         widened to bytes32 — for vault/pool-address adapters) unioned with `instancesRaw` (raw bytes32
    ///         list — for marketId-keyed adapters like MorphoMarketsMeta). An adapter uses one or the other.
    /// @return instances The instance coordinates (empty for non-meta adapters or when unset).
    function _readMetaInstances(string memory adapterName) internal view returns (bytes32[] memory instances) {
        address[] memory addrs = ConfigReader.readAdapterAddressArray(
            vm, currentChainId, "navMetaBalanceAdapters", adapterName, "instances"
        );
        bytes32[] memory raw = ConfigReader.readAdapterBytes32Array(
            vm, currentChainId, "navMetaBalanceAdapters", adapterName, "instancesRaw"
        );

        // The configured coordinates must be unique across `instances` (addresses, widened) ∪ `instancesRaw`
        // (raw bytes32). addMetaInstances is all-or-nothing and reverts DuplicateMetaInstance, so a duplicated
        // config entry surfaces as a clear, per-adapter reconcile failure ("addMetaInstances failed for <name>:
        // DuplicateMetaInstance") that must be corrected in config — it is a config error, not a transient. We do
        // NOT de-duplicate in-script: NAVCalculator runs near the EIP-170 limit and, under via-IR whole-program
        // optimization, adding the dedup loop here measurably grows NAVCalculator's own runtime bytecode past
        // 24,576 (see the EIP-170 note on the NAVCalculator contract).
        instances = new bytes32[](addrs.length + raw.length);
        for (uint256 i = 0; i < addrs.length; i++) {
            instances[i] = bytes32(uint256(uint160(addrs[i])));
        }
        for (uint256 i = 0; i < raw.length; i++) {
            instances[addrs.length + i] = raw[i];
        }
    }

    /// @dev Register exact PoolKey preimages for every governed Fables instance before NAV activation. Fables governs
    ///      NAMESPACED instances, `instanceOf(poolId) = keccak256(abi.encode(ProtocolIds.FABLES, poolId))`, so the
    ///      configured `instancesRaw` must equal `{adapter.instanceOf(keccak256(abi.encode(key)))}` over the configured
    ///      `poolKeys`: a missing, extra, or mismatched key is a configuration error, because the adapter otherwise
    ///      silently values nothing for that instance. The ids and keys both come from config, so their agreement says
    ///      nothing about whether a key (e.g. its `hooks`) is real; each key is therefore also checked against chain
    ///      state on its RAW pool id: its hook must have code, and its pool must be initialised (non-zero
    ///      `sqrtPriceX96` in Slot0) on the adapter's PoolManager. Only keys not yet registered are sent (the
    ///      registry is write-once), the call is skipped when none remain, so a re-run is a no-op; afterwards every
    ///      key must read back through `poolKeyOf(instance)` byte-identical.
    function _registerAndAssertFablesPoolKeys(string memory adapterName, address deployed, bytes32[] memory desired)
        private
    {
        if (keccak256(bytes(adapterName)) != keccak256("FablesSickleRangesMeta")) return;

        PoolKey[] memory keys =
            ConfigReader.readAdapterPoolKeys(vm, currentChainId, "navMetaBalanceAdapters", adapterName);
        require(keys.length == desired.length, "Fables PoolKeys must cover every governed instance");

        IFablesPoolKeyRegistry registry = IFablesPoolKeyRegistry(deployed);
        bytes32[] memory poolIds = new bytes32[](keys.length);
        bytes32[] memory instances = new bytes32[](keys.length);
        for (uint256 i; i < keys.length; ++i) {
            poolIds[i] = keccak256(abi.encode(keys[i]));
            instances[i] = registry.instanceOf(poolIds[i]);
            bool governed;
            for (uint256 j; j < desired.length; ++j) {
                if (desired[j] == instances[i]) {
                    governed = true;
                    break;
                }
            }
            require(governed, "Fables PoolKey's instanceOf(poolId) is not a governed instance");
            require(keys[i].hooks != address(0), "Fables expected hook cannot be zero");
        }
        for (uint256 i; i < desired.length; ++i) {
            bool configured;
            for (uint256 j; j < instances.length; ++j) {
                if (desired[i] == instances[j]) {
                    configured = true;
                    break;
                }
            }
            require(configured, "Fables governed instance has no configured PoolKey");
        }

        IExtsload poolManager = registry.POOL_MANAGER();
        PoolKey[] memory pending = new PoolKey[](keys.length);
        uint256 n;
        for (uint256 i; i < keys.length; ++i) {
            require(keys[i].hooks.code.length > 0, "Fables PoolKey hook has no code");
            bytes32 slot0 = poolManager.extsload(V4StateLibrary.poolStateSlot(poolIds[i]));
            require(uint160(uint256(slot0)) != 0, "Fables PoolKey pool is not initialised on the PoolManager");
            (, bool registered) = registry.poolKeyOf(instances[i]);
            if (!registered) pending[n++] = keys[i];
        }
        if (n == 0) {
            console2.log("[SKIP] Fables PoolKeys already registered:", keys.length);
        } else {
            assembly ("memory-safe") {
                mstore(pending, n)
            }
            registry.registerPoolKeys(pending);
            console2.log("[OK] Registered Fables PoolKeys:", n);
        }

        for (uint256 i; i < keys.length; ++i) {
            (PoolKey memory stored, bool registered) = registry.poolKeyOf(instances[i]);
            require(
                registered && keccak256(abi.encode(stored)) == poolIds[i],
                "Fables PoolKey did not round-trip through poolKeyOf"
            );
        }
    }

    /// @notice Helper to read a deployed adapter address (from the deployments state file).
    function _readAdapterDeployed(string memory adapterType, string memory adapterName)
        internal
        view
        returns (address)
    {
        return ConfigReader.readDeployedAdapterAddress(vm, currentChainId, adapterType, adapterName);
    }
}
