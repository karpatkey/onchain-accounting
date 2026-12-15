// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {AggregatorV3Interface} from "@chainlink/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

/// @notice The `RobinhoodEquity_CustomPriceFeed` getters {RobinhoodEquityBinding-checkDeployed} reads back.
/// @dev `AGGREGATOR()` is typed `AggregatorV3Interface` on the contract; it ABI-encodes as an address.
interface IRobinhoodEquityWrapper {
    function AGGREGATOR() external view returns (address);
    function UNDERLYING_ASSET() external view returns (address);
    function HEARTBEAT() external view returns (uint256);
    function MAX_HOLDOVER() external view returns (uint256);
}

/// @title RobinhoodEquityBinding
/// @notice Pre-broadcast check that a `RobinhoodEquity_<TICKER>` config entry's aggregator and token are the SAME
///         equity, both tied to the ticker in the config KEY, and that an already-deployed wrapper is the one the
///         config describes.
/// @dev **The gap this closes.** `RobinhoodEquity_CustomPriceFeed` pins an aggregator and a token, and nothing on
///      chain relates the two: the constructor proves the aggregator is *an* aggregator and the token *an* ERC20,
///      and NAV registration only checks the feed's `underlyingAssetSupported()` against the asset it is registered
///      for — which the same wrong config supplies. {RateFeedGuard} compares the aggregator's `description()` with a
///      string from the SAME config entry, so a `RobinhoodEquity_SPY` block whose aggregator and guard agree with
///      each other but whose `underlyingAsset` points at another equity passes every check, deploys, registers, and
///      prices that equity at SPY's price with `stale = false`. This library derives every expectation from the
///      ticker instead, by exact equality (never substring):
///      - the token must be the address PINNED for `ticker` in {pinnedToken}. A token's `symbol()` is
///        self-declared, so a lookalike ERC20 answering `"SPY"` would pass a symbol check alone; the pin is what
///        ties the ticker to Robinhood's token;
///      - the token's `symbol()` must equal `ticker` (redundant with the pin today; it catches a pin typo);
///      - the aggregator's `description()` must equal one of `"RH<ticker> / USD"`, `"Robinhood <ticker> / USD"` or
///        `"Robinhood <ticker>-USD"`.
/// @dev MEASURED on chain 4663 at block 134,190,221 (2026-12-09 21:00:08 UTC) via the public RPC
///      `https://rpc.mainnet.chain.robinhood.com`, by enumerating `getRegisteredAssets()` on the NAV proxy
///      `0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214` and each asset's `getPriceFeeds()`: 26 equity assets, each
///      priced by one deployed wrapper whose `UNDERLYING_ASSET()` equals the registered asset. For every one:
///      - the token's `symbol()` is the bare ticker, and the token answers the Robinhood-specific `oraclePaused()`
///        (`false` on all 26) and `uiMultiplier()`, which a generic lookalike ERC20 would not;
///      - all 26 tokens share one runtime codehash,
///        `0x6c1fdd40002dcb440c7fff6a84171404d279ccb057803b65826f7546acd65630` (re-read at block 134,199,119), so
///        the pinned set is one deployment family rather than 26 separate claims;
///      - the aggregators (read through each wrapper's `AGGREGATOR()`) use THREE description formats:
///        `RH<SYM> / USD` (TSLA, NVDA, MSFT, SPY, MU, AMD, USO, SNDK, INTC), `Robinhood <SYM> / USD` (META, AAPL,
///        AMZN, QQQ, MSTR, GME, PLTR, TSM, SPCX, CRCL, SLV, GOOGL, COIN, BABA, ORCL) and `Robinhood <SYM>-USD`
///        (SGOV, DELL).
///      A fourth description format on a newly listed ticker fails this check by design: extend the list only
///      after reading it on chain.
/// @dev Every mismatch reverts with the expected and the actual value, so a failed run names the entry to fix.
library RobinhoodEquityBinding {
    /// @notice The ticker is empty, so no expectation can be formed (a config key of bare `RobinhoodEquity_`).
    error EquityTickerEmpty();

    /// @notice `ticker` has no pinned token address in {pinnedToken}.
    error EquityTickerNotPinned(string ticker);

    /// @notice `underlying` is not the token address pinned for `ticker`.
    error EquityUnderlyingNotPinned(string ticker, address expected, address actual);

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

    /// @notice The deployed wrapper has no code, or its `field` getter reverted.
    error EquityDeployedWrapperUnreadable(address wrapper, string field);

    /// @notice The deployed wrapper's address-valued `field` differs from the config value.
    error EquityDeployedAddressMismatch(address wrapper, string field, address expected, address actual);

    /// @notice The deployed wrapper's numeric `field` differs from the config value.
    error EquityDeployedValueMismatch(address wrapper, string field, uint256 expected, uint256 actual);

    /// @notice Reverts unless `aggregator` and `underlying` both belong to `ticker`.
    /// @param aggregator The entry's `equityUsdChainlinkAddress`.
    /// @param underlying The entry's `underlyingAsset`.
    /// @param ticker The config key suffix after `RobinhoodEquity_` (e.g. `SPY`).
    function check(address aggregator, address underlying, string memory ticker) internal view {
        if (bytes(ticker).length == 0) revert EquityTickerEmpty();

        address pinned = pinnedToken(ticker);
        if (pinned == address(0)) revert EquityTickerNotPinned(ticker);
        if (underlying != pinned) revert EquityUnderlyingNotPinned(ticker, pinned, underlying);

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

    /// @notice Reverts unless the deployed `wrapper` was built from exactly these config values.
    /// @dev The config is what {check} vets, so a wrapper that no longer matches it — deployed from an older or
    ///      hand-edited entry — would otherwise skip every binding check while the deploy log reported it verified.
    function checkDeployed(
        address wrapper,
        address aggregator,
        address underlying,
        uint256 heartbeat,
        uint256 maxHoldover
    ) internal view {
        if (wrapper.code.length == 0) revert EquityDeployedWrapperUnreadable(wrapper, "code");
        IRobinhoodEquityWrapper w = IRobinhoodEquityWrapper(wrapper);

        address actualAggregator;
        try w.AGGREGATOR() returns (address a) {
            actualAggregator = a;
        } catch {
            revert EquityDeployedWrapperUnreadable(wrapper, "AGGREGATOR");
        }
        if (actualAggregator != aggregator) {
            revert EquityDeployedAddressMismatch(wrapper, "AGGREGATOR", aggregator, actualAggregator);
        }

        address actualUnderlying;
        try w.UNDERLYING_ASSET() returns (address u) {
            actualUnderlying = u;
        } catch {
            revert EquityDeployedWrapperUnreadable(wrapper, "UNDERLYING_ASSET");
        }
        if (actualUnderlying != underlying) {
            revert EquityDeployedAddressMismatch(wrapper, "UNDERLYING_ASSET", underlying, actualUnderlying);
        }

        uint256 actualHeartbeat;
        try w.HEARTBEAT() returns (uint256 h) {
            actualHeartbeat = h;
        } catch {
            revert EquityDeployedWrapperUnreadable(wrapper, "HEARTBEAT");
        }
        if (actualHeartbeat != heartbeat) {
            revert EquityDeployedValueMismatch(wrapper, "HEARTBEAT", heartbeat, actualHeartbeat);
        }

        uint256 actualMaxHoldover;
        try w.MAX_HOLDOVER() returns (uint256 m) {
            actualMaxHoldover = m;
        } catch {
            revert EquityDeployedWrapperUnreadable(wrapper, "MAX_HOLDOVER");
        }
        if (actualMaxHoldover != maxHoldover) {
            revert EquityDeployedValueMismatch(wrapper, "MAX_HOLDOVER", maxHoldover, actualMaxHoldover);
        }
    }

    /// @notice The Robinhood tokenised-equity ERC20 on chain 4663 for `ticker`, or `address(0)` if none is pinned.
    /// @dev MEASURED at block 134,190,221 (2026-12-09), see the library docstring. **To add a ticker:** measure it
    ///      on chain first — the token's `symbol()` is the ticker, it answers `oraclePaused()` and `uiMultiplier()`,
    ///      its runtime codehash is the family's (library docstring), and the aggregator that will price it describes
    ///      that ticker in one of the formats above; where a wrapper
    ///      already prices it on a live NAV, its `UNDERLYING_ASSET()` is that token — then add one line here and
    ///      record the block. Never derive the address from config: the pin exists to check the config.
    function pinnedToken(string memory ticker) internal pure returns (address) {
        bytes32 t = keccak256(bytes(ticker));
        if (t == keccak256("TSLA")) return 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;
        if (t == keccak256("NVDA")) return 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
        if (t == keccak256("MSFT")) return 0xe93237C50D904957Cf27E7B1133b510C669c2e74;
        if (t == keccak256("SPY")) return 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
        if (t == keccak256("MU")) return 0xfF080c8ce2E5feadaCa0Da81314Ae59D232d4afD;
        if (t == keccak256("AMD")) return 0x86923f96303D656E4aa86D9d42D1e57ad2023fdC;
        if (t == keccak256("USO")) return 0xa30FA36Db767ad9eD3f7a60fC79526fB4d56D344;
        if (t == keccak256("SNDK")) return 0xB90A19fF0Af67f7779afF50A882A9CfF42446400;
        if (t == keccak256("INTC")) return 0xc72b96e0E48ecd4DC75E1e45396e26300BC39681;
        if (t == keccak256("META")) return 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35;
        if (t == keccak256("AAPL")) return 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
        if (t == keccak256("AMZN")) return 0x12f190a9F9d7D37a250758b26824B97CE941bF54;
        if (t == keccak256("QQQ")) return 0xD5f3879160bc7c32ebb4dC785F8a4F505888de68;
        if (t == keccak256("MSTR")) return 0xec262a75e413fAfD0dF80480274532C79D42da09;
        if (t == keccak256("GME")) return 0x1b0E319c6A659F002271B69dB8A7df2F911c153E;
        if (t == keccak256("PLTR")) return 0x894E1EC2D74FFE5AEF8Dc8A9e84686acCB964F2A;
        if (t == keccak256("TSM")) return 0x58FfE4a942d3885bAa22D7520691F611EF09e7AA;
        if (t == keccak256("SPCX")) return 0x4a0E65A3EcceC6dBe60AE065F2e7bb85Fae35eEa;
        if (t == keccak256("CRCL")) return 0xdF0992E440dD0be65BD8439b609d6D4366bf1CB5;
        if (t == keccak256("SLV")) return 0x411eFb0E7f985935DAec3D4C3ebaEa0d0AD7D89f;
        if (t == keccak256("GOOGL")) return 0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3;
        if (t == keccak256("COIN")) return 0x6330D8C3178a418788dF01a47479c0ce7CCF450b;
        if (t == keccak256("BABA")) return 0xad25Ac6C84D497db898fa1E8387bf6Af3532a1c4;
        if (t == keccak256("ORCL")) return 0xb0992820E760d836549ba69BC7598b4af75dEE03;
        if (t == keccak256("SGOV")) return 0x92FD66527192E3e61d4DDd13322Aa222DE86F9B5;
        if (t == keccak256("DELL")) return 0x941AE714EC6D8130c7B75d67160Ca08f1e7d11Dd;
        return address(0);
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
