// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {BaseDeployScript} from "../utils/BaseDeployScript.sol";
import {ConfigReader} from "../utils/ConfigReader.sol";
import {LibraryPins} from "../utils/LibraryPins.sol";
import {DeploySalts} from "./DeploySalts.sol";
import {console2} from "forge-std/console2.sol";
import {VmSafe} from "forge-std/Vm.sol";

import {DeriveRecordReader} from "../../src/balances/AttestedBalanceAdapters/derive/DeriveRecordReader.sol";
import {DeriveOptionPricer} from "../../src/balances/AttestedBalanceAdapters/derive/DeriveOptionPricer.sol";
import {IDeriveOptionPricer} from "../../src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter,
    IDeriveVerifiableApp
} from "../../src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";

/// @title DeployDeriveNav
/// @notice Deploys, in this order, the three contracts karpatkey/onchain-accounting pull request 372 needs on Ethereum
///         for the NAV Calculator to value a Derive account:
///           1. `DeriveRecordReader`   (external library, pinned CREATE2 address, linked into the adapter; already on
///                                      chain since 2026-12-17, so this step normally skips)
///           2. `DeriveOptionPricer`   (immutable; fixed feed-signer set and collateral-spot table)
///           3. `DeriveCelestiaAttestedBalanceAdapter` (linked against 1, takes 2)
///         The HYPE/USD feed of pull request 380 is NOT here: it is not part of 372, it is not redeployed, and
///         `DeriveHypeSpot` stays `enabled: false` wherever it exists.
/// @dev **A deploy puts code on chain and prices nothing.** Nothing here registers the adapter on the NAV Calculator
///      or grants `SUBMITTER_ROLE`: each is a separate step with its own owner (the Security Council through the NAV
///      timelock, and the Security Council as the adapter's admin; derive-nav-redeploy.md).
///
///      **Every contract is CREATE2 through the canonical factory** (`0x4e59…956C`, calldata `salt ++ initCode`), the
///      form `04` uses, so each address is a function of (creation code, constructor arguments, salt) alone: the
///      deployer's nonce and key do not move it. `derive-nav/1.json` `expected` pins those addresses; the script
///      recomputes them from this tree's compile and refuses on any difference, which is how a source, compiler,
///      argument or salt change is caught before a transaction.
///
///      Entry points (none of them takes a password or key; `forge` asks for the keystore password itself):
///        - `run()`    plan, gate, then deploy what is missing in order, reading each contract back. Without
///                     `--broadcast` forge only simulates it. A second run finds every address with code and sends
///                     nothing.
///        - `plan()`   the same gates and the table, no transaction (`--sig 'plan()'`).
///        - `check()`  reads every contract on the connected chain back (code, immutables, roles); reverts on the
///                     first difference. Sends nothing.
///        - `record()` `check()`, then writes the addresses into `script/config/deployments/1.json` when
///                     `PERSIST_DEPLOYMENTS=1`. Run it after the broadcast has landed: `run()` itself writes no record,
///                     because forge executes the script in simulation first and a record written there would name
///                     contracts that were never mined.
contract DeployDeriveNav is BaseDeployScript {
    address internal constant CANONICAL_CREATE2_DEPLOYER = address(0x4e59b44847b379578588920cA78FbF26c0B4956C);
    /// @dev EIP-170.
    uint256 internal constant MAX_RUNTIME_SIZE = 24_576;

    string internal constant CFG_DIR = "/script/config/contracts-deployment-config/derive-nav/";

    uint256 internal constant I_LIB = 0;
    uint256 internal constant I_PRICER = 1;
    uint256 internal constant I_ADAPTER = 2;
    uint256 internal constant N_ITEMS = 3;

    struct Item {
        string name;
        uint256 version;
        bytes32 salt;
        string source;
        bytes args;
        bytes initCode;
        address predicted;
        address expected;
    }

    struct Cfg {
        string json;
        address vapp;
        bytes32 vkey;
        address verifier;
        address nav;
        address admin;
        address cashAsset;
        address[] deriveAssets;
        address[] tokens;
        IDeriveOptionPricer.OptionMarket[] markets;
        address[] signers;
        IDeriveOptionPricer.CollateralSpot[] spots;
    }

    error WrongChain(uint256 have, uint256 want);
    error WrongDeployer(address have, address want);
    error NotPinned(string name);
    error AddressDrift(string name, address computed, address expected);
    error LibraryPinDrift(address computed, address pinned);
    error AdapterNotLinked(address pinned);
    error ProgramDrift(bytes32 vkey, address verifier);
    error FeedConfigDrift(string field);
    error NoCode(string name, address at);
    error TooLarge(string name, uint256 size);
    error ReadBack(string what);

    // ------------------------------------------------------------------------------------------------ entry points

    function run() public override {
        setUp();
        Cfg memory c = _readConfig();
        Item[] memory items = _gate(c);
        _print(items);

        vm.startBroadcast();
        _requireDeployer();
        uint256 deployed;
        for (uint256 i; i < N_ITEMS; ++i) {
            Item memory it = items[i];
            if (it.predicted.code.length != 0) {
                console2.log("[SKIP] already on chain:", it.name, it.predicted);
            } else {
                (bool ok,) = CANONICAL_CREATE2_DEPLOYER.call(abi.encodePacked(it.salt, it.initCode));
                require(ok, string.concat(it.name, ": CREATE2 deploy failed"));
                ++deployed;
                console2.log("[OK] deployed:", it.name, it.predicted);
            }
            _readBackOne(i, items, c);
        }
        vm.stopBroadcast();

        if (deployed == 0) {
            console2.log(
                "Nothing to deploy: all three contracts already hold this tree's code at the expected addresses."
            );
        } else {
            console2.log("Deployed contracts:", deployed);
        }
    }

    /// @notice The computed addresses without the `expected` gate: how `expected` in derive-nav/1.json is first filled.
    function predict() public {
        setUp();
        Item[] memory items = _items(_readConfig());
        _print(items);
    }

    function plan() public {
        setUp();
        Cfg memory c = _readConfig();
        Item[] memory items = _gate(c);
        _print(items);
    }

    /// @notice One line per contract for the wrapper's explorer verification:
    ///         `VERIFY|<name>|<address>|<source:Contract>|<constructor args, 0x-hex>`.
    function verifyInputs() public {
        setUp();
        Item[] memory items = _gate(_readConfig());
        for (uint256 i; i < N_ITEMS; ++i) {
            console2.log(
                string.concat(
                    "VERIFY|",
                    items[i].name,
                    "|",
                    vm.toString(items[i].predicted),
                    "|",
                    items[i].source,
                    "|",
                    vm.toString(items[i].args)
                )
            );
        }
    }

    function check() public {
        setUp();
        Cfg memory c = _readConfig();
        Item[] memory items = _gate(c);
        for (uint256 i; i < N_ITEMS; ++i) {
            if (items[i].predicted.code.length == 0) revert NoCode(items[i].name, items[i].predicted);
            _readBackOne(i, items, c);
        }
        console2.log("check(): all three contracts hold code and read back as configured, chain", block.chainid);
    }

    function record() public {
        check();
        Item[] memory items = _gate(_readConfig());
        if (!shouldBroadcast) {
            console2.log("record(): not persisted (set PERSIST_DEPLOYMENTS=1 to write the deployment record)");
            return;
        }
        // The library and the pricer are support contracts: top-level keys, like the assistants. The adapter is
        // recorded where every other balance adapter is, under `balanceAdapters`.
        ConfigReader.writeDeployedAddress(vm, currentChainId, items[I_LIB].name, items[I_LIB].predicted);
        ConfigReader.writeDeployedAddress(vm, currentChainId, items[I_PRICER].name, items[I_PRICER].predicted);
        ConfigReader.writeAdapterAddress(
            vm, currentChainId, "balanceAdapters", items[I_ADAPTER].name, items[I_ADAPTER].predicted
        );
        console2.log("record(): deployment record written for chain", currentChainId);
    }

    // ------------------------------------------------------------------------------------------------ plan and gates

    function _gate(Cfg memory c) internal view returns (Item[] memory items) {
        if (block.chainid != 1) revert WrongChain(block.chainid, 1);
        if (vm.parseJsonUint(c.json, ".chainId") != block.chainid) {
            revert WrongChain(block.chainid, vm.parseJsonUint(c.json, ".chainId"));
        }
        // The reviewed program pair must still be VAPP's: the adapter refuses to be built otherwise, but
        // a refusal inside the factory call would only surface as a bare "CREATE2 deploy failed".
        IDeriveVerifiableApp vapp = IDeriveVerifiableApp(c.vapp);
        if (vapp.programVKey() != c.vkey || vapp.verifier() != c.verifier) {
            revert ProgramDrift(vapp.programVKey(), vapp.verifier());
        }
        require(c.nav.code.length != 0, "NAV Calculator has no code");
        require(c.nav == readDeployedAddress("NAVCalculatorProxy"), "navCalculator != deployments NAVCalculatorProxy");

        items = _items(c);

        // The pinned library address is what the adapter's creation code embeds (foundry.toml `libraries`).
        if (items[I_LIB].predicted != LibraryPins.DERIVE_RECORD_READER) {
            revert LibraryPinDrift(items[I_LIB].predicted, LibraryPins.DERIVE_RECORD_READER);
        }
        if (!LibraryPins.contains(items[I_ADAPTER].initCode, LibraryPins.DERIVE_RECORD_READER)) {
            revert AdapterNotLinked(LibraryPins.DERIVE_RECORD_READER);
        }
        for (uint256 i; i < N_ITEMS; ++i) {
            if (items[i].expected == address(0)) revert NotPinned(items[i].name);
            if (items[i].predicted != items[i].expected) {
                revert AddressDrift(items[i].name, items[i].predicted, items[i].expected);
            }
        }
    }

    function _items(Cfg memory c) internal view returns (Item[] memory items) {
        items = new Item[](N_ITEMS);

        items[I_LIB] = _item(
            "DeriveRecordReader",
            1,
            "src/balances/AttestedBalanceAdapters/derive/DeriveRecordReader.sol:DeriveRecordReader",
            type(DeriveRecordReader).creationCode,
            ""
        );

        items[I_PRICER] = _item(
            "DeriveOptionPricer",
            DeploySalts.DERIVE_OPTION_PRICER,
            "src/balances/AttestedBalanceAdapters/derive/DeriveOptionPricer.sol:DeriveOptionPricer",
            type(DeriveOptionPricer).creationCode,
            abi.encode(c.markets, c.signers, c.spots)
        );

        // The pricer's address goes into the adapter's init code, so it is the computed one, not a read.
        items[I_ADAPTER] = _item(
            "DeriveCelestiaAttestedBalanceAdapter",
            DeploySalts.DERIVE_CELESTIA_ATTESTED_ADAPTER,
            "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol:DeriveCelestiaAttestedBalanceAdapter",
            type(DeriveCelestiaAttestedBalanceAdapter).creationCode,
            abi.encode(
                c.vapp,
                c.nav,
                c.admin,
                c.vkey,
                c.verifier,
                c.deriveAssets,
                c.tokens,
                c.cashAsset,
                items[I_PRICER].predicted
            )
        );

        for (uint256 i; i < N_ITEMS; ++i) {
            items[i].expected = vm.parseJsonAddress(c.json, string.concat(".expected.", items[i].name));
        }
    }

    function _item(
        string memory name,
        uint256 version,
        string memory source,
        bytes memory creationCode,
        bytes memory args
    ) internal pure returns (Item memory it) {
        it.name = name;
        it.version = version;
        it.source = source;
        it.args = args;
        it.salt = generateSalt(_saltName(name), version);
        it.initCode = abi.encodePacked(creationCode, args);
        it.predicted = computeCreate2Address(CANONICAL_CREATE2_DEPLOYER, it.salt, it.initCode);
    }

    /// @dev The salt string is the contract's own name (the library's is `DeriveRecordReader`, as `LibraryPins` says).
    function _saltName(string memory name) internal pure returns (string memory) {
        return name;
    }

    // ------------------------------------------------------------------------------------------------ config

    function _readConfig() internal view returns (Cfg memory c) {
        c.json = vm.readFile(string.concat(vm.projectRoot(), CFG_DIR, vm.toString(block.chainid), ".json"));
        string memory j = c.json;
        c.vapp = vm.parseJsonAddress(j, ".vapp");
        c.vkey = vm.parseJsonBytes32(j, ".programVKey");
        c.verifier = vm.parseJsonAddress(j, ".verifier");
        c.nav = vm.parseJsonAddress(j, ".navCalculator");
        c.admin = chainConfig.securityCouncil;
        require(c.admin != address(0), "securityCouncil not configured");
        c.cashAsset = vm.parseJsonAddress(j, ".cashAsset");

        uint256 n;
        while (vm.keyExistsJson(j, string.concat(".assets[", vm.toString(n), "]"))) ++n;
        c.deriveAssets = new address[](n);
        c.tokens = new address[](n);
        for (uint256 i; i < n; ++i) {
            string memory k = string.concat(".assets[", vm.toString(i), "]");
            c.deriveAssets[i] = vm.parseJsonAddress(j, string.concat(k, ".deriveAsset"));
            c.tokens[i] = vm.parseJsonAddress(j, string.concat(k, ".token"));
        }

        n = 0;
        while (vm.keyExistsJson(j, string.concat(".markets[", vm.toString(n), "]"))) ++n;
        c.markets = new IDeriveOptionPricer.OptionMarket[](n);
        for (uint256 i; i < n; ++i) {
            string memory k = string.concat(".markets[", vm.toString(i), "]");
            c.markets[i] = IDeriveOptionPricer.OptionMarket({
                optionAsset: vm.parseJsonAddress(j, string.concat(k, ".optionAsset")),
                spotFeed: vm.parseJsonAddress(j, string.concat(k, ".spotFeed")),
                forwardFeed: vm.parseJsonAddress(j, string.concat(k, ".forwardFeed")),
                rateFeed: vm.parseJsonAddress(j, string.concat(k, ".rateFeed")),
                volFeed: vm.parseJsonAddress(j, string.concat(k, ".volFeed"))
            });
        }

        c.signers = vm.parseJsonAddressArray(j, ".signers");

        n = 0;
        while (vm.keyExistsJson(j, string.concat(".collateralSpots[", vm.toString(n), "]"))) ++n;
        c.spots = new IDeriveOptionPricer.CollateralSpot[](n);
        for (uint256 i; i < n; ++i) {
            string memory k = string.concat(".collateralSpots[", vm.toString(i), "]");
            c.spots[i] = IDeriveOptionPricer.CollateralSpot({
                collateralAsset: vm.parseJsonAddress(j, string.concat(k, ".collateralAsset")),
                optionAsset: vm.parseJsonAddress(j, string.concat(k, ".optionAsset"))
            });
        }
    }

    // ------------------------------------------------------------------------------------------------ checks

    function _requireDeployer() internal {
        (, address caller,) = vm.readCallers();
        if (caller != chainConfig.admin) revert WrongDeployer(caller, chainConfig.admin);
    }

    /// @dev Reads one contract back after its deployment (or when it was already there). Runtime size, then every
    ///      immutable and table the constructor wrote, against the configuration, and that no key holds a role it
    ///      should not.
    function _readBackOne(uint256 i, Item[] memory items, Cfg memory c) internal view {
        address at = items[i].predicted;
        if (at.code.length == 0) revert NoCode(items[i].name, at);
        if (at.code.length > MAX_RUNTIME_SIZE) revert TooLarge(items[i].name, at.code.length);

        if (i == I_PRICER) {
            DeriveOptionPricer p = DeriveOptionPricer(at);
            address[] memory sg = p.signers();
            if (sg.length != c.signers.length) revert ReadBack("pricer signers length");
            for (uint256 k; k < sg.length; ++k) {
                if (sg[k] != c.signers[k]) revert ReadBack("pricer signer");
            }
            address[] memory oa = p.optionAssets();
            if (oa.length != c.markets.length) revert ReadBack("pricer markets length");
            for (uint256 k; k < oa.length; ++k) {
                (address a, address s, address f, address r, address v) = p.marketOf(oa[k]);
                IDeriveOptionPricer.OptionMarket memory m = c.markets[k];
                if (
                    oa[k] != m.optionAsset || a != m.optionAsset || s != m.spotFeed || f != m.forwardFeed
                        || r != m.rateFeed || v != m.volFeed
                ) revert ReadBack("pricer market");
            }
            for (uint256 k; k < c.spots.length; ++k) {
                if (p.spotMarketOf(c.spots[k].collateralAsset) != c.spots[k].optionAsset) {
                    revert ReadBack("pricer collateral spot");
                }
            }
        } else if (i == I_ADAPTER) {
            DeriveCelestiaAttestedBalanceAdapter a = DeriveCelestiaAttestedBalanceAdapter(at);
            if (address(a.VAPP()) != c.vapp) revert ReadBack("adapter VAPP");
            if (a.PINNED_VKEY() != c.vkey) revert ReadBack("adapter PINNED_VKEY");
            if (a.PINNED_VERIFIER() != c.verifier) revert ReadBack("adapter PINNED_VERIFIER");
            if (address(a.NAV_CALCULATOR()) != c.nav) revert ReadBack("adapter NAV_CALCULATOR");
            if (address(a.PRICER()) != items[I_PRICER].predicted) revert ReadBack("adapter PRICER");
            address cash;
            for (uint256 k; k < c.deriveAssets.length; ++k) {
                if (c.deriveAssets[k] == c.cashAsset) cash = c.tokens[k];
                if (a.tokenOf(c.deriveAssets[k]) != c.tokens[k]) revert ReadBack("adapter tokenOf");
            }
            if (a.CASH_TOKEN() != cash) revert ReadBack("adapter CASH_TOKEN");
            address[] memory da = a.deriveAssets();
            if (da.length != c.deriveAssets.length) revert ReadBack("adapter deriveAssets length");
            if (!a.hasRole(a.DEFAULT_ADMIN_ROLE(), c.admin)) revert ReadBack("adapter admin role");
            // The deployer must hold nothing, and nobody holds a submit right at deploy.
            if (a.hasRole(a.DEFAULT_ADMIN_ROLE(), chainConfig.admin)) revert ReadBack("deployer holds admin");
            if (a.hasRole(a.SUBMITTER_ROLE(), chainConfig.admin) || a.hasRole(a.SUBMITTER_ROLE(), c.admin)) {
                revert ReadBack("a submitter exists at deploy");
            }
        } else {
            // The library: its runtime must be the one in this tree's compile output, byte for byte (no immutables).
            if (keccak256(at.code) != keccak256(type(DeriveRecordReader).runtimeCode)) revert ReadBack("library code");
        }
    }

    function _print(Item[] memory items) internal view {
        console2.log("\n=== Derive NAV contracts (pull request 372) ===");
        console2.log("Chain:", block.chainid);
        console2.log("Factory:", CANONICAL_CREATE2_DEPLOYER);
        for (uint256 i; i < N_ITEMS; ++i) {
            console2.log(string.concat(vm.toString(i + 1), ". ", items[i].name));
            console2.log("   predicted:", items[i].predicted);
            console2.log("   salt version:", items[i].version);
            console2.log("   init code bytes:", items[i].initCode.length);
            console2.log("   on chain now:", items[i].predicted.code.length != 0);
        }
    }
}
