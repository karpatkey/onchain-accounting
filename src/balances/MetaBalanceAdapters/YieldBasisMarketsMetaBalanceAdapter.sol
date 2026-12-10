// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {MetaBalanceAdapter} from "../MetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {ERC4626RedeemLib} from "src/balances/ERC4626RedeemLib.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title Yield Basis Markets Meta Balance Adapter
/// @author KPK
/// @notice One immutable adapter for Yield Basis leveraged-liquidity tokens (LT, e.g. yb-WETH
///         `0x2B9c9f3BdcEb5d8E36a4704F08a78Fca53343cEa`). The instance coordinate is the LT address. Per LT it reports
///         up to TWO legs in the LT's asset (`ASSET_TOKEN`, e.g. WETH), sharing `positionId = abi.encode(lt)` and told
///         apart by `positionKind`:
///           - **wallet** LT: `Supplied`, `balanceOf(account) * pricePerShare / 1e18`;
///           - **gauge-staked** LT: `Staking`, the account's gauge shares converted to LT with the gauge's own
///             `previewRedeem`, then valued at the same `pricePerShare`.
/// @dev **Why `pricePerShare` and not `preview_withdraw`.** `pricePerShare()` is the LT's own "non-manipulatable fair
///      price per share": `total / supply_tokens` from `_calculate_values` at the oracle price (Curve `price_scale`
///      times the LT's aggregator), net of uncollected admin fees, with the staker rebase applied to the supply.
///      `preview_withdraw` instead prices a single-sided exit against the pool's current state: it moves with spot
///      and with position size, so a NAV that used it could be pushed either way inside a transaction. A withdraw
///      pays the same pro-rata share of `total`, so the two differ only by the exit's pool slippage and the
///      oracle-to-spot gap (measured on mainnet at block 26,599,516: `preview_withdraw` 0.21% ABOVE `pricePerShare`).
///      The reward token (YB) the gauge streams is not valued here; it is claimed and sold separately.
///
///      **Gauge shares are not 1:1 with LT.** The gauge (`LT.staker()`, an ERC-4626 over the LT) forfeits the LT
///      fees it would earn: the LT burns part of the staker's balance on every rebase (`token_reduction`), so the
///      gauge's `totalAssets` is the LT's `updated_balances()[1]`, not its stored `balanceOf`. Converting through
///      the gauge's `previewRedeem` (which reads that updated balance and rounds down) is what keeps the staked
///      leg from over-reporting by the not-yet-checkpointed reduction.
///
///      **Fail closed.** The gauge conversion goes through {ERC4626RedeemLib.redeemValue} (0 when unreadable, loud
///      on gas starvation). Every LT read (`ASSET_TOKEN`, `balanceOf`, `pricePerShare`, `staker`) is a plain
///      high-level call: a failure reverts the instance, which the base's metered per-instance isolation drops (an
///      under-report of that LT's legs) or surfaces as `InstanceGasExhausted` when the frame was starved.
contract YieldBasisMarketsMetaBalanceAdapter is MetaBalanceAdapter {
    /// @dev `pricePerShare` is asset per 1e18 LT.
    uint256 private constant PRICE_SCALE = 1e18;

    /// @param navCalculator_ The NAVCalculator contract for asset-registry access.
    constructor(address navCalculator_) MetaBalanceAdapter(navCalculator_) {}

    //
    // Valuation (public views, for monitoring and tests)
    //

    /// @notice Asset value of `account`'s LT held in the wallet.
    function walletValue(address lt, address account) public view returns (uint256) {
        if (account == address(0)) return 0;
        return _ltToAsset(lt, IYieldBasisLT(lt).balanceOf(account));
    }

    /// @notice Asset value of `account`'s LT staked in the LT's gauge; 0 with no gauge set.
    function stakedValue(address lt, address account) public view returns (uint256) {
        if (account == address(0)) return 0;
        address gauge = IYieldBasisLT(lt).staker();
        if (gauge == address(0)) return 0;
        uint256 gaugeShares = IYieldBasisLT(gauge).balanceOf(account);
        if (gaugeShares == 0) return 0;
        return _ltToAsset(lt, ERC4626RedeemLib.redeemValue(gauge, gaugeShares));
    }

    //
    // MetaBalanceAdapter hooks
    //

    /// @inheritdoc MetaBalanceAdapter
    /// @dev Up to two legs (wallet `Supplied`, gauge `Staking`) in the LT asset under `abi.encode(lt)`; zero legs are
    ///      omitted. Empty when the asset is filtered out or not registered on the NAV.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        address lt = _toAddress(instance);
        address asset = IYieldBasisLT(lt).ASSET_TOKEN();
        if (assetFilter != address(0) && assetFilter != asset) return positions;
        (INAVCalculator.Asset memory assetInfo, bool found) = _getAssetInfo(asset);
        if (!found) return positions;

        uint256 wallet = walletValue(lt, account);
        uint256 staked = stakedValue(lt, account);
        uint256 n = (wallet > 0 ? 1 : 0) + (staked > 0 ? 1 : 0);
        positions = new INAVCalculator.PositionBalance[](n);
        if (n == 0) return positions;
        bytes memory pid = _instancePositionId(instance);
        uint256 i;
        if (wallet > 0) positions[i++] = _leg(assetInfo, wallet, false, pid, PositionKind.Supplied);
        if (staked > 0) positions[i] = _leg(assetInfo, staked, false, pid, PositionKind.Staking);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        assets = new address[](1);
        assets[0] = IYieldBasisLT(_toAddress(instance)).ASSET_TOKEN();
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `["Market", <LT symbol>]` (e.g. `["Market", "yb-WETH"]`); the wallet and staked legs share it and are told
    ///      apart by `positionKind`. An unreadable symbol collapses to `["Market"]`.
    function positionLabels(bytes calldata pid) external view override returns (string[] memory) {
        return _addressLabels(pid, "Market", true);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.YIELD_BASIS;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.YIELD_BASIS;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.YIELD_BASIS_MARKETS;
    }

    /// @dev LT shares to asset at the LT's fair `pricePerShare`, rounded down.
    function _ltToAsset(address lt, uint256 shares) private view returns (uint256) {
        if (shares == 0) return 0;
        return Math.mulDiv(shares, IYieldBasisLT(lt).pricePerShare(), PRICE_SCALE);
    }
}

/// @notice Minimal read surface of a Yield Basis LT (and the ERC-20 `balanceOf` of its gauge).
interface IYieldBasisLT {
    /// @notice The LT's collateral asset (e.g. WETH); the unit of `pricePerShare`.
    function ASSET_TOKEN() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
    /// @notice Fair asset value of 1e18 LT at the oracle price, net of admin fees.
    function pricePerShare() external view returns (uint256);
    /// @notice The LT's gauge (set once by the LT admin); zero until set.
    function staker() external view returns (address);
}
