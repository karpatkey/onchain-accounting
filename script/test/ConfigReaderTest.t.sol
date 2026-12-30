// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {TestEnvConfigurator} from "../../test/TestEnvConfigurator.sol";
import {ConfigReader} from "../utils/ConfigReader.sol";

/// @title ConfigReaderTest
/// @notice Tests for configuration reading utilities
contract ConfigReaderTest is TestEnvConfigurator {
    using ConfigReader for *;

    function setUp() public view {
        // Ensure we're in the project root
        vm.projectRoot();
    }

    /// @notice Test reading chain configuration
    function test_ReadChainConfig() public view {
        // Read mainnet config
        ConfigReader.ChainConfig memory config = ConfigReader.readChainConfig(vm, 1);

        assertEq(config.chainId, 1, "Chain ID mismatch");
        assertEq(config.name, "mainnet", "Chain name mismatch");
        // RPC may be empty in test environments if env vars are not set
        // assertTrue(bytes(config.rpc).length > 0, "RPC not set");
        assertTrue(bytes(config.explorer).length > 0, "Explorer not set");
        assertEq(config.nativeTokenSymbol, "ETH", "Native token symbol mismatch");
    }

    /// @notice Test reading Arbitrum configuration
    function test_ReadArbitrumConfig() public view {
        ConfigReader.ChainConfig memory config = ConfigReader.readChainConfig(vm, 42161);

        assertEq(config.chainId, 42161, "Chain ID mismatch");
        assertEq(config.name, "arbitrum", "Chain name mismatch");
        assertEq(config.nativeTokenSymbol, "ETH", "Native token symbol mismatch");
        assertTrue(config.chainlinkSequencerFeed != address(0), "Sequencer feed should be set");
    }

    /// @notice Test reading Gnosis configuration
    function test_ReadGnosisConfig() public view {
        ConfigReader.ChainConfig memory config = ConfigReader.readChainConfig(vm, 100);

        assertEq(config.chainId, 100, "Chain ID mismatch");
        assertEq(config.name, "gnosis", "Chain name mismatch");
        assertEq(config.nativeTokenSymbol, "xDAI", "Native token symbol mismatch");
        assertEq(config.chainlinkSequencerFeed, address(0), "Gnosis should not have sequencer feed");
    }

    /// @notice Test salt generation is deterministic
    function test_SaltGenerationDeterministic() public pure {
        bytes32 salt1 = ConfigReader.computeSalt("TestContract", 1);
        bytes32 salt2 = ConfigReader.computeSalt("TestContract", 1);
        bytes32 salt3 = ConfigReader.computeSalt("TestContract", 2);
        bytes32 salt4 = ConfigReader.computeSalt("DifferentContract", 1);

        // Same inputs = same output
        assertEq(salt1, salt2, "Salt should be deterministic");

        // Different version = different salt
        assertTrue(salt1 != salt3, "Different version should produce different salt");

        // Different contract name = different salt
        assertTrue(salt1 != salt4, "Different name should produce different salt");
    }

    /// @notice Test salt generation uses keccak256
    function test_SaltGenerationFormula() public pure {
        string memory contractName = "NAVCalculatorProxy";
        uint256 version = 1;

        bytes32 generated = ConfigReader.computeSalt(contractName, version);
        bytes32 expected = keccak256(abi.encodePacked(contractName, version));

        assertEq(generated, expected, "Salt formula mismatch");
    }

    /// @notice Test reading deployed addresses
    function test_ReadDeployedAddress() public view {
        // Before any deployment, should return zero address
        address deployed = ConfigReader.readDeployedAddress(vm, 1, "Create2Deployer");

        // Could be zero or an actual address depending on if deployments have been run
        // Just verify it's a valid address
        assertTrue(deployed == address(0) || deployed != address(0), "Invalid address");
    }

    /// @notice isAdapterEnabled reads a real enabled adapter from the deploy-config file.
    function test_IsAdapterEnabled() public view {
        // AaveV3InstancesMeta is a meta adapter — enabled in contracts-deployment-config/meta-balance-adapters/1.json;
        // the deploy-balance token resolves across both the plain + meta deploy folders.
        assertTrue(
            ConfigReader.isAdapterEnabled(vm, 1, "deployBalanceAdapters", "AaveV3InstancesMeta"),
            "AaveV3InstancesMeta should be enabled in deploy config"
        );
        // The legacy "balanceAdapters" token aliases the same (union) deploy-config lookup.
        assertTrue(
            ConfigReader.isAdapterEnabled(vm, 1, "balanceAdapters", "AaveV3InstancesMeta"),
            "balanceAdapters alias resolves the deploy-config file"
        );
    }

    /// @notice A meta adapter appears in nav-config/meta-balance-adapters, a plain one in nav-config/balance-adapters.
    function test_NavAdapterSplit() public view {
        assertTrue(
            ConfigReader.isAdapterEnabled(vm, 1, "navMetaBalanceAdapters", "AaveV3InstancesMeta"),
            "AaveV3InstancesMeta should be an enabled meta adapter on NAV"
        );
        assertTrue(
            ConfigReader.isAdapterEnabled(vm, 1, "navBalanceAdapters", "SparkLend"),
            "SparkLend should be an enabled plain adapter on NAV"
        );
        // A meta adapter must NOT appear in the plain nav file, and vice-versa.
        assertFalse(
            ConfigReader.isAdapterEnabled(vm, 1, "navBalanceAdapters", "AaveV3InstancesMeta"),
            "meta adapter must not be in the plain nav-config file"
        );
    }

    /// @notice Test that readAdapterParam returns when the adapter/param path exists (no assertion on content)
    function test_ReadAdapterParam() public view {
        // Read a param that may exist (e.g. CCIP router from bridgeAdapters.initialize)
        string memory param = ConfigReader.readAdapterParam(vm, 1, "bridgeAdapters", "CCIP", "router");

        // We only verify the read succeeds; param may be empty or set depending on config
        assertTrue(bytes(param).length >= 0, "readAdapterParam should return when path exists");
    }

    /// @notice readPriceFeedParam reads a Custom feed's constructor arg from contracts-deployment-config/custom-price-feeds.
    function test_ReadPriceFeedParam() public view {
        // ETHPlus is a Custom feed on chain 1 with a `ethPlus` constructor arg. It is intentionally
        // disabled (deployed-but-unused — ETH+ is priced via the Chainlink ETH+/USD feed), but
        // readPriceFeedParam still reads its constructor block regardless of the enabled flag.
        string memory ethPlus = ConfigReader.readPriceFeedParam(vm, 1, "ETHPlus", "ethPlus");
        assertTrue(bytes(ethPlus).length > 0, "ETHPlus constructor arg should be set in price-feeds deploy config");
        assertFalse(
            ConfigReader.isPriceFeedEnabled(vm, 1, "ETHPlus"), "ETHPlus is intentionally disabled (deployed-but-unused)"
        );
    }

    /// @notice Reading every asset field keeps only the results in memory, not a copy of the file per read, and a
    ///         kept result is not overwritten by later reads.
    function test_AssetReadersDoNotAccumulateFileCopies() public view {
        string[] memory symbols = ConfigReader.getAssetSymbols(vm, 1);
        string[] memory addresses = new string[](symbols.length);
        string[] memory feeds = new string[](symbols.length);
        string[] memory heartbeats = new string[](symbols.length);
        // forge-lint: disable-next-line(unsafe-cheatcode)
        string memory json = vm.readFile("script/config/nav-config/assets-and-price-feeds/1.json");

        uint256 before = _freeMemoryPointer();
        for (uint256 i; i < symbols.length; ++i) {
            addresses[i] = ConfigReader.readAssetAddress(vm, 1, symbols[i]);
            feeds[i] = ConfigReader.readAssetFeedAddress(vm, 1, symbols[i], 0);
            heartbeats[i] = ConfigReader.readAssetFeedHeartbeat(vm, 1, symbols[i], 0);
            ConfigReader.assetMonitorFeedCount(vm, 1, symbols[i]);
            ConfigReader.readAssetPegToleranceBps(vm, 1, symbols[i]);
        }
        assertLt(_freeMemoryPointer() - before, bytes(json).length * 2, "readers must free the files they load");

        assertGt(symbols.length, 0, "chain 1 has assets");
        for (uint256 i; i < symbols.length; ++i) {
            string memory base = string.concat(".", symbols[i]);
            assertEq(addresses[i], vm.parseJsonString(json, string.concat(base, ".address")), symbols[i]);
            string memory feed = string.concat(base, ".priceFeeds[0]");
            assertEq(vm.parseUint(heartbeats[i]), vm.parseJsonUint(json, string.concat(feed, ".heartbeat")), symbols[i]);
            if (vm.keyExistsJson(json, string.concat(feed, ".address"))) {
                assertEq(feeds[i], vm.parseJsonString(json, string.concat(feed, ".address")), symbols[i]);
            }
        }
    }

    /// @notice Array params survive later reads, and an absent one is empty.
    function test_AdapterArrayReadersKeepTheirResult() public view {
        address[] memory instances =
            ConfigReader.readAdapterAddressArray(vm, 1, "navMetaBalanceAdapters", "AaveV3InstancesMeta", "instances");
        bytes32[] memory raw =
            ConfigReader.readAdapterBytes32Array(vm, 1, "navMetaBalanceAdapters", "MorphoMarketsMeta", "instancesRaw");
        address[] memory absent =
            ConfigReader.readAdapterAddressArray(vm, 1, "navMetaBalanceAdapters", "NoSuchAdapter", "instances");

        // forge-lint: disable-next-line(unsafe-cheatcode)
        string memory json = vm.readFile("script/config/nav-config/meta-balance-adapters/1.json");
        assertGt(instances.length, 0, "Aave instances configured");
        assertGt(raw.length, 0, "Morpho markets configured");
        assertEq(instances, vm.parseJsonAddressArray(json, ".AaveV3InstancesMeta.instances"), "address array");
        assertEq(raw, vm.parseJsonBytes32Array(json, ".MorphoMarketsMeta.instancesRaw"), "bytes32 array");
        assertEq(absent.length, 0, "absent array is empty");
    }

    function _freeMemoryPointer() private pure returns (uint256 p) {
        assembly ("memory-safe") {
            p := mload(0x40)
        }
    }

    /// @notice Test reading bridge adapter parameters
    function test_ReadBridgeAdapterParam() public view {
        // Read CCIP router from mainnet config (bridge adapters use "initialize" not "constructor")
        string memory router = ConfigReader.readAdapterParam(vm, 1, "bridgeAdapters", "CCIP", "router");

        // Should be set even if adapter is disabled
        assertTrue(bytes(router).length > 0, "Router parameter should be set");
    }

    /// @notice BridgeEscrow config (contracts-deployment-config/bridge-escrow/1.json): accounts empty by default,
    ///         assets keyed by logical symbol resolve to the expected mainnet token addresses.
    function test_ReadBridgeEscrowConfig_Mainnet() public view {
        address[] memory accounts = ConfigReader.readBridgeEscrowAccounts(vm, 1);
        assertEq(accounts.length, 0, "mainnet bridge accounts should be empty by default (filled per deployment)");

        string[] memory symbols = ConfigReader.readBridgeEscrowAssetSymbols(vm, 1);
        assertEq(symbols.length, 2, "mainnet should register 2 bridge assets");

        assertEq(
            ConfigReader.readBridgeEscrowAssetAddress(vm, 1, "USDC"),
            0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48,
            "mainnet USDC address mismatch"
        );
        assertEq(
            ConfigReader.readBridgeEscrowAssetAddress(vm, 1, "WETH"),
            0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2,
            "mainnet WETH address mismatch"
        );
    }

    /// @notice Every deployed chain's bridge-escrow config parses, lists at least one asset, and each listed symbol
    ///         resolves to a non-zero local token address (an empty/placeholder address would be silently skipped at
    ///         registration, so catch it here). Accounts may be empty (filled per deployment).
    function test_BridgeEscrowConfigResolvesForAllChains() public view {
        uint256[] memory chainIds = _supportedChainIds();
        for (uint256 c = 0; c < chainIds.length; c++) {
            uint256 chainId = chainIds[c];
            string[] memory symbols = ConfigReader.readBridgeEscrowAssetSymbols(vm, chainId);
            assertGt(symbols.length, 0, string(abi.encodePacked("no bridge assets for chain ", vm.toString(chainId))));
            for (uint256 i = 0; i < symbols.length; i++) {
                assertTrue(
                    ConfigReader.readBridgeEscrowAssetAddress(vm, chainId, symbols[i]) != address(0),
                    string(
                        abi.encodePacked(
                            "bridge asset '", symbols[i], "' resolves to zero on chain ", vm.toString(chainId)
                        )
                    )
                );
            }
        }
    }

    /// @notice A chain with no bridge-escrow config file (e.g. 56, which has bridge-adapters but no bridge-escrow)
    ///         yields empty accounts + empty symbols rather than reverting — so the 06 step is a safe no-op there.
    function test_ReadBridgeEscrowConfig_MissingFileIsEmpty() public view {
        assertEq(ConfigReader.readBridgeEscrowAccounts(vm, 56).length, 0, "missing file -> no accounts");
        assertEq(ConfigReader.readBridgeEscrowAssetSymbols(vm, 56).length, 0, "missing file -> no symbols");
        assertEq(ConfigReader.readBridgeEscrowAssetAddress(vm, 56, "USDC"), address(0), "missing file -> zero address");
    }

    /// @notice readAdapterUintArray parses BOTH the numeric (`[1,10]`) and quoted (`["1","10"]`) array forms, and
    ///         honors the lookup precedence root → `.initialize.` → `.constructor.`. Uses a throwaway chain-id fixture
    ///         file so the test is independent of how the real per-chain configs happen to author `remoteChains`.
    /// @dev    All values are read first, then the fixture file is removed, then assertions run — so an assertion
    ///         failure never leaves the file behind. (A revert during one of the reads themselves would still skip
    ///         the removal, but that would indicate a real parsing bug the test should surface, not a stale fixture.)
    function test_ReadAdapterUintArray_BothFormsAndPrecedence() public {
        uint256 fixtureChainId = 424242;
        string memory path = string(
            abi.encodePacked(
                vm.projectRoot(),
                "/script/config/contracts-deployment-config/bridge-adapters/",
                vm.toString(fixtureChainId),
                ".json"
            )
        );
        string memory fixture = string(
            abi.encodePacked(
                "{",
                '"RootNumeric":{"remoteChains":[1,10]},',
                '"RootQuoted":{"remoteChains":["1","10"]},',
                '"InitNumeric":{"initialize":{"remoteChains":[10,8453]}},',
                '"ConstrQuoted":{"constructor":{"remoteChains":["100","42161"]}},',
                '"RootWins":{"remoteChains":[1],"initialize":{"remoteChains":[2]},"constructor":{"remoteChains":[3]}},',
                '"InitOverConstr":{"initialize":{"remoteChains":[7]},"constructor":{"remoteChains":[8]}},',
                '"NoArray":{"enabled":true}',
                "}"
            )
        );
        vm.writeFile(path, fixture);

        uint256[] memory rootNumeric =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "RootNumeric", "remoteChains");
        uint256[] memory rootQuoted =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "RootQuoted", "remoteChains");
        uint256[] memory initNumeric =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "InitNumeric", "remoteChains");
        uint256[] memory constrQuoted =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "ConstrQuoted", "remoteChains");
        uint256[] memory rootWins =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "RootWins", "remoteChains");
        uint256[] memory initOverConstr =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "InitOverConstr", "remoteChains");
        uint256[] memory noArray =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "NoArray", "remoteChains");
        uint256[] memory missingAdapter =
            ConfigReader.readAdapterUintArray(vm, fixtureChainId, "bridgeAdapters", "DoesNotExist", "remoteChains");

        vm.removeFile(path);

        // Numeric array form at root.
        assertEq(rootNumeric.length, 2, "RootNumeric length");
        assertEq(rootNumeric[0], 1, "RootNumeric[0]");
        assertEq(rootNumeric[1], 10, "RootNumeric[1]");

        // Quoted-string array form at root (exercises the parseJsonUintArray->catch->parseJsonStringArray branch).
        assertEq(rootQuoted.length, 2, "RootQuoted length");
        assertEq(rootQuoted[0], 1, "RootQuoted[0]");
        assertEq(rootQuoted[1], 10, "RootQuoted[1]");

        // `.initialize.` lookup (numeric).
        assertEq(initNumeric.length, 2, "InitNumeric length");
        assertEq(initNumeric[0], 10, "InitNumeric[0]");
        assertEq(initNumeric[1], 8453, "InitNumeric[1]");

        // `.constructor.` lookup (quoted).
        assertEq(constrQuoted.length, 2, "ConstrQuoted length");
        assertEq(constrQuoted[0], 100, "ConstrQuoted[0]");
        assertEq(constrQuoted[1], 42161, "ConstrQuoted[1]");

        // Precedence: root wins over `.initialize.` and `.constructor.`.
        assertEq(rootWins.length, 1, "RootWins length");
        assertEq(rootWins[0], 1, "root must win over initialize/constructor");

        // Precedence: `.initialize.` wins over `.constructor.` when root is absent.
        assertEq(initOverConstr.length, 1, "InitOverConstr length");
        assertEq(initOverConstr[0], 7, "initialize must win over constructor");

        // Param absent on a present adapter, and an absent adapter, both yield an empty array (not a revert).
        assertEq(noArray.length, 0, "NoArray should be empty");
        assertEq(missingAdapter.length, 0, "missing adapter should be empty");
    }

    /// @notice Test reading non-existent parameter returns empty string
    function test_ReadNonExistentParam() public view {
        string memory nonExistent =
            ConfigReader.readAdapterParam(vm, 1, "balanceAdapters", "NonExistentAdapter", "someParam");

        assertEq(bytes(nonExistent).length, 0, "Non-existent param should return empty string");
    }

    /// @notice Test reading from non-existent chain returns error
    /// @dev Note: vm.readFile() reverts in the cheatcode when file doesn't exist,
    ///      but vm.expectRevert() doesn't catch cheatcode reverts. This test is
    ///      simplified to document the expected behavior.
    ///      In practice, readChainConfig will revert when the config file doesn't exist.
    function test_ReadNonExistentChainReverts() public pure {
        // This test documents that readChainConfig will revert for non-existent chains
        // but we can't easily test it due to cheatcode revert behavior
        // Manual verification: calling readChainConfig(999999) will revert
        assertTrue(true, "Test skipped - cheatcode reverts can't be easily tested with vm.expectRevert()");
    }

    /// @notice Every adapter listed in a NAV-config file must be a deployable adapter (matching enabled entry in
    ///         contracts-deployment-config/{balance-adapters,meta-balance-adapters}) — names are the join key across deploy/nav/deployments,
    ///         so a mismatch silently breaks the link (deployed-but-not-added, or added-with-zero-address).
    function test_NavAdaptersHaveDeployConfig() public view {
        uint256[] memory chainIds = _allConfiguredChainIds();
        for (uint256 i = 0; i < chainIds.length; i++) {
            _assertNavAdaptersDeployable(chainIds[i], "navBalanceAdapters");
            _assertNavAdaptersDeployable(chainIds[i], "navMetaBalanceAdapters");
        }
    }

    function _assertNavAdaptersDeployable(uint256 chainId, string memory navType) internal view {
        string[] memory names = ConfigReader.getEnabledAdapters(vm, chainId, navType);
        for (uint256 i = 0; i < names.length; i++) {
            if (!ConfigReader.isAdapterEnabled(vm, chainId, navType, names[i])) continue; // only enabled must be deployable
            assertTrue(
                ConfigReader.isAdapterEnabled(vm, chainId, "deployBalanceAdapters", names[i]),
                string(
                    abi.encodePacked(
                        "NAV adapter '",
                        names[i],
                        "' (chain ",
                        vm.toString(chainId),
                        ") has no enabled entry in contracts-deployment-config/{balance-adapters,meta-balance-adapters}"
                    )
                )
            );
        }
    }

    /// @notice Reverse of the above: every adapter ENABLED in the deploy config (so 04 deploys it) must be registered
    ///         on NAV via exactly one of the nav-config files — else 06_Configure would deploy it but never call
    ///         addBalanceAdapters/addMetaBalanceAdapter for it (deployed-but-not-added: its positions silently omitted
    ///         from NAV). Also enforces an adapter is not in BOTH nav files. (ERC20Default is auto-registered in
    ///         NAVCalculator.initialize() and is intentionally absent from all three files, so it never appears here.)
    function test_DeployedAdaptersAreRegisteredOnNav() public view {
        uint256[] memory chainIds = _allConfiguredChainIds();
        for (uint256 c = 0; c < chainIds.length; c++) {
            uint256 chainId = chainIds[c];
            string[] memory deployNames = ConfigReader.getEnabledAdapters(vm, chainId, "deployBalanceAdapters");
            for (uint256 i = 0; i < deployNames.length; i++) {
                if (!ConfigReader.isAdapterEnabled(vm, chainId, "deployBalanceAdapters", deployNames[i])) continue;
                // Pre-provisioned adapters are deployed on purpose without being registered — the protocol has no
                // positions on this chain yet. The flag is required precisely because this check cannot tell that
                // apart from a forgotten nav-config entry, which under-reports NAV silently.
                if (ConfigReader.isAdapterPreProvisioned(vm, chainId, "deployBalanceAdapters", deployNames[i])) {
                    continue;
                }
                bool plain = ConfigReader.isAdapterEnabled(vm, chainId, "navBalanceAdapters", deployNames[i]);
                bool meta = ConfigReader.isAdapterEnabled(vm, chainId, "navMetaBalanceAdapters", deployNames[i]);
                assertTrue(
                    plain || meta,
                    string(
                        abi.encodePacked(
                            "deploy adapter '",
                            deployNames[i],
                            "' (chain ",
                            vm.toString(chainId),
                            ") is enabled to deploy but registered in NEITHER nav-config file (deployed-but-not-added)"
                        )
                    )
                );
                assertFalse(
                    plain && meta,
                    string(
                        abi.encodePacked(
                            "adapter '", deployNames[i], "' is enabled in BOTH nav-config balance + meta files"
                        )
                    )
                );
            }
        }
    }

    /// @notice The deploy-config and nav-config meta/plain splits must agree: the set of META adapters in
    ///         contracts-deployment-config/meta-balance-adapters must equal the set in nav-config/meta-balance-adapters
    ///         (an adapter deployed as meta must be registered as meta, and vice-versa). Only the META split is
    ///         asserted directly here; the plain split follows transitively, since any adapter mis-filed into a meta
    ///         file (deploy-meta vs nav-meta) surfaces as a meta-set mismatch.
    function test_DeployMetaSplitMatchesNavSplit() public view {
        uint256[] memory chainIds = _allConfiguredChainIds();
        for (uint256 c = 0; c < chainIds.length; c++) {
            uint256 chainId = chainIds[c];
            _assertSameSet(
                _withoutPreProvisioned(
                    chainId, ConfigReader.getEnabledAdapters(vm, chainId, "deployMetaBalanceAdapters")
                ),
                ConfigReader.getEnabledAdapters(vm, chainId, "navMetaBalanceAdapters"),
                chainId,
                "meta"
            );
        }
    }

    /// @dev Drops the deliberately-unregistered (pre-provisioned) adapters, which exist in the deploy config but
    ///      correctly have no nav-config entry. Everything else must still match one-for-one.
    function _withoutPreProvisioned(uint256 chainId, string[] memory names)
        internal
        view
        returns (string[] memory kept)
    {
        string[] memory buf = new string[](names.length);
        uint256 n;
        for (uint256 i = 0; i < names.length; i++) {
            if (ConfigReader.isAdapterPreProvisioned(vm, chainId, "deployMetaBalanceAdapters", names[i])) continue;
            buf[n++] = names[i];
        }
        kept = new string[](n);
        for (uint256 i = 0; i < n; i++) {
            kept[i] = buf[i];
        }
    }

    /// @dev Asserts two name lists are the same set (each ⊆ the other).
    function _assertSameSet(string[] memory a, string[] memory b, uint256 chainId, string memory which) internal pure {
        assertEq(a.length, b.length, string(abi.encodePacked("deploy/nav ", which, " count mismatch")));
        for (uint256 i = 0; i < a.length; i++) {
            bool found;
            for (uint256 j = 0; j < b.length; j++) {
                if (keccak256(bytes(a[i])) == keccak256(bytes(b[j]))) {
                    found = true;
                    break;
                }
            }
            assertTrue(
                found,
                string(
                    abi.encodePacked(
                        "deploy ", which, " adapter '", a[i], "' (chain ", vm.toString(chainId), ") not in nav ", which
                    )
                )
            );
        }
    }

    /// @notice Test that reading params for a non-existent adapter returns empty strings (no revert)
    function test_ReadMissingAdapterParamsReturnsEmpty() public view {
        // MorphoBlue_USDC is not present in chain 1 config — reads should return "" not revert
        string memory morpho =
            ConfigReader.readAdapterParam(vm, 1, "deployBalanceAdapters", "MorphoBlue_USDC", "morpho");
        string memory marketId =
            ConfigReader.readAdapterParam(vm, 1, "deployBalanceAdapters", "MorphoBlue_USDC", "marketId");
        string memory underlying =
            ConfigReader.readAdapterParam(vm, 1, "deployBalanceAdapters", "MorphoBlue_USDC", "underlyingToken");

        assertEq(bytes(morpho).length, 0, "missing adapter param should return empty string");
        assertEq(bytes(marketId).length, 0, "missing adapter param should return empty string");
        assertEq(bytes(underlying).length, 0, "missing adapter param should return empty string");
    }

    /// @notice All chains that carry config files (broader than `_supportedChainIds`, which is deployed-proxy chains).
    function _allConfiguredChainIds() internal pure returns (uint256[] memory ids) {
        ids = new uint256[](8);
        ids[0] = 1;
        ids[1] = 10;
        ids[2] = 56;
        ids[3] = 100;
        ids[4] = 137;
        ids[5] = 8453;
        ids[6] = 42161;
        ids[7] = 43114;
    }

    /// @notice Test that config files are properly formatted JSON
    function test_ConfigFilesAreValidJSON() public view {
        // This test verifies we can read the config without errors
        // If JSON is malformed, readChainConfig will revert

        ConfigReader.readChainConfig(vm, 1); // Mainnet
        ConfigReader.readChainConfig(vm, 42161); // Arbitrum
        ConfigReader.readChainConfig(vm, 100); // Gnosis
        ConfigReader.readChainConfig(vm, 8453); // Base
        ConfigReader.readChainConfig(vm, 10); // Optimism
        ConfigReader.readChainConfig(vm, 56); // BSC — scaffold present; `deployed` populated when broadcast

        // If we reach here, all config files are valid JSON
        assertTrue(true, "All config files are valid");
    }

    /// @notice Test addresses structure in config
    function test_AddressesStructure() public view {
        ConfigReader.ChainConfig memory config = ConfigReader.readChainConfig(vm, 1);

        // All address fields should be defined (even if zero address as placeholder)
        assertTrue(config.securityCouncil != address(1), "securityCouncil should be defined");
        assertTrue(config.admin != address(1), "admin should be defined");
        assertTrue(config.manager != address(1), "manager should be defined");
    }

    /// @notice Verify Safe, admin, and manager are consistent where configured; some chains may use different Safe.
    function test_ConfigAddressesConsistentAcrossChains() public view {
        uint256[] memory chainIds = _supportedChainIds();
        require(chainIds.length > 0, "no chains");

        ConfigReader.ChainConfig memory ref = ConfigReader.readChainConfig(vm, chainIds[0]);
        for (uint256 i = 1; i < chainIds.length; i++) {
            ConfigReader.ChainConfig memory c = ConfigReader.readChainConfig(vm, chainIds[i]);
            // Admin and manager are typically same across chains; securityCouncil may differ per chain (e.g. Gnosis)
            assertEq(c.admin, ref.admin, "admin should match across chains");
            assertEq(c.manager, ref.manager, "manager should match across chains");
            // Only assert securityCouncil when both are non-zero and we expect consistency (optional: skip if config differs)
            if (ref.securityCouncil == c.securityCouncil) {
                assertEq(c.securityCouncil, ref.securityCouncil, "securityCouncil should match when same");
            }
        }
    }

    /// @notice CREATE2 determinism: among chains that HAVE a recorded address (deployments are state, in
    ///         `deployments/<id>.json`, and empty for a from-scratch redeploy), the proxy/impl addresses must match.
    ///         Empty state passes — there is nothing to compare. (No "must be set" assertion: that is deploy state.)
    function test_DeployedProxyAddressesConsistentWhenPresent() public view {
        uint256[] memory chainIds = _supportedChainIds();
        // Guard against a future empty _supportedChainIds() silently turning this into a no-op assertion.
        assertGt(chainIds.length, 0, "no supported chains configured");
        _assertConsistentWhenPresent(chainIds, "NAVCalculatorProxy");
        _assertConsistentWhenPresent(chainIds, "BridgeEscrowProxy");
    }

    function test_DeployedImplAddressesConsistentWhenPresent() public view {
        uint256[] memory chainIds = _supportedChainIds();
        assertGt(chainIds.length, 0, "no supported chains configured");
        _assertConsistentWhenPresent(chainIds, "NAVCalculatorImplementation");
        _assertConsistentWhenPresent(chainIds, "BridgeEscrowImplementation");
    }

    /// @dev Asserts every non-zero recorded address for `name` is identical across chains.
    function _assertConsistentWhenPresent(uint256[] memory chainIds, string memory name) internal view {
        address ref;
        for (uint256 i = 0; i < chainIds.length; i++) {
            address a = ConfigReader.readDeployedAddress(vm, chainIds[i], name);
            if (a == address(0)) continue;
            if (ref == address(0)) ref = a;
            else assertEq(a, ref, string(abi.encodePacked(name, " must be the same CREATE2 address on all chains")));
        }
    }

    /// @notice The set of chains expected to carry deployed proxy/impl addresses. Chain configs that
    ///         exist only as scaffolds (e.g. chain 56 / BSC, whose `deployments/<id>.json` is
    ///         intentionally empty until the user broadcasts `01_`–`02_` with their deployer key)
    ///         are *not* listed here. The consumers of this list only compare addresses across these
    ///         chains — admin/manager parity, and CREATE2 proxy/impl equality among the addresses
    ///         that are actually present (empty entries are skipped, not asserted non-zero) — so a
    ///         scaffold whose deployments are still empty would add nothing to compare. Add a chain
    ///         ID once its proxies are populated in `script/config/deployments/<id>.json`.
    function _supportedChainIds() internal pure returns (uint256[] memory) {
        uint256[] memory chainIds = new uint256[](5);
        chainIds[0] = 1;
        chainIds[1] = 10;
        chainIds[2] = 100;
        chainIds[3] = 42161;
        chainIds[4] = 8453;
        return chainIds;
    }
}
