// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {DateTime} from "@chainlink/src/v0.8/vendor/DateTime.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

import {IComputedLabelSegments} from "src/balances/IComputedLabelSegments.sol";
import {LabelLib} from "src/balances/LabelLib.sol";
import {MetaBalanceAdapter} from "src/balances/MetaBalanceAdapter.sol";
import {DedupeLib} from "src/balances/MetaBalanceAdapters/DedupeLib.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {AddressCheckLib} from "src/utils/AddressCheckLib.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";

/// @title Morpho Midnight Markets Meta Balance Adapter
/// @author KPK
/// @notice One immutable adapter for an account's positions on Morpho Midnight, Morpho's fixed-rate, fixed-term
///         lending contract. The instance coordinate is the Midnight **market id**, which includes the maturity, so
///         every maturity is its own instance on NAVCalculator (ADR 0010).
/// @dev **Debt is reported at face value**: the units owed at maturity, which is also what repaying costs on any
///      earlier day. The interest of the whole term is therefore booked on the day of the borrow. ADR 0033 has the
///      reasons and the alternatives.
///
///      **Meant for borrowers.** Credit counts only up to what can be withdrawn at par now, so a loan made by the
///      account is understated until borrowers repay. Lending from a fund needs its own valuation decision first
///      (ADR 0033).
///
///      ⚠️ **Register each new maturity on NAVCalculator BEFORE the first borrow in it.** Until then the collateral
///      and the debt are both missing from the NAV while the borrowed cash is counted. An id whose market does not
///      exist yet reports nothing and does not revert, so it can be registered early.
contract MorphoMidnightMarketsMetaBalanceAdapter is MetaBalanceAdapter, IComputedLabelSegments {
    /// @notice The Midnight singleton (protocol-global).
    IMidnight public immutable MIDNIGHT;

    /// @dev A market can list 128 collaterals. Each symbol read may cost {LabelLib}'s 100k gas cap, and
    ///      NAVCalculator gives a whole label read 1M.
    uint256 private constant MAX_LABEL_COLLATERALS = 4;

    /// @param midnight_ The Midnight contract address.
    /// @param navCalculator_ The NAVCalculator contract for asset-registry access.
    constructor(address midnight_, address navCalculator_) MetaBalanceAdapter(navCalculator_) {
        AddressCheckLib.requireContract(midnight_, "Midnight");
        MIDNIGHT = IMidnight(midnight_);
    }

    /// @inheritdoc IComputedLabelSegments
    /// @dev Segment 1, the token pair and maturity. Segment 0 is a literal.
    function computedLabelSegments() external pure override returns (uint256 mask) {
        return 1 << 1;
    }

    /// @inheritdoc MetaBalanceAdapter
    function supportsInterface(bytes4 interfaceId) public pure override returns (bool) {
        return interfaceId == type(IComputedLabelSegments).interfaceId || super.supportsInterface(interfaceId);
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev One row per collateral held, then the credit or the debt (Midnight nets the two, so an account never has
    ///      both). The loan token can also be a collateral, which gives two rows in the same asset.
    function _instancePositions(address account, bytes32 instance, address assetFilter)
        internal
        view
        override
        returns (INAVCalculator.PositionBalance[] memory positions)
    {
        (uint128 storedCredit,,,, uint128 debt, uint128 collateralBitmap) = MIDNIGHT.position(instance, account);
        // Also the answer for a market that does not exist yet, on which `toMarket` would revert.
        if (storedCredit == 0 && debt == 0 && collateralBitmap == 0) return positions;

        IMidnight.Market memory market = MIDNIGHT.toMarket(instance);
        (INAVCalculator.Asset memory loanAsset, bool loanRegistered) = _getAssetInfo(market.loanToken);

        // A debt that cannot be reported must not leave its collateral standing alone. Checked on registration, not
        // on `assetFilter`: a filtered read is a projection, and no NAV figure is computed from one.
        if (debt != 0 && !loanRegistered) return positions;

        INAVCalculator.PositionBalance[] memory temp =
            new INAVCalculator.PositionBalance[](market.collateralParams.length + 2);
        uint256 count = _collateralLegs(temp, market, account, instance, collateralBitmap, assetFilter);

        if (loanRegistered && (assetFilter == address(0) || assetFilter == market.loanToken)) {
            bytes memory pid = _instancePositionId(instance);
            if (storedCredit > 0) {
                // The stored figure predates losses and fees taken since the account's last update.
                (uint256 credit,,) = MIDNIGHT.updatePositionView(market, instance, account);
                // Beyond the repaid units, credit is a claim that may have been bought below par.
                uint256 withdrawable = MIDNIGHT.withdrawable(instance);
                if (credit > withdrawable) credit = withdrawable;
                if (credit > 0) temp[count++] = _leg(loanAsset, credit, false, pid, PositionKind.Supplied);
            }
            if (debt > 0) temp[count++] = _leg(loanAsset, debt, true, pid, PositionKind.Borrowed);
        }

        positions = new INAVCalculator.PositionBalance[](count);
        for (uint256 i; i < count; ++i) {
            positions[i] = temp[i];
        }
    }

    /// @notice Writes one leg per eligible collateral the account holds into `legs`.
    /// @return count The number of legs written.
    function _collateralLegs(
        INAVCalculator.PositionBalance[] memory legs,
        IMidnight.Market memory market,
        address account,
        bytes32 instance,
        uint256 collateralBitmap,
        address assetFilter
    ) private view returns (uint256 count) {
        bytes memory pid = _instancePositionId(instance);
        for (uint256 i; i < market.collateralParams.length; ++i) {
            if (collateralBitmap & (1 << i) == 0) continue;
            // An unregistered collateral is left out, which understates.
            (INAVCalculator.Asset memory asset, bool eligible) =
                _eligible(market.collateralParams[i].token, assetFilter);
            if (!eligible) continue;
            legs[count++] = _leg(asset, MIDNIGHT.collateral(instance, account, i), false, pid, PositionKind.Collateral);
        }
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev The loan token, then each other collateral token. Empty for a market that does not exist yet.
    function _instanceAssets(bytes32 instance) internal view override returns (address[] memory assets) {
        if (MIDNIGHT.tickSpacing(instance) == 0) return assets;

        IMidnight.Market memory market = MIDNIGHT.toMarket(instance);
        address[] memory temp = new address[](market.collateralParams.length + 1);
        temp[0] = market.loanToken;
        uint256 count = 1;
        for (uint256 i; i < market.collateralParams.length; ++i) {
            address token = market.collateralParams[i].token;
            if (!DedupeLib.contains(temp, count, token)) temp[count++] = token;
        }

        assets = new address[](count);
        for (uint256 i; i < count; ++i) {
            assets[i] = temp[i];
        }
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev `["Midnight Market", "<collateral>[+<collateral>]/<loan> <maturity, UTC>"]`, e.g.
    ///      `"XAUt+USDT/USDT 2027-01-29"`: the maturity is what tells two markets of the same pair apart. Only the
    ///      category for a market that does not exist, and an empty array for a malformed positionId.
    function positionLabels(bytes calldata pid) external view override returns (string[] memory) {
        (bytes32 marketId, bool ok) = _pidWord(pid);
        if (!ok) return new string[](0);
        string memory leaf = "";
        try MIDNIGHT.toMarket(marketId) returns (IMidnight.Market memory market) {
            leaf = string.concat(
                _collateralSymbols(market.collateralParams),
                "/",
                LabelLib.symbol(market.loanToken, "?"),
                " ",
                _isoDate(market.maturity)
            );
        } catch {}
        return _labels("Midnight Market", leaf);
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolBrand() internal pure override returns (bytes32) {
        return ProtocolIds.MORPHO;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolId() internal pure override returns (bytes32) {
        return ProtocolIds.MORPHO;
    }

    /// @inheritdoc MetaBalanceAdapter
    function _protocolSubId() internal pure override returns (bytes32) {
        return ProtocolIds.MORPHO_MIDNIGHT_MARKETS;
    }

    /// @inheritdoc MetaBalanceAdapter
    /// @dev The instance is a raw bytes32 market id, not an address.
    function _instancePositionId(bytes32 instance) internal pure override returns (bytes memory) {
        return abi.encode(instance);
    }

    /// @notice Joins the collateral symbols with "+", ending in "+N more" past {MAX_LABEL_COLLATERALS}.
    function _collateralSymbols(IMidnight.CollateralParams[] memory params)
        private
        view
        returns (string memory symbols)
    {
        uint256 shown = params.length < MAX_LABEL_COLLATERALS ? params.length : MAX_LABEL_COLLATERALS;
        for (uint256 i; i < shown; ++i) {
            symbols = string.concat(symbols, i == 0 ? "" : "+", LabelLib.symbol(params[i].token, "?"));
        }
        if (params.length > shown) {
            symbols = string.concat(symbols, "+", Strings.toString(params.length - shown), " more");
        }
    }

    /// @notice Formats a timestamp as its UTC date, `YYYY-MM-DD`.
    /// @dev Midnight refuses a maturity more than 100 years ahead, so the year always has four digits.
    function _isoDate(uint256 timestamp) private pure returns (string memory) {
        DateTime._DateTime memory date = DateTime.parseTimestamp(timestamp);
        return string.concat(
            Strings.toString(date.year),
            date.month < 10 ? "-0" : "-",
            Strings.toString(date.month),
            date.day < 10 ? "-0" : "-",
            Strings.toString(date.day)
        );
    }
}

/// @notice The part of Morpho Midnight this adapter reads.
interface IMidnight {
    struct CollateralParams {
        address token;
        uint256 lltv;
        uint256 liquidationCursor;
        address oracle;
    }

    struct Market {
        uint256 chainId;
        address midnight;
        address loanToken;
        CollateralParams[] collateralParams;
        uint256 maturity;
        uint256 rcfThreshold;
        address enterGate;
        address liquidatorGate;
    }

    /// @notice An account's stored position. All zero when it has none or the market does not exist.
    /// @dev Bit `i` of `collateralBitmap` is set if and only if the account holds collateral `i`.
    function position(bytes32 id, address user)
        external
        view
        returns (
            uint128 credit,
            uint128 pendingFee,
            uint128 lastLossFactor,
            uint128 lastAccrual,
            uint128 debt,
            uint128 collateralBitmap
        );

    /// @notice The amount an account holds of the market's collateral number `index`.
    function collateral(bytes32 id, address user, uint256 index) external view returns (uint128);

    /// @notice The repaid units lenders can withdraw at par, shared by all of them.
    function withdrawable(bytes32 id) external view returns (uint128);

    /// @notice Zero if and only if the market does not exist.
    function tickSpacing(bytes32 id) external view returns (uint8);

    /// @notice The market behind an id. Reverts if it does not exist.
    function toMarket(bytes32 id) external view returns (Market memory);

    /// @notice The account's credit, pending fee and accrued fee after market losses and fees up to now.
    function updatePositionView(Market memory market, bytes32 id, address user)
        external
        view
        returns (uint128 newCredit, uint128 newPendingFee, uint128 accruedFee);
}
