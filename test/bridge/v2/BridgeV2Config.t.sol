// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {BridgeV2Config} from "script/utils/BridgeV2Config.sol";

/// @dev Not a fork test: pins the array-entry parsing contract of `BridgeV2Config` against fixture files written
///      into `script/config/bridge-v2/funds/` (the reader's real path) and removed afterwards. The malformed
///      entry must REVERT, never silently truncate the array: a valid prefix would otherwise pass validation and
///      the scripts would deploy or wire an incomplete topology.
contract BridgeV2ConfigParseTest is Test {
    address constant FUND = 0x1111111111111111111111111111111111111111;
    address constant GOVERNANCE = 0x2222222222222222222222222222222222222222;
    address constant TOKEN_A = 0x3333333333333333333333333333333333333333;
    address constant TOKEN_B = 0x4444444444444444444444444444444444444444;

    function test_validTwoRouteConfigParsesBothRoutes() public {
        _write("cfg-parse-valid", _routes(2));
        BridgeV2Config.FundConfig memory cfg = BridgeV2Config.readFundConfig(vm, "cfg-parse-valid");
        assertEq(cfg.routes.length, 2, "both routes parse");
        assertEq(cfg.routes[1].srcChainId, 42_161, "second route present");
        assertEq(cfg.routes[1].adapter, "Stargate", "second route fields intact");
        _remove("cfg-parse-valid");
    }

    function test_malformedRouteEntryRevertsInsteadOfTruncating() public {
        // the second entry exists but carries no numeric `srcChainId`: the count probe used to treat the read
        // failure as the array's end, silently dropping this route and the one after it
        //
        // asserted via a helper contract's external call, NOT `vm.expectRevert`: the reader's own probe loop
        // swallows per-index cheatcode reverts inside try/catch, and forge counts those swallowed reverts
        // against an active expectRevert, mismatching it.
        _write("cfg-parse-malformed", _routesMissingSrcChainIdOnSecond());
        ConfigReader reverter = new ConfigReader();
        try reverter.read("cfg-parse-malformed") {
            revert("expected readFundConfig to revert on the malformed entry, but it parsed");
        } catch (bytes memory reason) {
            assertEq(
                reason,
                abi.encodeWithSignature(
                    "Error(string)", ".routes[1]: malformed entry (missing or wrong-typed srcChainId)"
                ),
                "the malformed entry is rejected"
            );
        }
        _remove("cfg-parse-malformed");
    }

    function test_absentElementStillEndsTheArray() public {
        // a genuine array end is not an error: one entry parses as one route and validation passes
        _write("cfg-parse-short", _routes(1));
        BridgeV2Config.FundConfig memory cfg = BridgeV2Config.readFundConfig(vm, "cfg-parse-short");
        assertEq(cfg.routes.length, 1, "the valid prefix is the whole config");
        _remove("cfg-parse-short");
    }

    // -------------------------------------------------------------------------
    // Fixtures
    // -------------------------------------------------------------------------

    function _routes(uint256 count) internal view returns (string memory json) {
        json = string(
            abi.encodePacked(
                '{"fund":"',
                vm.toString(FUND),
                '","governance":"',
                vm.toString(GOVERNANCE),
                '","epochLength":3600,"chains":[1,42161],"routes":['
            )
        );
        for (uint256 i; i < count; ++i) {
            if (i != 0) json = string(abi.encodePacked(json, ","));
            // the (src, dst) pair alternates so every entry stays internally valid
            bool forward = i % 2 == 0;
            json = string(
                abi.encodePacked(
                    json,
                    '{"srcChainId":',
                    forward ? "1" : "42161",
                    ',"dstChainId":',
                    forward ? "42161" : "1",
                    ',"adapter":"',
                    forward ? "CCIP" : "Stargate",
                    '","asset":"USDC","srcToken":"',
                    forward ? vm.toString(TOKEN_A) : vm.toString(TOKEN_B),
                    '","dstToken":"',
                    forward ? vm.toString(TOKEN_B) : vm.toString(TOKEN_A),
                    '"}'
                )
            );
        }
        json = string(abi.encodePacked(json, "]}"));
    }

    function _routesMissingSrcChainIdOnSecond() internal view returns (string memory json) {
        json = string(
            abi.encodePacked(
                '{"fund":"',
                vm.toString(FUND),
                '","governance":"',
                vm.toString(GOVERNANCE),
                '","epochLength":3600,"chains":[1,42161],"routes":['
                '{"srcChainId":1,"dstChainId":42161,"adapter":"CCIP","asset":"USDC","srcToken":"',
                vm.toString(TOKEN_A),
                '","dstToken":"',
                vm.toString(TOKEN_B),
                '"},' '{"dstChainId":1,"adapter":"Stargate","asset":"USDC","srcToken":"',
                vm.toString(TOKEN_B),
                '","dstToken":"',
                vm.toString(TOKEN_A),
                '"}]}'
            )
        );
    }

    function _write(string memory name, string memory json) internal {
        vm.writeFile(string(abi.encodePacked("script/config/bridge-v2/funds/", name, ".json")), json);
    }

    function _remove(string memory name) internal {
        vm.removeFile(string(abi.encodePacked("script/config/bridge-v2/funds/", name, ".json")));
    }
}

/// @dev External-call seam for the malformed-entry test: `readFundConfig` is library-internal, and a `try`
///      needs an external call to catch the revert with its reason bytes.
contract ConfigReader {
    function read(string memory name) external view {
        BridgeV2Config.readFundConfig(Vm(address(uint160(uint256(keccak256("hevm cheat code"))))), name);
    }
}
