// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {BaseCustomPriceFeed} from "src/prices/BaseCustomPriceFeed.sol";
import {OracleArgumentChecks} from "src/utils/OracleArgumentChecks.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";

/// @title rsETH Custom Price Oracle
/// @notice USD price of Kelp DAO's rsETH = `RsETHRateProvider.getLatestRate()` (ETH per rsETH, 18 dec) × the NAV's
///         ETH/USD price.
/// @dev Shared skeleton (base/USD via the NAV, staleness, decimals, the `rate × base/USD / 1e18` math) lives in
///      BaseCustomPriceFeed; this feed supplies the rsETH rate via `_rate()` and adds one staleness source.
///
///      **Kelp oracle pause → stale.** The rate provider returns Kelp's LRTOracle `rsETHPrice`. On an rsETH drop beyond
///      its price-change limit the LRTOracle pauses itself (and Kelp's deposit pool and withdrawal manager) and returns
///      WITHOUT storing the new price, so the rate stays frozen at the pre-drop value. While the oracle reports
///      `paused()` — or its pause state cannot be read — the feed reports `stale = true` and KEEPS the computed price
///      (ADR 0029: staleness flags, it never changes the value). Both `getLatestPrice` and `latestRoundData` apply it.
///      The flag keys on the `paused` bit, not price freshness: `unpause()` only clears the bit and `rsETHPrice` stays
///      frozen until `updateRSETHPrice()` runs, so in between the frozen rate reads fresh (mainnet: unpaused at block
///      25,101,232, first update at 25,101,236). LRTOracle stores no update timestamp, so this window is accepted
///      (owner decision, as for KelpWithdrawalQueueBalanceAdapter).
/// @author KPK
/* solhint-disable contract-name-camelcase */
contract rsETH_CustomPriceFeed is BaseCustomPriceFeed {
    /// @notice Kelp DAO Multi-Chain Rate Provider (rsETH/ETH rate).
    IRsETHRateProvider public immutable RATE_PROVIDER;

    /// @param rsEth_ The address of the rsETH token.
    /// @param rateProvider_ The address of the Kelp DAO Multi-Chain Rate Provider.
    /// @param nav_ The NAVCalculator proxy to read the base asset's USD price from.
    /// @param baseAsset_ The base asset (e.g. WETH) whose NAV-selected USD price scales the rate.
    constructor(address rsEth_, address rateProvider_, address nav_, address baseAsset_)
        BaseCustomPriceFeed(rsEth_, nav_, baseAsset_)
    {
        RATE_PROVIDER = IRsETHRateProvider(OracleArgumentChecks.assertNonZeroAddress(rateProvider_));
    }

    /// @inheritdoc BaseCustomPriceFeed
    /// @dev Stale also while Kelp's oracle is paused or its pause state is unreadable; the price is unchanged.
    function getLatestPrice() external view override returns (uint256 price, bool stale) {
        (price, stale,,,,) = _compute();
        if (!stale) stale = _oraclePausedOrUnreadable();
    }

    /// @inheritdoc BaseCustomPriceFeed
    /// @dev Same flag as {getLatestPrice}; as in the base, a stale read answers 0 (updatedAt is still the base leg's).
    function latestRoundData()
        external
        view
        override
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        uint256 price;
        bool stale;
        (price, stale, roundId, startedAt, updatedAt, answeredInRound) = _compute();
        if (!stale) stale = _oraclePausedOrUnreadable();
        answer = stale ? int256(0) : int256(price);
    }

    /// @inheritdoc BaseCustomPriceFeed
    function _rate() internal view override returns (uint256) {
        return RATE_PROVIDER.getLatestRate();
    }

    /// @notice True unless Kelp's LRTOracle is readable and reports `paused() == false`.
    /// @dev Resolves the oracle live through the provider (`rsETHPriceOracle()` → `paused()`), each read a bounded
    ///      `StaticCallLib.probeWord`, so this never reverts. A failed read, a short reply, a zero address or one with
    ///      bits above 160, or any non-zero `paused` word reads as paused. Only flags; never changes the price.
    function _oraclePausedOrUnreadable() private view returns (bool) {
        (, bool hasWord, uint256 word) =
            StaticCallLib.probeWord(address(RATE_PROVIDER), abi.encodeCall(IRsETHRateProvider.rsETHPriceOracle, ()));
        if (!hasWord || word == 0 || word >> 160 != 0) return true;
        (, hasWord, word) = StaticCallLib.probeWord(address(uint160(word)), abi.encodeCall(IKelpLRTOracle.paused, ()));
        return !hasWord || word != 0;
    }
}

interface IRsETHRateProvider {
    /// @notice Get the latest rate of rsETH in terms of ETH (18 decimals).
    function getLatestRate() external view returns (uint256);

    /// @notice Kelp's LRTOracle whose stored `rsETHPrice` the rate provider returns.
    function rsETHPriceOracle() external view returns (address);
}

interface IKelpLRTOracle {
    /// @notice True while the oracle is paused — set by itself on an rsETH drop beyond its price-change limit.
    function paused() external view returns (bool);
}
