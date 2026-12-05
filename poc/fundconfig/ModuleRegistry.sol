// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IPositionModule} from "poc/fundconfig/IPositionModule.sol";

/// @notice Owner-curated set of position modules. A module id can be registered once and is never replaced.
contract ModuleRegistry {
    error NotOwner();
    error ModuleAlreadyRegistered(bytes32 moduleId);
    error UnknownModule(bytes32 moduleId);
    error ModuleDeprecated(bytes32 moduleId);

    event ModuleRegistered(bytes32 indexed moduleId, address module);
    /// @notice Emitted when a registered module is deprecated for future declarations.
    event ModuleDeprecationChanged(bytes32 indexed moduleId, bool deprecated);

    /// @notice Registry owner allowed to register modules.
    address public immutable owner;

    mapping(bytes32 => IPositionModule) private _modules;
    mapping(bytes32 => bool) private _deprecated;


    constructor(address owner_) {
        owner = owner_;
    }

    /// @notice Registers `module` under its own `moduleId()`.
    function register(IPositionModule module) external {
        if (msg.sender != owner) revert NotOwner();
        bytes32 id = module.moduleId();
        if (address(_modules[id]) != address(0)) revert ModuleAlreadyRegistered(id);
        _modules[id] = module;
        emit ModuleRegistered(id, address(module));
    }
    /// @notice Disables (or re-enables) future declarations of `moduleId`; existing positions remain readable.
    function setDeprecated(bytes32 moduleId, bool deprecated_) external {
        if (msg.sender != owner) revert NotOwner();
        if (address(_modules[moduleId]) == address(0)) revert UnknownModule(moduleId);
        _deprecated[moduleId] = deprecated_;
        emit ModuleDeprecationChanged(moduleId, deprecated_);
    }

    function isDeprecated(bytes32 moduleId) external view returns (bool) {
        return _deprecated[moduleId];
    }

    function requireNotDeprecated(bytes32 moduleId) external view {
        if (_deprecated[moduleId]) revert ModuleDeprecated(moduleId);
    }

    /// @notice Returns the module registered under `moduleId`, reverting if none is.
    function moduleOf(bytes32 moduleId) external view returns (IPositionModule module) {
        module = _modules[moduleId];
        if (address(module) == address(0)) revert UnknownModule(moduleId);
    }
}
