// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";

/// @notice One Roles v2 permission contributed by a position: `(target, selector)` callable under `conditions`.
struct PermissionLeaf {
    address target;
    bytes4 selector;
    ConditionFlat[] conditions;
    ExecutionOptions options;
}

/// @notice Which legs of an accounting route the declaration owns: credit-only, debt-only, or both.
/// @dev Two modules may share one route (Aave supply and borrow on the same reserve resolve to the same adapter,
///      instance and asset filter). Without a filter, `fundNav` counts every leg the route emits once per
///      declaration, so a co-declared supply and borrow each counted both legs. The consumer applies the filter
///      to the adapter's `PositionBalance` output; the adapter itself is unchanged.
enum LegFilter {
    Both,
    CreditOnly,
    DebtOnly,
    WalletOnly
}

/// @notice How a declared position is valued through the repo's balance adapters.
/// @dev `isMeta` selects `getAdapterPositionsForInstances(account, [coordinate], assetFilter)` on a meta adapter;
///      otherwise `getAdapterPositions(account, assetFilter)` on a plain adapter (`coordinate` unused). `legFilter`
///      selects the legs of that route the declaration owns — see {LegFilter}.
struct Accounting {
    address adapter;
    bool isMeta;
    bytes32 coordinate;
    address assetFilter;
    LegFilter legFilter;
}

/// @notice A protocol module: maps one declared fund position to Roles permissions, valuation and wallet assets.
/// @dev Modules are stateless and immutable. Each `instance` is a bytes32 coordinate interpreted by the module.
interface IPositionModule {
    /// @notice Stable identifier used to register and declare the module.
    function moduleId() external view returns (bytes32);

    /// @notice Reverts unless `instance` is a valid coordinate for this module.
    function validate(bytes32 instance) external view;

    /// @notice Every Roles permission the position needs, expressed as `(target, selector, conditions, options)`.
    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory);

    /// @notice Valuation route for the position through the balance adapters.
    function accounting(bytes32 instance) external view returns (Accounting memory);

    /// @notice True iff the declared position provably holds value for `account`, read leg-specific and strictly.
    /// @dev The removal guard's emptiness source. It deliberately does NOT use the `accounting` route: the meta
    ///      adapters convert an instance-read revert into an empty result
    ///      (`src/balances/MetaBalanceAdapter._positionsForInstances`), and `AaveV3InstancesMetaBalanceAdapter`
    ///      deliberately returns empty when the market holds unreportable debt — an empty adapter result is not
    ///      proof of emptiness, and removing on it revokes a funded position's exit permissions. Each module
    ///      instead reads the protocol state its own position lives in (credit legs for supply positions, debt
    ///      legs for borrow positions), and every read it makes either answers or REVERTS — a revert propagates
    ///      out of `removePosition`, so an unreadable position can never read as an empty one.
    function hasHolding(bytes32 instance, address account) external view returns (bool);

    /// @notice Underlying tokens the position can hold, counted as wallet balances of the fund Safe.
    function assets(bytes32 instance) external view returns (address[] memory);

    /// @notice Receipt tokens the position is represented by (shares, aTokens, debt tokens, LP tokens, NFTs). The
    ///         adapter values them; they are not wallet assets of the position.
    /// @dev `FundConfig.addPosition` rejects a declaration whose receipts overlap another's assets, or whose assets
    ///      overlap another's receipts: the same token would then be valued once through the adapter and again as a
    ///      wallet balance.
    function receipts(bytes32 instance) external view returns (address[] memory);

    /// @notice How FundConfig.fundNavLean reads this position: 0 = not lean-readable (fund is not settlement-eligible),
    ///         1 = token balance is underlying, 2 = token balance is debt, 3 = ERC-4626 shares converted to assets,
    ///         5 = wallet-only declaration, 6 = runtime coordinate, 7 = module-specific strict read. 4 (the former
    ///         attested kind) is refused at declaration.
    function leanKind() external view returns (uint8);
}
/// @notice Optional strict balance read used by lean kind 7 modules.
interface IModuleLeanRead {
    function leanAmount(bytes32 instance, address account) external view returns (uint256);
}
