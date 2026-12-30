// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {TwoFeedChainlinkPriceFeed} from "src/prices/TwoFeedChainlinkPriceFeed.sol";

/// @title syrupUSDG L2 Custom Price Oracle
/// @notice Returns the USD price of syrupUSDG on L2 as `(syrupUSDG/USDG) x (USDG/USD)` from the Chainlink
///         "SYRUPUSDG / USDG Exchange Rate" feed and the NAV's USDG/USD price.
/// @dev Thin {TwoFeedChainlinkPriceFeed} subclass, sibling of {syrupUSDC_L2_CustomPriceFeed}. The bridged L2 token has
///      no ERC-4626 `convertToAssets`, so the mainnet shape ({syrupUSDG_CustomPriceFeed}) does not apply. This is a
///      redemption rate, not a market price: a secondary-market discount or a Maple withdrawal queue is not reflected.
/// @author KPK
/* solhint-disable contract-name-camelcase */
contract syrupUSDG_L2_CustomPriceFeed is TwoFeedChainlinkPriceFeed {
    /// @param syrupUsdg_ The syrupUSDG token address.
    /// @param syrupUsdgToUsdgChainlink_ The syrupUSDG/USDG Chainlink exchange-rate feed.
    /// @param syrupUsdgToUsdgHeartbeat_ Staleness threshold (seconds) for that feed.
    /// @param nav_ The NAVCalculator proxy to read the base asset's USD price from.
    /// @param baseAsset_ The base asset (USDG) whose NAV-selected USD price scales the rate.
    constructor(
        address syrupUsdg_,
        address syrupUsdgToUsdgChainlink_,
        uint256 syrupUsdgToUsdgHeartbeat_,
        address nav_,
        address baseAsset_
    ) TwoFeedChainlinkPriceFeed(syrupUsdg_, syrupUsdgToUsdgChainlink_, syrupUsdgToUsdgHeartbeat_, nav_, baseAsset_) {}
}
