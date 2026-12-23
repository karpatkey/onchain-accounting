// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IDeriveVerifiableApp} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";

/// @dev The epoch DeriveCelestiaAttestedBalanceAdapter caches under while `vapp` holds a commitment (ADR 0031),
///      recomputed here rather than read from the adapter, so a test pins the formula instead of echoing it.
function deriveEpochOf(IDeriveVerifiableApp vapp) view returns (bytes32) {
    (uint64 height, bytes32 headerHash, bytes32 commitment) = vapp.getCelestiaAnchor();
    return keccak256(abi.encode(height, headerHash, commitment, vapp.stateRoot(), vapp.lastOpTimestamp()));
}
