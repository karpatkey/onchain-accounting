// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";

/// @title IPoolKeyRegistry
/// @author KPK
/// @notice The PoolKey preimage store a Uniswap V4-keyed adapter keeps for its governed instances.
/// @dev A V4 pool id is `keccak256(abi.encode(key))` and the PoolManager has no `poolKey(poolId)` getter, so an
///      adapter learns a pool's key only when someone submits the preimage. Registration is permissionless and
///      self-validating (a key is stored only under the instance it maps to), so a successor adapter can seed its
///      keys from a predecessor through {poolKeyOf} without trusting it. Adapters advertise this interface through
///      ERC-165 `supportsInterface(type(IPoolKeyRegistry).interfaceId)`.
interface IPoolKeyRegistry {
    /// @notice Record each key under the instance it maps to. Already-registered keys are skipped.
    function registerPoolKeys(PoolKey[] calldata keys) external;

    /// @notice The key registered for `instance`, and whether one is registered at all.
    function poolKeyOf(bytes32 instance) external view returns (PoolKey memory key, bool registered);
}
