// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {AggregatorV3Interface} from "@chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @title RobinhoodEquityBinding
/// @notice Pre-broadcast check that a `RobinhoodEquity_<TICKER>` config entry's aggregator and token are the SAME
///         equity, both tied to the ticker in the config KEY.
/// @dev **The gap this closes.** `RobinhoodEquity_CustomPriceFeed` pins an aggregator and a token, and nothing on
///      chain relates the two: the constructor proves the aggregator is *an* aggregator and the token *an* ERC20,
///      and NAV registration only checks the feed's `underlyingAssetSupported()` against the asset it is registered
///      for — which the same wrong config supplies. {RateFeedGuard} compares the aggregator's `description()` with a
///      string from the SAME config entry, so a `RobinhoodEquity_SPY` block whose aggregator and guard agree with
///      each other but whose `underlyingAsset` points at another equity passes every check, deploys, registers, and
///      prices that equity at SPY's price with `stale = false`. This library derives both expectations from the
///      ticker instead, by exact string equality (never substring):
///      - the token's `symbol()` must equal `ticker`;
///      - the aggregator's `description()` must equal one of `"RH<ticker> / USD"`, `"Robinhood <ticker> / USD"` or
///        `"Robinhood <ticker>-USD"`.
/// @dev MEASURED on chain 4663 on 2026-12-09 via the public RPC `https://rpc.mainnet.chain.robinhood.com`, over the
///      26 live equity feeds (aggregators read through the deployed wrappers' `AGGREGATOR()`):
///      - every token's `symbol()` is the bare ticker (e.g. SPY token `0x117c…4C0C` reads `"SPY"`);
///      - the aggregators use THREE description formats: `RH<SYM> / USD` (TSLA, NVDA, MSFT, SPY, MU, AMD, USO, SNDK,
///        INTC), `Robinhood <SYM> / USD` (META, AAPL, AMZN, QQQ, MSTR, GME, PLTR, TSM, SPCX, CRCL, SLV, GOOGL, COIN,
///        BABA, ORCL) and `Robinhood <SYM>-USD` (SGOV, DELL).
///      A fourth format on a newly listed ticker fails this check by design: extend the list only after reading it on
///      chain.
/// @dev Every mismatch reverts with the expected and the actual value, so a failed run names the entry to fix.
library RobinhoodEquityBinding {
    /// @notice The ticker is empty, so no expectation can be formed (a config key of bare `RobinhoodEquity_`).
    error EquityTickerEmpty();

    /// @notice `aggregator` has no code or its `description()` reverted.
    error EquityAggregatorUnreadable(address aggregator);

    /// @notice `underlying` has no code or its `symbol()` reverted.
    error EquityUnderlyingUnreadable(address underlying);

    /// @notice The aggregator does not describe the config key's ticker in any of the three measured formats.
    error EquityAggregatorDescriptionMismatch(
        address aggregator, string expectedRh, string expectedRobinhood, string expectedRobinhoodDash, string actual
    );

    /// @notice The token's symbol is not the config key's ticker.
    error EquityUnderlyingSymbolMismatch(address underlying, string expected, string actual);

    /// @notice Reverts unless `aggregator` and `underlying` both belong to `ticker`.
    /// @param aggregator The entry's `equityUsdChainlinkAddress`.
    /// @param underlying The entry's `underlyingAsset`.
    /// @param ticker The config key suffix after `RobinhoodEquity_` (e.g. `SPY`).
    function check(address aggregator, address underlying, string memory ticker) internal view {
        if (bytes(ticker).length == 0) revert EquityTickerEmpty();

        string memory symbol = _symbol(underlying);
        if (keccak256(bytes(symbol)) != keccak256(bytes(ticker))) {
            revert EquityUnderlyingSymbolMismatch(underlying, ticker, symbol);
        }

        string memory rh = string.concat("RH", ticker, " / USD");
        string memory robinhood = string.concat("Robinhood ", ticker, " / USD");
        string memory robinhoodDash = string.concat("Robinhood ", ticker, "-USD");
        string memory description = _description(aggregator);
        bytes32 d = keccak256(bytes(description));
        if (d != keccak256(bytes(rh)) && d != keccak256(bytes(robinhood)) && d != keccak256(bytes(robinhoodDash))) {
            revert EquityAggregatorDescriptionMismatch(aggregator, rh, robinhood, robinhoodDash, description);
        }
    }

    /// @dev The `code.length` guard is required, not defensive: a high-level call that expects return data skips
    ///      solc's existence check, so against a code-less address it "succeeds" empty and the decode then reverts in
    ///      this frame, where `try`/`catch` cannot catch it and the run would stop with no reason.
    function _description(address aggregator) private view returns (string memory) {
        if (aggregator.code.length == 0) revert EquityAggregatorUnreadable(aggregator);
        try AggregatorV3Interface(aggregator).description() returns (string memory d) {
            return d;
        } catch {
            revert EquityAggregatorUnreadable(aggregator);
        }
    }

    /// @dev Same `code.length` guard as {_description}, for the same reason.
    function _symbol(address underlying) private view returns (string memory) {
        if (underlying.code.length == 0) revert EquityUnderlyingUnreadable(underlying);
        try IERC20Metadata(underlying).symbol() returns (string memory s) {
            return s;
        } catch {
            revert EquityUnderlyingUnreadable(underlying);
        }
    }
}
