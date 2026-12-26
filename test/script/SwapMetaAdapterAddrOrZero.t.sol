// SPDX-License-Identifier: MIT
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {SwapMetaAdapter} from "../../script/manage/SwapMetaAdapter.s.sol";

contract SwapMetaAdapterHarness is SwapMetaAdapter {
    function addrOrZero(string memory json, string memory ptr) external view returns (address) {
        return _addrOrZero(json, ptr);
    }
}

/// @notice `plan()` reads every meta adapter's address from the deployments record and its `.pre-swap.json` copy.
///         The mainnet and Arbitrum records blank a disabled adapter as `""`; a reader that reverts on it makes
///         `plan()` revert on those chains before emitting any batch. JSON `null` and `YOUR_` placeholders must read
///         as absent too, so a hand-edited or future record cannot make `plan()` revert.
contract SwapMetaAdapterAddrOrZeroTest is Test {
    SwapMetaAdapterHarness internal h;

    // `Blanked` is the shape the real records hold (`1.json` / `42161.json` carry `RenzoRestakedEthWalletMeta: ""`).
    // `Disabled` (JSON null) and `Placeholder` (`YOUR_` prefix) guard hand-edited or future records.
    string internal constant RECORD = '{"balanceAdapters":{"Live":"0x00000000000000000000000000000000000000aA",'
        '"Blanked":"","Disabled":null,"Placeholder":"YOUR_ADAPTER_ADDRESS",'
        '"Zero":"0x0000000000000000000000000000000000000000"}}';

    function setUp() public {
        h = new SwapMetaAdapterHarness();
    }

    function test_missingKey_isZero() public view {
        assertEq(h.addrOrZero(RECORD, ".balanceAdapters.Absent"), address(0));
    }

    function test_emptyString_isZero() public view {
        assertEq(h.addrOrZero(RECORD, ".balanceAdapters.Blanked"), address(0));
    }

    function test_jsonNull_isZero() public view {
        assertEq(h.addrOrZero(RECORD, ".balanceAdapters.Disabled"), address(0));
    }

    function test_placeholder_isZero() public view {
        assertEq(h.addrOrZero(RECORD, ".balanceAdapters.Placeholder"), address(0));
        assertEq(h.addrOrZero(RECORD, ".balanceAdapters.Zero"), address(0));
    }

    function test_validAddress_decodes() public view {
        assertEq(h.addrOrZero(RECORD, ".balanceAdapters.Live"), address(0xaA));
    }

    /// @dev A malformed non-blank entry must still fail closed, not silently read as "absent".
    function test_malformedAddress_reverts() public {
        string memory bad = '{"balanceAdapters":{"Typo":"0x123"}}';
        vm.expectRevert();
        h.addrOrZero(bad, ".balanceAdapters.Typo");
    }
}
