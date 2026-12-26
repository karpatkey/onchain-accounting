// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Test} from "forge-std/Test.sol";
import {LibraryPins} from "script/utils/LibraryPins.sol";

/// @title TestEnvConfigurator
/// @notice An abstract test base contract dedicated to importing and managing environment variables
/// @notice Provides utilities for constructing RPC URLs and accessing environment configuration
/// @notice Includes fork creation helpers with cadence control to prevent RPC rate limiting
abstract contract TestEnvConfigurator is Test {
    error RpcUrlNotSet();

    // Storage slot for fork creation counter (helps with cadence tracking)
    uint256 private constant FORK_COUNTER_SLOT = uint256(keccak256("TestEnvConfigurator.forkCounter"));

    /// @notice Returns what to fork the given network from: a URL, or the network's `foundry.toml` `[rpc_endpoints]`
    ///         alias. Both work wherever a fork cheatcode takes a URL.
    /// @dev Prefers a chain-specific env var (MAINNET_URL, ARBITRUM_URL, BASE_URL, OP_URL, GNOSIS_URL, BSC_URL,
    ///      AVALANCHE_URL) whenever one is set. Otherwise, with ALCHEMY_API_KEY set, it returns the alias when one is
    ///      configured (it resolves to the same Alchemy URL, but a fork created by alias takes the entry's retry
    ///      settings and one created from a URL does not — see foundry.toml), else the Alchemy URL. Reverts if
    ///      neither source is set.
    ///      CI sets ONLY ALCHEMY_API_KEY (no *_URL overrides) — note that "prefers" is by presence, not validity, so a
    ///      malformed or empty-keyed *_URL is still chosen over the Alchemy fallback and fails every call. Leave them unset
    ///      rather than blank.
    /// @param network Alchemy network identifier (e.g. "eth-mainnet", "arb-mainnet", "base-mainnet", "opt-mainnet", "gnosis-mainnet", "bnb-mainnet", "avax-mainnet")
    /// @return url The RPC URL to use for forking
    function getAlchemyUrl(string memory network) internal view returns (string memory url) {
        url = _getChainUrl(network);
        if (bytes(url).length != 0) {
            return url;
        }
        string memory apiKey = vm.envOr("ALCHEMY_API_KEY", string(""));
        if (bytes(apiKey).length == 0) {
            revert RpcUrlNotSet();
        }
        try vm.rpcUrl(network) returns (string memory) {
            return network;
        } catch {
            return string.concat("https://", network, ".g.alchemy.com/v2/", apiKey);
        }
    }

    /// @notice Resolves chain-specific RPC URL from env (MAINNET_URL, ARBITRUM_URL, etc.). Returns empty if not set.
    function _getChainUrl(string memory network) internal view returns (string memory) {
        if (keccak256(bytes(network)) == keccak256("eth-mainnet")) {
            return vm.envOr("MAINNET_URL", string(""));
        }
        if (keccak256(bytes(network)) == keccak256("arb-mainnet")) {
            return vm.envOr("ARBITRUM_URL", string(""));
        }
        if (keccak256(bytes(network)) == keccak256("base-mainnet")) {
            return vm.envOr("BASE_URL", string(""));
        }
        if (keccak256(bytes(network)) == keccak256("opt-mainnet")) {
            return vm.envOr("OP_URL", string(""));
        }
        if (keccak256(bytes(network)) == keccak256("gnosis-mainnet")) {
            return vm.envOr("GNOSIS_URL", string(""));
        }
        if (keccak256(bytes(network)) == keccak256("bnb-mainnet")) {
            return vm.envOr("BSC_URL", string(""));
        }
        if (keccak256(bytes(network)) == keccak256("avax-mainnet")) {
            return vm.envOr("AVALANCHE_URL", string(""));
        }
        return "";
    }

    /// @notice Creates a fork with cadence control to reduce simultaneous RPC requests
    /// @dev This function increments a counter to help stagger fork creations
    /// @dev For best results, run tests with --no-parallel or --jobs 1 to prevent rate limiting
    /// @param url The RPC URL to fork from
    /// @return forkId The fork ID
    function createForkWithCadence(string memory url) internal returns (uint256 forkId) {
        _incrementForkCounter();
        forkId = vm.createFork(url);
    }

    /// @notice Creates a fork at a specific block with cadence control
    /// @dev This function increments a counter to help stagger fork creations
    /// @dev For best results, run tests with --no-parallel or --jobs 1 to prevent rate limiting
    /// @param url The RPC URL to fork from
    /// @param blockNumber The block number to fork at
    /// @return forkId The fork ID
    function createForkWithCadence(string memory url, uint256 blockNumber) internal returns (uint256 forkId) {
        _incrementForkCounter();
        forkId = vm.createFork(url, blockNumber);
    }

    /// @notice Creates and selects a fork with cadence control
    /// @dev This function increments a counter to help stagger fork creations
    /// @dev For best results, run tests with --no-parallel or --jobs 1 to prevent rate limiting
    /// @param url The RPC URL to fork from
    /// @return forkId The fork ID
    function createSelectForkWithCadence(string memory url) internal returns (uint256 forkId) {
        _incrementForkCounter();
        forkId = vm.createSelectFork(url);
    }

    /// @notice Creates and selects a fork at a specific block with cadence control
    /// @dev This function increments a counter to help stagger fork creations
    /// @dev For best results, run tests with --no-parallel or --jobs 1 to prevent rate limiting
    /// @param url The RPC URL to fork from
    /// @param blockNumber The block number to fork at
    /// @return forkId The fork ID
    function createSelectForkWithCadence(string memory url, uint256 blockNumber) internal returns (uint256 forkId) {
        _incrementForkCounter();
        forkId = vm.createSelectFork(url, blockNumber);
    }

    /// @notice ERC1967 implementation-slot for UUPS proxies (`keccak256("eip1967.proxy.implementation") - 1`).
    bytes32 internal constant ERC1967_IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @notice On the currently-selected fork, upgrades a live NAVCalculator proxy to THIS build's implementation by
    ///         etching the freshly-compiled external libraries at their pinned CREATE2 addresses and the new
    ///         NAVCalculator runtime at the proxy's current implementation address.
    /// @dev Lets custom-feed fork tests read base/USD from the REAL live NAV while it returns the current (this-PR)
    ///      `PriceFeedData` shape — the deployed proxy still runs the pre-upgrade implementation, whose struct
    ///      predates the divergence fields. Storage layout is preserved (new state lives in the reserved Prices gap),
    ///      so the live feed configuration is read unchanged. Mirrors the library-etch the integration harness uses.
    function _useNewNavImpl(address proxy) internal {
        vm.etch(LibraryPins.PRICE_FEED_LIB, vm.deployCode("PriceFeedLib.sol:PriceFeedLib").code);
        vm.etch(LibraryPins.NAV_REGISTRY_LIB, vm.deployCode("NAVRegistryLib.sol:NAVRegistryLib").code);
        address impl = address(uint160(uint256(vm.load(proxy, ERC1967_IMPL_SLOT))));
        vm.etch(impl, vm.deployCode("NAVCalculator.sol:NAVCalculator").code);
    }

    /// @notice Increments the fork creation counter to help with cadence tracking
    /// @dev Uses a storage slot to maintain state across test contracts
    function _incrementForkCounter() private {
        uint256 slot = FORK_COUNTER_SLOT;
        uint256 counter;
        assembly {
            counter := sload(slot)
            sstore(slot, add(counter, 1))
        }
    }
}

