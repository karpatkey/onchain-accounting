// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Vm} from "forge-std/Vm.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {DeriveCelestiaSpot_CustomPriceFeed} from "src/prices/protocols/DeriveCelestiaSpot_CustomPriceFeed.sol";
import {DeriveForkFixture} from "test/balances/AttestedBalanceAdapters/derive/DeriveForkFixture.sol";

/// @notice Reads a price-proof fixture written by `script/test/derive-celestia-price-proof.py` (`celestiaHeight`,
///         `commitment`, `batch`, `firstShare`, `price`, `expected`) into the arguments of
///         `DeriveCelestiaSpot_CustomPriceFeed.update`.
library DeriveSpotFixture {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    string internal constant DIR = "/test/integration/derive-celestia/";

    struct Batch {
        bytes32 commitment;
        uint256 ethTime;
        uint256 lastOp;
        uint256 price18;
        uint256 timestamp;
        uint256 deadline;
    }

    function load(string memory file) internal view returns (string memory) {
        return vm.readFile(string.concat(vm.projectRoot(), DIR, file));
    }

    /// @dev `expected` is absent from the other-market fixture, whose entries carry their own.
    function batch(string memory json) internal view returns (Batch memory b) {
        b.commitment = vm.parseJsonBytes32(json, ".commitment");
        b.ethTime = vm.parseJsonUint(json, ".batch.ethTime");
        b.lastOp = vm.parseJsonUint(json, ".batch.lastOpTimestamp");
        if (!vm.keyExistsJson(json, ".expected.price18")) return b;
        b.price18 = vm.parseJsonUint(json, ".expected.price18");
        b.timestamp = vm.parseJsonUint(json, ".expected.timestamp");
        b.deadline = vm.parseJsonUint(json, ".expected.deadline");
    }

    function firstShare(string memory json)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory)
    {
        return DeriveForkFixture.share(json, ".firstShare");
    }

    /// @param key `.price` for a price fixture, `.markets.KHYPE.price` for an other-market one.
    function priceProof(string memory json, string memory key)
        internal
        view
        returns (DeriveCelestiaSpot_CustomPriceFeed.PriceProof memory p)
    {
        p.entryOffset = vm.parseJsonUint(json, string.concat(key, ".entryOffset"));
        uint256 m;
        while (vm.keyExistsJson(json, string.concat(key, ".shares[", vm.toString(m), "]"))) ++m;
        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](m);
        for (uint256 j; j < m; ++j) {
            p.shares[j] = DeriveForkFixture.share(json, string.concat(key, ".shares[", vm.toString(j), "]"));
        }
    }
}
