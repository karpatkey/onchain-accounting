// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Vm} from "forge-std/Vm.sol";
import {LibraryPins} from "script/utils/LibraryPins.sol";

/// @dev DeriveCelestiaAttestedBalanceAdapter is linked against DeriveRecordReader at its pinned CREATE2 address
///      (foundry.toml `libraries`). A test chain or fork has no code there, so put this tree's library code there
///      before deploying an adapter, as tests do for NAVCalculator's libraries.
function etchDeriveRecordReader(Vm vm) {
    vm.etch(LibraryPins.DERIVE_RECORD_READER, vm.deployCode("DeriveRecordReader.sol:DeriveRecordReader").code);
}
