// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {MetaBalanceAdapter} from "../MetaBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {ERC4626RedeemLib} from "src/balances/ERC4626RedeemLib.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title Origin ARMs Meta Balance Adapter
/// @author KPK
/// @notice One immutable adapter for Origin Automated Redemption Manager LP shares (e.g. the WETH ARM
///         `0x68025A4615407993A680102b08a23A61D11C657C`, symbol `ARM-WETH`). The instance coordinate is the ARM address.
///         Per ARM it reports ONE leg: the account's HELD shares, `Supplied`, `isLocked = false`, valued in the ARM's
///         liquidity asset (`asset()`, e.g. WETH) as `previewRedeem(balanceOf(account))`.
/// @dev **Open redeem requests are not reported here.** `requestRedeem` moves the shares from the holder to the ARM
///      (they stay in `totalSupply` until the claim burns them), so a requester's `balanceOf` drops by exactly the
///      requested shares and this leg cannot double-count them. The ARM keeps no per-owner index of its requests, so
///      they are valued by {OriginARMWithdrawalQueueAssistedBalanceAdapter}, which caches the request ids.
///
///      **Pricing.** `previewRedeem == convertToAssets = shares * totalAssets / totalSupply`. `totalAssets` is the ARM's
///      liquidity asset, its base assets (stETH, wstETH, eETH, weETH) at the operator-set `crossPrice`, base assets in
///      the protocols' own withdrawal queues, and its lending-market shares, less accrued fees. It reads raw balances,
///      so a donation to the ARM raises the share price for every holder (the donor pays for it). A redeem is not
///      instant: `requestRedeem` fixes the assets at request time and pays `min(those, convertToAssets)` at claim.
///
///      **Fail closed.** The value goes through {ERC4626RedeemLib.redeemValue} (0 when unreadable, loud on gas
///      starvation). `asset()` and `balanceOf` are plain high-level calls: a failure reverts the instance, which the
///      base's metered per-instance isolation drops or surfaces as `InstanceGasExhausted` when starved.
contract OriginARMsMetaBalanceAdapter is MetaBalanceAdapter {
    /// @param navCalculator_ The NAVCalculator contract for asset-registry access.
    constructor(address navCalculator_) MetaBalanceAdapter(navCalculator_) {}

    /// @notice Liquidity-asset value of `account`'s held (not requested) ARM shares.
    /// @dev Zero shares short-circuit before `previewRedeem`: most accounts hold none, and every NAV read would
    ///      otherwise pay the ARM's quote path for a value that is 0 by construction.
    function heldValue(address arm, address account) public view returns (uint256) {
        if (account == address(0)) return 0;
        uint256 shares = IOriginARM(arm).balanceOf(account);
        if (shares == 0) return 0;
        return ERC4626RedeemLib.redeemValue(arm, shares);
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev One `Supplied` leg in the ARM's liquidity asset under `abi.encode(arm)`, or none when zero, filtered out,
    ///      or the asset is not registered on the NAV.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        address arm = _toAddress(instance);
        address asset = IOriginARM(arm).asset();
        if (assetFilter != address(0) && assetFilter != asset) return positions;
        (INAVCalculator.Asset memory assetInfo, bool found) = _getAssetInfo(asset);
        if (!found) return positions;

        uint256 held = heldValue(arm, account);
        if (held == 0) return positions;
        positions = new INAVCalculator.PositionBalance[](1);
        positions[0] = _leg(assetInfo, held, false, _instancePositionId(instance), PositionKind.Supplied);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        assets = new address[](1);
        assets[0] = IOriginARM(_toAddress(instance)).asset();
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `["ARM", <ARM symbol>]` (e.g. `["ARM", "ARM-WETH"]`); an unreadable symbol collapses to `["ARM"]`.
    function positionLabels(bytes calldata pid) external view override returns (string[] memory) {
        return _addressLabels(pid, "ARM", true);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.ORIGIN;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.ORIGIN;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.ORIGIN_ARMS;
    }
}

/// @notice Minimal read surface of an Origin ARM used for the held-share leg.
interface IOriginARM {
    /// @notice The ARM's liquidity asset (e.g. WETH); the unit of `previewRedeem`.
    function asset() external view returns (address);
    function balanceOf(address account) external view returns (uint256);
}
