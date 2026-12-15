// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {RobinhoodEquityBinding} from "script/utils/RobinhoodEquityBinding.sol";

contract Mock_DescribedAggregator {
    string public description;

    constructor(string memory description_) {
        description = description_;
    }
}

contract Mock_SymbolToken {
    string public symbol;

    constructor(string memory symbol_) {
        symbol = symbol_;
    }
}

/// @dev The four getters {RobinhoodEquityBinding-checkDeployed} reads back from a deployed wrapper.
contract Mock_EquityWrapper {
    address public AGGREGATOR;
    address public UNDERLYING_ASSET;
    uint256 public HEARTBEAT;
    uint256 public MAX_HOLDOVER;

    constructor(address aggregator, address underlying, uint256 heartbeat, uint256 maxHoldover) {
        AGGREGATOR = aggregator;
        UNDERLYING_ASSET = underlying;
        HEARTBEAT = heartbeat;
        MAX_HOLDOVER = maxHoldover;
    }
}

/// @title RobinhoodEquityBinding unit tests (no fork)
/// @dev Description and symbol strings are the formats MEASURED on chain 4663 on 2026-12-09 (see the library).
///      Tokens that must pass the pin are deployed AT their pinned address with `deployCodeTo`.
contract RobinhoodEquityBindingTest is Test {
    Mock_DescribedAggregator internal spyAggregator;
    Mock_SymbolToken internal spyToken;
    Mock_SymbolToken internal qqqToken;

    function setUp() public {
        spyAggregator = new Mock_DescribedAggregator("RHSPY / USD");
        spyToken = _tokenAtPin("SPY", "SPY");
        qqqToken = _tokenAtPin("QQQ", "QQQ");
    }

    function _tokenAtPin(string memory ticker, string memory symbol) internal returns (Mock_SymbolToken token) {
        address pinned = RobinhoodEquityBinding.pinnedToken(ticker);
        deployCodeTo("RobinhoodEquityBinding.t.sol:Mock_SymbolToken", abi.encode(symbol), pinned);
        token = Mock_SymbolToken(pinned);
    }

    /// @dev External so `vm.expectRevert` observes the revert: `check` is internal and would otherwise inline into
    ///      the test frame.
    function exposedCheck(address aggregator, address underlying, string memory ticker) external view {
        RobinhoodEquityBinding.check(aggregator, underlying, ticker);
    }

    function exposedCheckDeployed(
        address wrapper,
        address aggregator,
        address underlying,
        uint256 heartbeat,
        uint256 maxHoldover
    ) external view {
        RobinhoodEquityBinding.checkDeployed(wrapper, aggregator, underlying, heartbeat, maxHoldover);
    }

    function test_rhFormat_passes() public view {
        this.exposedCheck(address(spyAggregator), address(spyToken), "SPY");
    }

    function test_robinhoodSlashFormat_passes() public {
        Mock_DescribedAggregator meta = new Mock_DescribedAggregator("Robinhood META / USD");
        this.exposedCheck(address(meta), address(_tokenAtPin("META", "META")), "META");
    }

    function test_robinhoodDashFormat_passes() public {
        Mock_DescribedAggregator sgov = new Mock_DescribedAggregator("Robinhood SGOV-USD");
        this.exposedCheck(address(sgov), address(_tokenAtPin("SGOV", "SGOV")), "SGOV");
    }

    /// @dev THE CASE RateFeedGuard cannot see: a SPY block whose aggregator and guard agree with each other, with
    ///      only `underlyingAsset` pointing at another equity. Deployed, it would price QQQ at SPY's price.
    function test_clonedSpyBlockWithAnotherUnderlying_reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityUnderlyingNotPinned.selector, "SPY", address(spyToken), address(qqqToken)
            )
        );
        this.exposedCheck(address(spyAggregator), address(qqqToken), "SPY");
    }

    /// @dev Positive control for the pin: `symbol()` is self-declared, so a lookalike ERC20 answering "SPY" passes a
    ///      symbol check alone. Only the pinned address is SPY.
    function test_lookalikeTokenWithTheRightSymbol_reverts() public {
        Mock_SymbolToken lookalike = new Mock_SymbolToken("SPY");
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityUnderlyingNotPinned.selector, "SPY", address(spyToken), address(lookalike)
            )
        );
        this.exposedCheck(address(spyAggregator), address(lookalike), "SPY");
    }

    /// @dev An unmeasured ticker has no expectation to check against, so it is refused rather than waved through.
    function test_unpinnedTicker_reverts() public {
        Mock_DescribedAggregator xyz = new Mock_DescribedAggregator("RHXYZ / USD");
        Mock_SymbolToken xyzToken = new Mock_SymbolToken("XYZ");
        vm.expectRevert(abi.encodeWithSelector(RobinhoodEquityBinding.EquityTickerNotPinned.selector, "XYZ"));
        this.exposedCheck(address(xyz), address(xyzToken), "XYZ");
    }

    /// @dev Exact match on the ticker: the pin table is case-sensitive, like the config key it is read from.
    function test_pinnedToken_isExactMatch() public pure {
        assertEq(RobinhoodEquityBinding.pinnedToken("SPY"), 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C);
        assertEq(RobinhoodEquityBinding.pinnedToken("spy"), address(0));
        assertEq(RobinhoodEquityBinding.pinnedToken("SPYG"), address(0));
    }

    /// @dev Exact equality: the token at the pin whose symbol merely contains the ticker is not that ticker.
    function test_tickerSymbolMismatch_reverts() public {
        Mock_SymbolToken rhSpy = _tokenAtPin("SPY", "RHSPY");
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityUnderlyingSymbolMismatch.selector, address(rhSpy), "SPY", "RHSPY"
            )
        );
        this.exposedCheck(address(spyAggregator), address(rhSpy), "SPY");
    }

    /// @dev The reverse clone: the key and the token say QQQ, the aggregator is still SPY's.
    function test_descriptionNamingAnotherTicker_reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityAggregatorDescriptionMismatch.selector,
                address(spyAggregator),
                "RHQQQ / USD",
                "Robinhood QQQ / USD",
                "Robinhood QQQ-USD",
                "RHSPY / USD"
            )
        );
        this.exposedCheck(address(spyAggregator), address(qqqToken), "QQQ");
    }

    /// @dev Exact equality on the description too: a ticker that is a prefix of the described one does not match.
    function test_descriptionOfALongerTicker_reverts() public {
        Mock_DescribedAggregator spyg = new Mock_DescribedAggregator("Robinhood SPYG / USD");
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityAggregatorDescriptionMismatch.selector,
                address(spyg),
                "RHSPY / USD",
                "Robinhood SPY / USD",
                "Robinhood SPY-USD",
                "Robinhood SPYG / USD"
            )
        );
        this.exposedCheck(address(spyg), address(spyToken), "SPY");
    }

    function test_codelessAggregator_reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(RobinhoodEquityBinding.EquityAggregatorUnreadable.selector, address(0xdead))
        );
        this.exposedCheck(address(0xdead), address(spyToken), "SPY");
    }

    function test_tokenWithoutSymbol_reverts() public {
        vm.etch(address(spyToken), address(spyAggregator).code);
        vm.expectRevert(
            abi.encodeWithSelector(RobinhoodEquityBinding.EquityUnderlyingUnreadable.selector, address(spyToken))
        );
        this.exposedCheck(address(spyAggregator), address(spyToken), "SPY");
    }

    function test_codelessPinnedToken_reverts() public {
        vm.etch(address(spyToken), "");
        vm.expectRevert(
            abi.encodeWithSelector(RobinhoodEquityBinding.EquityUnderlyingUnreadable.selector, address(spyToken))
        );
        this.exposedCheck(address(spyAggregator), address(spyToken), "SPY");
    }

    function test_emptyTicker_reverts() public {
        vm.expectRevert(RobinhoodEquityBinding.EquityTickerEmpty.selector);
        this.exposedCheck(address(spyAggregator), address(spyToken), "");
    }

    // -----------------------------------------------------------------------------------------------------------
    // checkDeployed
    // -----------------------------------------------------------------------------------------------------------

    function _spyWrapper() internal returns (Mock_EquityWrapper) {
        return new Mock_EquityWrapper(address(spyAggregator), address(spyToken), 86_400, 432_000);
    }

    function test_checkDeployed_matchingWrapper_passes() public {
        this.exposedCheckDeployed(address(_spyWrapper()), address(spyAggregator), address(spyToken), 86_400, 432_000);
    }

    /// @dev A wrapper deployed from an older entry: the config now names the right aggregator, the live wrapper
    ///      still reads another one. The config-only check would pass; this must not.
    function test_checkDeployed_aggregatorMismatch_reverts() public {
        Mock_EquityWrapper wrapper = _spyWrapper();
        address configured = makeAddr("configuredAggregator");
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityDeployedAddressMismatch.selector,
                address(wrapper),
                "AGGREGATOR",
                configured,
                address(spyAggregator)
            )
        );
        this.exposedCheckDeployed(address(wrapper), configured, address(spyToken), 86_400, 432_000);
    }

    function test_checkDeployed_underlyingMismatch_reverts() public {
        Mock_EquityWrapper wrapper = _spyWrapper();
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityDeployedAddressMismatch.selector,
                address(wrapper),
                "UNDERLYING_ASSET",
                address(qqqToken),
                address(spyToken)
            )
        );
        this.exposedCheckDeployed(address(wrapper), address(spyAggregator), address(qqqToken), 86_400, 432_000);
    }

    function test_checkDeployed_heartbeatMismatch_reverts() public {
        Mock_EquityWrapper wrapper = _spyWrapper();
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityDeployedValueMismatch.selector,
                address(wrapper),
                "HEARTBEAT",
                uint256(3_600),
                uint256(86_400)
            )
        );
        this.exposedCheckDeployed(address(wrapper), address(spyAggregator), address(spyToken), 3_600, 432_000);
    }

    function test_checkDeployed_maxHoldoverMismatch_reverts() public {
        Mock_EquityWrapper wrapper = _spyWrapper();
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityDeployedValueMismatch.selector,
                address(wrapper),
                "MAX_HOLDOVER",
                uint256(518_400),
                uint256(432_000)
            )
        );
        this.exposedCheckDeployed(address(wrapper), address(spyAggregator), address(spyToken), 86_400, 518_400);
    }

    function test_checkDeployed_codelessWrapper_reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityDeployedWrapperUnreadable.selector, address(0xbeef), "code"
            )
        );
        this.exposedCheckDeployed(address(0xbeef), address(spyAggregator), address(spyToken), 86_400, 432_000);
    }

    /// @dev The deployment JSON pointing at something that is not a wrapper (here: the token) names the getter.
    function test_checkDeployed_notAWrapper_reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityDeployedWrapperUnreadable.selector, address(spyToken), "AGGREGATOR"
            )
        );
        this.exposedCheckDeployed(address(spyToken), address(spyAggregator), address(spyToken), 86_400, 432_000);
    }
}
