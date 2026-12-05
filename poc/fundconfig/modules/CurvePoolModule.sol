// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {ConditionFlat, ExecutionOptions} from "poc/fundconfig/vendor/RolesV2.sol";
import {Accounting, IPositionModule, LegFilter, PermissionLeaf} from "poc/fundconfig/IPositionModule.sol";
import {Cond} from "poc/fundconfig/PermissionMerge.sol";
import {CurvePoolLib} from "src/balances/MetaBalanceAdapters/curve/CurvePoolLib.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

interface IERC20BalanceMin {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice The subset of Curve's Main Registry the modules consult, resolved through Curve's AddressProvider
///         (`get_registry()`) exactly as `CurvePoolLib` does.
interface ICurveRegistryMin {
    function get_lp_token(address pool) external view returns (address);
    function get_pool_from_lp_token(address lpToken) external view returns (address);
}

/// @notice Position module for one Curve StableSwap pool (`CurvePoolsMetaBalanceAdapter`).
/// @dev Instance = pool address widened to bytes32, verified against Curve's canonical on-chain registry: the
///      AddressProvider's Main Registry must know the pool (`get_lp_token`) AND map its LP token back to the
///      pool (`get_pool_from_lp_token` round trip) — correspondence, not plausibility, mirroring the
///      `CurvePoolLib.getPool` doctrine in `src/`. Covers the wallet-held LP leg: `add_liquidity` mints LP to
///      the Safe, `remove_liquidity` burns it. The LP is valued by the pool adapter (`Supplied` coin legs).
///      Supports 2- and 3-coin pools (the `uint256[N]` selector is per coin count). Amounts and min-amounts
///      are unconstrained (empty conditions = allow-function): slippage bounds are the Safe's responsibility,
///      as in the other POC modules.
contract CurvePoolModule is IPositionModule {
    error InvalidInstance(bytes32 instance);

    bytes32 public constant MODULE_ID = keccak256("curve-pools");

    /// @dev Curve's AddressProvider. Deterministically deployed to this same address on every Curve network —
    ///      the same pinned constant `CurvePoolLib` reads.
    address internal constant CURVE_ADDRESS_PROVIDER = 0x0000000022D53366457F9d5E68Ec105046FC4383;

    /// @dev Native ETH pseudo-address (the sentinel FundConfig values wallet ETH under). Curve's ETH pools list
    ///      it as a coin; declaring such a pool is out of POC scope: there is no ERC20 approve to grant on the
    ///      sentinel, and `add_liquidity` on an ETH pool is payable, which the POC's zero-value exec path
    ///      cannot express.
    address internal constant NATIVE_ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    bytes4 private constant SEL_APPROVE = bytes4(keccak256("approve(address,uint256)"));

    /// @notice Meta adapter that values this module's positions.
    address public immutable ADAPTER;

    constructor(address adapter_) {
        ADAPTER = adapter_;
    }

    /// @inheritdoc IPositionModule
    function moduleId() external pure returns (bytes32) {
        return MODULE_ID;
    }

    /// @inheritdoc IPositionModule
    function validate(bytes32 instance) external view {
        address pool = _pool(instance);
        _registeredLp(pool, instance);
        address[] memory coins = CurvePoolLib.getCoins(pool);
        _coinCount(coins.length, instance);
        for (uint256 i; i < coins.length; ++i) {
            if (coins[i] == NATIVE_ETH) revert InvalidInstance(instance);
        }
    }

    /// @inheritdoc IPositionModule
    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory leaves) {
        address pool = _pool(instance);
        address[] memory coins = CurvePoolLib.getCoins(pool);
        uint256 n = _coinCount(coins.length, instance);
        ConditionFlat[] memory unconstrained = new ConditionFlat[](0);

        leaves = new PermissionLeaf[](coins.length + 2);
        for (uint256 i; i < coins.length; ++i) {
            leaves[i] = PermissionLeaf({
                target: coins[i],
                selector: SEL_APPROVE,
                conditions: Cond.t2(Cond.equalTo(pool), Cond.pass()),
                options: ExecutionOptions.None
            });
        }
        leaves[coins.length] = PermissionLeaf({
            target: pool, selector: _addSelector(n), conditions: unconstrained, options: ExecutionOptions.None
        });
        leaves[coins.length + 1] = PermissionLeaf({
            target: pool, selector: _removeSelector(n), conditions: unconstrained, options: ExecutionOptions.None
        });
    }

    /// @inheritdoc IPositionModule
    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting({
            adapter: ADAPTER, isMeta: true, coordinate: instance, assetFilter: address(0), legFilter: LegFilter.Both
        });
    }

    /// @inheritdoc IPositionModule
    /// @dev Strict: the pool's registered LP token balance is the ground truth for the wallet LP leg, even for
    ///      legacy pools (3pool) whose LP `CurvePoolsMeta` cannot decompose — the adapter route reports nothing
    ///      there, but `balanceOf` does not lie. A failing `balanceOf` reverts rather than reading as empty.
    function hasHolding(bytes32 instance, address account) external view returns (bool) {
        address pool = _pool(instance);
        address lp = _registeredLp(pool, instance);
        return IERC20BalanceMin(lp).balanceOf(account) != 0;
    }

    /// @inheritdoc IPositionModule
    function assets(bytes32 instance) external view returns (address[] memory) {
        return CurvePoolLib.getCoins(_pool(instance));
    }

    /// @inheritdoc IPositionModule
    /// @dev The registry's LP token: the wallet LP leg this position holds.
    function receipts(bytes32 instance) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = _registeredLp(_pool(instance), instance);
    }
    function leanKind() external pure returns (uint8) {
        return 0;
    }

    function _pool(bytes32 instance) private pure returns (address) {
        if (uint256(instance) >> 160 != 0) revert InvalidInstance(instance);
        return address(uint160(uint256(instance)));
    }

    /// @dev The registry's LP token for `pool`, requiring the round trip `get_pool_from_lp_token(lp) == pool`.
    ///      AddressProvider and registry hops are guarded staticcalls (the {StaticCallLib} pattern
    ///      `CurvePoolLib` uses, so a hostile reply cannot burn this frame); any failure — no registry, pool
    ///      unknown, round-trip mismatch — reverts the declaration.
    function _registeredLp(address pool, bytes32 instance) private view returns (address lp) {
        (, address registry) = StaticCallLib.safeAddr(CURVE_ADDRESS_PROVIDER, abi.encodeWithSignature("get_registry()"));
        if (registry == address(0)) revert InvalidInstance(instance);
        (, address lpToken) =
            StaticCallLib.safeAddr(registry, abi.encodeWithSelector(ICurveRegistryMin.get_lp_token.selector, pool));
        if (lpToken == address(0)) revert InvalidInstance(instance);
        (, address roundTrip) = StaticCallLib.safeAddr(
            registry, abi.encodeWithSelector(ICurveRegistryMin.get_pool_from_lp_token.selector, lpToken)
        );
        if (roundTrip != pool) revert InvalidInstance(instance);
        lp = lpToken;
    }

    function _coinCount(uint256 n, bytes32 instance) private pure returns (uint256) {
        if (n == 2 || n == 3) return n;
        revert InvalidInstance(instance);
    }

    function _addSelector(uint256 n) private pure returns (bytes4) {
        if (n == 2) return bytes4(keccak256("add_liquidity(uint256[2],uint256)"));
        return bytes4(keccak256("add_liquidity(uint256[3],uint256)"));
    }

    function _removeSelector(uint256 n) private pure returns (bytes4) {
        if (n == 2) return bytes4(keccak256("remove_liquidity(uint256,uint256[2])"));
        return bytes4(keccak256("remove_liquidity(uint256,uint256[3])"));
    }
}
