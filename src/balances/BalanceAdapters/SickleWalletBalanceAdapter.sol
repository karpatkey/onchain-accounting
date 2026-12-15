// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BalanceAdapterBase} from "../BalanceAdapterBase.sol";
import {IBalanceAdapter} from "../IBalanceAdapter.sol";
import {IPositionDescribable} from "../IPositionDescribable.sol";
import {IComputedLabelSegments} from "src/balances/IComputedLabelSegments.sol";
import {LabelLib} from "src/balances/LabelLib.sol";
import {ISickleFactory} from "src/balances/MetaBalanceAdapters/vfat/ISickleFactory.sol";
import {SickleLib} from "src/balances/MetaBalanceAdapters/vfat/SickleLib.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {ProtocolNames} from "src/utils/ProtocolNames.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

/// @title SickleWalletBalanceAdapter
/// @author KPK
/// @notice Reports the idle token balances an account keeps in its vfat Sickle: the Sickle's ERC20 balances of
///         every NAV-registered asset, plus its native balance under the ERC-7528 sentinel.
/// @dev **Why it exists.** A vfat deposit moves the account's tokens into its Sickle (a per-owner proxy the vfat
///      factory deploys), and anything a re-centre, a partial exit or a fee claim leaves behind stays there as plain
///      tokens. The Sickle LP adapters value only the LP positions, and {ERC20DefaultBalanceAdapter} reads only
///      `balanceOf(account)`, so without this adapter those tokens are priced by nobody. The default adapter is
///      deployed fleet-wide and immutable, so this is a separate plain adapter rather than a change to it.
///
///      **Holder resolution.** The Sickle is admitted only through {SickleLib.sickleOf}: the factory must map the
///      account to the Sickle AND the Sickle must name the account as its `owner()`. Any failure — no Sickle, a
///      factory or Sickle that does not answer, a one-sided claim — resolves to "no Sickle" and an empty result, so
///      a third party can never make this adapter report a balance the account does not own (under-report only).
///      The account's own balances are never read here: the default adapter already reports them, and reading them
///      twice would double-count. Querying a Sickle directly also yields nothing, because a Sickle has no Sickle of
///      its own; the default adapter reports its wallet in that case.
///
///      **Identity: the rows ARE wallet rows.** `protocolBrand`/`protocolId`/`protocolSubId` are all
///      `ProtocolIds.WALLET`, `positionId` is `abi.encode(asset)`, `positionKind` is `Wallet` — byte-for-byte the
///      default adapter's identity. This follows `docs/howto/position-identity-schema.md`: holder indirection is
///      resolution, not identity (the Sickle LP adapters emit rows indistinguishable from their base adapters'), and
///      rows sharing a reconciliation key are summed. A USDC balance split between the Safe and its Sickle is one
///      economic holding — "USDC in the wallet" — so it reconciles as one key whose amount is the sum. Provenance
///      stays visible through `balanceAdapter`, which is `address(this)` on every row. A separate slug would split
///      one holding into two keys whose only difference is which contract custodies the tokens.
///
///      **Asset set: the whole registry, not the default adapter's inclusion list.** The default adapter drops an
///      asset from its list when another adapter already reports the ACCOUNT's holding of it (a wallet-yield meta
///      adapter claiming wstETH, for example); that exclusion is account-scoped de-duplication. No adapter reads a
///      Sickle's token balances, so every registered asset held by the Sickle is reported by this adapter alone,
///      and every registered asset has a price feed, so `balance x price` is a correct valuation for each.
///
///      **Fail-open reads.** Each `balanceOf` goes through {StaticCallLib.safeUint}: a token that reverts, returns
///      short data or burns its gas ceiling contributes zero instead of reverting the NAV read. Unlike the default
///      adapter's raw call, the probe carries a fixed gas ceiling ({StaticCallLib.PROBE_GAS}), which a real
///      `balanceOf` never approaches; exceeding it under-reports that one asset.
contract SickleWalletBalanceAdapter is BalanceAdapterBase, IComputedLabelSegments {
    /// @notice The NAVCalculator whose asset registry selects and describes the reported assets.
    INAVCalculator public immutable NAV_CALCULATOR;

    /// @notice The vfat SickleFactory that maps an account to its Sickle.
    ISickleFactory public immutable SICKLE_FACTORY;

    /// @notice ERC-7528 sentinel for the native asset, as the NAV registry records it.
    address public constant NATIVE_ADDRESS = address(0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE);

    /// @param navCalculator_ NAVCalculator whose registered assets this adapter reports.
    /// @param sickleFactory_ vfat SickleFactory on this chain.
    constructor(address navCalculator_, address sickleFactory_) {
        AddressCheckLib.requireContract(navCalculator_, "NAVCalculator");
        AddressCheckLib.requireContract(sickleFactory_, "SickleFactory");
        NAV_CALCULATOR = INAVCalculator(navCalculator_);
        SICKLE_FACTORY = ISickleFactory(sickleFactory_);
    }

    /// @notice The Sickle whose idle balances count as `account`'s, or `address(0)` when none is admitted.
    function sickleOf(address account) external view returns (address) {
        return SickleLib.sickleOf(SICKLE_FACTORY, account);
    }

    //
    // IBalanceAdapter
    //

    /// @inheritdoc IBalanceAdapter
    /// @dev One `Wallet` row per registered asset the admitted Sickle holds a non-zero balance of. With a non-zero
    ///      `assetFilter`, at most that asset's row (nothing when it is not registered).
    function getAdapterPositions(address account, address assetFilter)
        external
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        address sickle = SickleLib.sickleOf(SICKLE_FACTORY, account);
        if (sickle == address(0)) return positions;

        if (assetFilter != address(0)) {
            (INAVCalculator.Asset memory info, bool found) = NAV_CALCULATOR.getRegisteredAsset(assetFilter);
            if (!found) return positions;
            uint256 amount = _balanceOf(sickle, assetFilter);
            if (amount == 0) return positions;
            positions = new INAVCalculator.PositionBalance[](1);
            positions[0] = _row(info, amount);
            return positions;
        }

        INAVCalculator.Asset[] memory assets = NAV_CALCULATOR.getRegisteredAssets();
        uint256[] memory amounts = _balancesOf(sickle, assets);
        uint256 count;
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] != 0) ++count;
        }
        positions = new INAVCalculator.PositionBalance[](count);
        uint256 k;
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] != 0) positions[k++] = _row(assets[i], amounts[i]);
        }
    }

    /// @inheritdoc IBalanceAdapter
    function getAdapterBalances(address account)
        external
        view
        returns (address[] memory assets, uint256[] memory amounts, bool[] memory isDebt)
    {
        address sickle = SickleLib.sickleOf(SICKLE_FACTORY, account);
        if (sickle == address(0)) return (assets, amounts, isDebt);

        INAVCalculator.Asset[] memory registered = NAV_CALCULATOR.getRegisteredAssets();
        uint256[] memory held = _balancesOf(sickle, registered);
        uint256 count;
        for (uint256 i; i < held.length; ++i) {
            if (held[i] != 0) ++count;
        }
        assets = new address[](count);
        amounts = new uint256[](count);
        isDebt = new bool[](count);
        uint256 k;
        for (uint256 i; i < held.length; ++i) {
            if (held[i] == 0) continue;
            assets[k] = registered[i].asset;
            amounts[k++] = held[i];
        }
    }

    /// @inheritdoc IBalanceAdapter
    function getAdapterBalanceForAsset(address account, address asset)
        external
        view
        returns (uint256 amount, bool isDebt)
    {
        if (asset == address(0) || !NAV_CALCULATOR.isAssetRegistered(asset)) return (0, false);
        address sickle = SickleLib.sickleOf(SICKLE_FACTORY, account);
        if (sickle == address(0)) return (0, false);
        return (_balanceOf(sickle, asset), false);
    }

    /// @inheritdoc IBalanceAdapter
    /// @dev Every registered asset: any of them may sit idle in a Sickle.
    function underlyingAssetsSupported() external view returns (address[] memory underlyingAssets) {
        INAVCalculator.Asset[] memory registered = NAV_CALCULATOR.getRegisteredAssets();
        underlyingAssets = new address[](registered.length);
        for (uint256 i; i < registered.length; ++i) {
            underlyingAssets[i] = registered[i].asset;
        }
    }

    //
    // IPositionDescribable
    //

    /// @inheritdoc IPositionDescribable
    /// @dev The rows carry the wallet identity, so they carry the wallet's display name too.
    function protocolName() external pure returns (string memory) {
        return ProtocolNames.WALLET;
    }

    /// @inheritdoc IPositionDescribable
    /// @dev Same breadcrumb as {ERC20DefaultBalanceAdapter}, so Sickle-held and Safe-held rows of one asset render
    ///      identically: `[symbol]`, or `["native"]` for the sentinel. Display-only, so it never reverts: anything
    ///      but a clean one-word address — an empty probe, a truncated buffer, dirty upper bits, a multi-word
    ///      coordinate from another adapter — answers `[]` rather than a label for a coordinate this adapter never
    ///      emitted.
    function positionLabels(bytes calldata positionId) external view override returns (string[] memory) {
        string memory leaf;
        if (positionId.length == 32) {
            uint256 raw = abi.decode(positionId, (uint256));
            if (raw >> 160 == 0) {
                address addr = address(uint160(raw));
                leaf = addr == NATIVE_ADDRESS ? "native" : LabelLib.symbol(addr, "");
            }
        }
        if (bytes(leaf).length == 0) return new string[](0);
        string[] memory out = new string[](1);
        out[0] = leaf;
        return out;
    }

    /// @inheritdoc IComputedLabelSegments
    /// @dev Bit 0: the only segment is the computed token symbol, as on the default adapter. Declared so
    ///      `AssetKindRegistry.setAdapterLabels` refuses a literal override that would stamp one frozen symbol onto
    ///      every asset this adapter reports.
    function computedLabelSegments() external pure override returns (uint256) {
        return 1;
    }

    /// @inheritdoc BalanceAdapterBase
    /// @dev Adds {IComputedLabelSegments}: the registry ERC-165-probes before reading the mask.
    function supportsInterface(bytes4 interfaceId) public pure override returns (bool) {
        return interfaceId == type(IComputedLabelSegments).interfaceId || super.supportsInterface(interfaceId);
    }

    //
    // Internal
    //

    /// @dev The Sickle's balance of each registered asset, index-aligned with `assets`.
    function _balancesOf(address sickle, INAVCalculator.Asset[] memory assets)
        private
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) {
            amounts[i] = _balanceOf(sickle, assets[i].asset);
        }
    }

    /// @dev Native under the sentinel; otherwise a bounded fail-open `balanceOf` that reads zero unless a full word
    ///      came back.
    function _balanceOf(address holder, address asset) private view returns (uint256 amount) {
        if (asset == NATIVE_ADDRESS) return holder.balance;
        (, amount) = StaticCallLib.safeUint(asset, abi.encodeCall(IERC20.balanceOf, (holder)));
    }

    /// @dev One credit `Wallet` row; field-by-field so the 11-field struct literal stays off the via_ir stack.
    function _row(INAVCalculator.Asset memory info, uint256 amount)
        private
        view
        returns (INAVCalculator.PositionBalance memory row)
    {
        row.balanceAsset = info;
        row.balanceAdapter = address(this);
        row.amount = amount;
        row.protocolBrand = ProtocolIds.WALLET;
        row.protocolId = ProtocolIds.WALLET;
        row.protocolSubId = ProtocolIds.WALLET;
        row.positionId = abi.encode(info.asset);
        row.positionKind = PositionKind.Wallet;
    }
}
