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

/// @notice Curve's GaugeController: `gauge_types` REVERTS for any gauge Curve DAO has not registered via
///         `add_gauge`, so the call itself is the canonical membership proof (mainnet
///         0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB).
interface ICurveGaugeControllerMin {
    function gauge_types(address gauge) external view returns (int128);
}

/// @notice Curve Minter: `minted(account, gauge)` is the CRV already claimed out of the gauge.
interface ICurveMinterMin {
    function minted(address account, address gauge) external view returns (uint256);
}

/// @notice LiquidityGauge V2+: `integrate_fraction(account)` is the total CRV accrued (claimed + unclaimed).
interface ICurveGaugeRewardsMin {
    function integrate_fraction(address account) external view returns (uint256);
}

/// @notice LiquidityGauge V2+: `claimable_reward(account, token)` is the unclaimed amount of one extra reward.
interface ICurveGaugeClaimableRewardMin {
    function claimable_reward(address account, address token) external view returns (uint256);
}

/// @notice Position module for one Curve gauge (`CurveGaugesMetaBalanceAdapter`).
/// @dev Instance = gauge address widened to bytes32, verified against Curve's canonical on-chain state: the
///      GaugeController must know the gauge (`gauge_types` answers instead of reverting) and the gauge must
///      expose an LP token (`CurvePoolLib.gaugeLpToken`). Covers the staked LP leg: approve the pool LP to the
///      gauge, `deposit`, `withdraw`, and the CRV claim via the CRV Minter's `mint(gauge)` (the legacy 3pool
///      gauge has no `claim_rewards()`). The staked LP and CRV/extra rewards are valued by the gauge adapter
///      (`Staking` coin legs, `Rewards` legs). This is a separate position from `CurvePoolModule` (wallet LP):
///      the two legs have different coordinates and adapters, so one product spans two declared positions.
///      Amounts are unconstrained (empty conditions = allow-function).
contract CurveGaugeModule is IPositionModule {
    error InvalidInstance(bytes32 instance);

    bytes32 public constant MODULE_ID = keccak256("curve-gauges");

    /// @dev Mainnet CRV, the gauge minter reward token. Extra gauge reward tokens are valued by the adapter;
    ///      each one the gauge lists is also declared as a wallet asset (see `assets`).
    address public constant CRV = 0xD533a949740bb3306d119CC777fa900bA034cd52;

    /// @dev Reward-slot bound, mirroring `CurvePoolLib.MAX_COINS`: the adapter enumerates extra rewards over the
    ///      same window, and Vyper gauges size their reward arrays at 8.
    uint256 private constant MAX_REWARDS = 8;

    /// @dev Mainnet CRV Minter. `mint(gauge)` claims the gauge's accrued CRV to the caller.
    address public constant CRV_MINTER = 0xd061D61a4d941c39E5453435B6345Dc261C2fcE0;

    bytes4 private constant SEL_APPROVE = bytes4(keccak256("approve(address,uint256)"));
    bytes4 private constant SEL_DEPOSIT = bytes4(keccak256("deposit(uint256)"));
    bytes4 private constant SEL_WITHDRAW = bytes4(keccak256("withdraw(uint256)"));
    bytes4 private constant SEL_MINT = bytes4(keccak256("mint(address)"));

    /// @notice Meta adapter that values this module's positions.
    address public immutable ADAPTER;

    /// @notice Curve GaugeController that canonically registers gauges.
    address public immutable GAUGE_CONTROLLER;

    constructor(address adapter_, address gaugeController_) {
        ADAPTER = adapter_;
        GAUGE_CONTROLLER = gaugeController_;
    }

    /// @inheritdoc IPositionModule
    function moduleId() external pure returns (bytes32) {
        return MODULE_ID;
    }

    /// @inheritdoc IPositionModule
    function validate(bytes32 instance) external view {
        _gauge(instance);
    }

    /// @inheritdoc IPositionModule
    function permissions(bytes32 instance) external view returns (PermissionLeaf[] memory leaves) {
        address gauge = _gauge(instance);
        address lp = CurvePoolLib.gaugeLpToken(gauge);
        ConditionFlat[] memory unconstrained = new ConditionFlat[](0);

        leaves = new PermissionLeaf[](4);
        leaves[0] = PermissionLeaf({
            target: lp,
            selector: SEL_APPROVE,
            conditions: Cond.t2(Cond.equalTo(gauge), Cond.pass()),
            options: ExecutionOptions.None
        });
        leaves[1] = PermissionLeaf({
            target: gauge, selector: SEL_DEPOSIT, conditions: unconstrained, options: ExecutionOptions.None
        });
        leaves[2] = PermissionLeaf({
            target: gauge, selector: SEL_WITHDRAW, conditions: unconstrained, options: ExecutionOptions.None
        });
        leaves[3] = PermissionLeaf({
            target: CRV_MINTER,
            selector: SEL_MINT,
            conditions: Cond.t1(Cond.equalTo(gauge)),
            options: ExecutionOptions.None
        });
    }

    /// @inheritdoc IPositionModule
    function accounting(bytes32 instance) external view returns (Accounting memory) {
        return Accounting({
            adapter: ADAPTER, isMeta: true, coordinate: instance, assetFilter: address(0), legFilter: LegFilter.Both
        });
    }

    /// @inheritdoc IPositionModule
    /// @dev Strict: staked LP is the gauge's own `balanceOf`; unclaimed CRV is the same lower bound the gauge
    ///      adapter uses (`integrate_fraction − minter.minted`); extra rewards read `claimable_reward` per
    ///      listed token, enumerated exactly like `CurveGaugesMetaBalanceAdapter` — `reward_tokens(i)` up to
    ///      `MAX_REWARDS`, stopping at the first zero or absent slot, CRV skipped (accounted via the minter).
    ///      A gauge without the reward system ends that loop on a failed slot read: structural absence, not
    ///      unknown state. A listed token whose `claimable_reward` read FAILS is unknown, and unknown cannot
    ///      read as empty — the read reverts. Wallet-held LP also holds: `withdraw` mints it back into the
    ///      Safe, so the gauge cannot be dropped while the exit path's unstaked LP sits there. If any of
    ///      these reads fails, the position's state is UNKNOWN — the read reverts.
    function hasHolding(bytes32 instance, address account) external view returns (bool) {
        address gauge = _gauge(instance);
        if (IERC20BalanceMin(gauge).balanceOf(account) != 0) return true;
        address lp = CurvePoolLib.gaugeLpToken(gauge);
        if (lp != address(0) && IERC20BalanceMin(lp).balanceOf(account) != 0) return true;
        (bool okFrac, bytes memory fracRet) =
            gauge.staticcall(abi.encodeWithSelector(ICurveGaugeRewardsMin.integrate_fraction.selector, account));
        if (!okFrac || fracRet.length < 32) revert InvalidInstance(instance);
        (bool okMinted, bytes memory mintedRet) =
            CRV_MINTER.staticcall(abi.encodeWithSelector(ICurveMinterMin.minted.selector, account, gauge));
        if (!okMinted || mintedRet.length < 32) revert InvalidInstance(instance);
        if (abi.decode(fracRet, (uint256)) > abi.decode(mintedRet, (uint256))) return true;

        for (uint256 i; i < MAX_REWARDS; ++i) {
            address token = CurvePoolLib.rewardToken(gauge, i);
            if (token == address(0)) break;
            if (token == CRV) continue;
            (bool okClaim, bytes memory claimRet) = gauge.staticcall(
                abi.encodeWithSelector(ICurveGaugeClaimableRewardMin.claimable_reward.selector, account, token)
            );
            if (!okClaim || claimRet.length < 32) revert InvalidInstance(instance);
            if (abi.decode(claimRet, (uint256)) != 0) return true;
        }
        return false;
    }

    /// @inheritdoc IPositionModule
    /// @dev CRV, each extra reward token the gauge lists (priced or not), and the staked principal's assets: the
    ///      underlying pool's coins, or the LP token itself when the pool cannot be resolved, mirroring how
    ///      `CurveGaugesMetaBalanceAdapter` decomposes the staked leg. Listing them lets `fundNav` flag the NAV
    ///      incomplete when any of them has no price feed (the adapter silently drops such legs) and keeps every
    ///      reward under the `removePosition` balance guard. Duplicates are skipped.
    function assets(bytes32 instance) external view returns (address[] memory out) {
        address gauge = _gauge(instance);
        address lp = CurvePoolLib.gaugeLpToken(gauge);
        address pool = CurvePoolLib.getPool(lp);
        address[] memory principal;
        if (pool != address(0)) {
            principal = CurvePoolLib.getCoins(pool);
        } else {
            principal = new address[](1);
            principal[0] = lp;
        }

        address[] memory tmp = new address[](MAX_REWARDS + 1 + principal.length);
        uint256 n;
        tmp[n++] = CRV;
        for (uint256 i; i < MAX_REWARDS; ++i) {
            address token = CurvePoolLib.rewardToken(gauge, i);
            if (token == address(0)) break;
            n = _pushUnique(tmp, n, token);
        }
        for (uint256 i; i < principal.length; ++i) {
            n = _pushUnique(tmp, n, principal[i]);
        }
        out = new address[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = tmp[i];
        }
    }

    function _pushUnique(address[] memory list, uint256 n, address token) private pure returns (uint256) {
        for (uint256 i; i < n; ++i) {
            if (list[i] == token) return n;
        }
        list[n] = token;
        return n + 1;
    }

    /// @inheritdoc IPositionModule
    function receipts(bytes32 instance) external view returns (address[] memory out) {
        out = new address[](1);
        out[0] = _gauge(instance);
    }
    function leanKind() external pure returns (uint8) {
        return 0;
    }

    function _gauge(bytes32 instance) private view returns (address gauge) {
        if (uint256(instance) >> 160 != 0) revert InvalidInstance(instance);
        gauge = address(uint160(uint256(instance)));
        // `gauge_types` reverts for gauges the Curve DAO has not registered; a guarded staticcall maps that to
        // the module's own error rather than a raw Vyper raise.
        (bool ok, bytes memory ret) =
            GAUGE_CONTROLLER.staticcall(abi.encodeWithSelector(ICurveGaugeControllerMin.gauge_types.selector, gauge));
        if (!ok || ret.length < 32) revert InvalidInstance(instance);
        if (CurvePoolLib.gaugeLpToken(gauge) == address(0)) revert InvalidInstance(instance);
    }
}
