// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IKpkSharesSettlement {
    function decimals() external view returns (uint8);
    function totalSupply() external view returns (uint256);
    function assetDecimals(address asset) external view returns (uint8);
    function isApprovedAsset(address asset) external view returns (bool);
    function portfolioSafe() external view returns (address);
    function processRequests(
        uint256[] calldata approveRequests,
        uint256[] calldata rejectRequests,
        address asset,
        uint256 sharesPrice
    ) external;
}

interface IFundNavLean {
    function AVATAR() external view returns (address);
    function fundNavLean(address quoteAsset, uint8 quoteDecimals) external view returns (int256 value);
}


/// @notice Immutable NAV-gated forwarding point for a fund's kpkShares operator.
contract SettlementGuard {
    error ZeroAddress();
    error DeviationLimitTooHigh(uint256 requestedBps);
    error FundSafeMismatch(address fundConfigSafe, address operatorSafe);
    error OnlyOperatorSafe();
    error EmptyShareSupply();
    error NegativeFundNav(int256 navInAsset);
    error ZeroFundNav();
    error ZeroReferencePrice();
    error ZeroSubmittedPrice();
    error UnapprovedQuoteAsset(address asset);
    error PriceOutsideNavTolerance(uint256 price, uint256 referencePrice, uint256 maxDeviation);

    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_DEVIATION_BPS = 50;
    uint256 private constant NORMALIZED_PRICE = 1e8;

    IKpkSharesSettlement public immutable KPK_SHARES;
    IFundNavLean public immutable FUND_CONFIG;
    address public immutable OPERATOR_SAFE;
    uint256 public immutable MAX_DEVIATION_BPS_CONFIG;

    constructor(address kpkShares_, address fundConfig_, address operatorSafe_, uint256 maxDeviationBps_) {
        if (kpkShares_ == address(0) || fundConfig_ == address(0) || operatorSafe_ == address(0)) revert ZeroAddress();
        if (maxDeviationBps_ > MAX_DEVIATION_BPS) revert DeviationLimitTooHigh(maxDeviationBps_);
        IKpkSharesSettlement shares = IKpkSharesSettlement(kpkShares_);
        address fundSafe = shares.portfolioSafe();
        if (fundSafe == address(0)) revert ZeroAddress();
        address configuredFundSafe = IFundNavLean(fundConfig_).AVATAR();
        if (configuredFundSafe != fundSafe) revert FundSafeMismatch(configuredFundSafe, fundSafe);
        KPK_SHARES = shares;
        FUND_CONFIG = IFundNavLean(fundConfig_);
        OPERATOR_SAFE = operatorSafe_;
        MAX_DEVIATION_BPS_CONFIG = maxDeviationBps_;
    }

    /// @notice Check the submitted price against strict FundConfig NAV, then forward to kpkShares.
    function processRequests(
        uint256[] calldata approveRequests,
        uint256[] calldata rejectRequests,
        address asset,
        uint256 price
    ) external {
        if (msg.sender != OPERATOR_SAFE) revert OnlyOperatorSafe();

        if (!KPK_SHARES.isApprovedAsset(asset)) revert UnapprovedQuoteAsset(asset);
        uint256 supply = KPK_SHARES.totalSupply();
        if (supply == 0) revert EmptyShareSupply();
        // One scale for both sides: the NAV is denominated with the decimals kpkShares stored at admission,
        // the same value the reference-price division below uses.
        uint8 quoteDecimals = KPK_SHARES.assetDecimals(asset);
        int256 nav = FUND_CONFIG.fundNavLean(asset, quoteDecimals);
        if (nav < 0) revert NegativeFundNav(nav);
        if (nav == 0) revert ZeroFundNav();
        if (price == 0) revert ZeroSubmittedPrice();

        uint256 referencePrice = Math.mulDiv(
            uint256(nav), NORMALIZED_PRICE * (10 ** KPK_SHARES.decimals()),
            supply * (10 ** quoteDecimals)
        );
        if (referencePrice == 0) revert ZeroReferencePrice();
        uint256 deviation = price > referencePrice ? price - referencePrice : referencePrice - price;
        uint256 maxDeviation = Math.mulDiv(referencePrice, MAX_DEVIATION_BPS_CONFIG, BPS);
        if (deviation > maxDeviation) revert PriceOutsideNavTolerance(price, referencePrice, maxDeviation);
        KPK_SHARES.processRequests(approveRequests, rejectRequests, asset, price);
    }
}

