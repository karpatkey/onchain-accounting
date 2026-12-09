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

/// @title RobinhoodEquityBinding unit tests (no fork)
/// @dev Description and symbol strings are the formats MEASURED on chain 4663 on 2026-12-09 (see the library).
contract RobinhoodEquityBindingTest is Test {
    Mock_DescribedAggregator internal spyAggregator;
    Mock_SymbolToken internal spyToken;
    Mock_SymbolToken internal qqqToken;

    function setUp() public {
        spyAggregator = new Mock_DescribedAggregator("RHSPY / USD");
        spyToken = new Mock_SymbolToken("SPY");
        qqqToken = new Mock_SymbolToken("QQQ");
    }

    /// @dev External so `vm.expectRevert` observes the revert: `check` is internal and would otherwise inline into
    ///      the test frame.
    function exposedCheck(address aggregator, address underlying, string memory ticker) external view {
        RobinhoodEquityBinding.check(aggregator, underlying, ticker);
    }

    function test_rhFormat_passes() public view {
        this.exposedCheck(address(spyAggregator), address(spyToken), "SPY");
    }

    function test_robinhoodSlashFormat_passes() public {
        Mock_DescribedAggregator meta = new Mock_DescribedAggregator("Robinhood META / USD");
        this.exposedCheck(address(meta), address(new Mock_SymbolToken("META")), "META");
    }

    function test_robinhoodDashFormat_passes() public {
        Mock_DescribedAggregator sgov = new Mock_DescribedAggregator("Robinhood SGOV-USD");
        this.exposedCheck(address(sgov), address(new Mock_SymbolToken("SGOV")), "SGOV");
    }

    /// @dev THE CASE RateFeedGuard cannot see: a SPY block whose aggregator and guard agree with each other, with
    ///      only `underlyingAsset` pointing at another equity. Deployed, it would price QQQ at SPY's price.
    function test_clonedSpyBlockWithAnotherUnderlying_reverts() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                RobinhoodEquityBinding.EquityUnderlyingSymbolMismatch.selector, address(qqqToken), "SPY", "QQQ"
            )
        );
        this.exposedCheck(address(spyAggregator), address(qqqToken), "SPY");
    }

    /// @dev Exact equality: a token whose symbol merely contains the ticker is not that ticker.
    function test_tickerSymbolMismatch_reverts() public {
        Mock_SymbolToken rhSpy = new Mock_SymbolToken("RHSPY");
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
        vm.expectRevert(
            abi.encodeWithSelector(RobinhoodEquityBinding.EquityUnderlyingUnreadable.selector, address(spyAggregator))
        );
        this.exposedCheck(address(spyAggregator), address(spyAggregator), "SPY");
    }

    function test_emptyTicker_reverts() public {
        vm.expectRevert(RobinhoodEquityBinding.EquityTickerEmpty.selector);
        this.exposedCheck(address(spyAggregator), address(spyToken), "");
    }
}
