// SPDX-License-Identifier: MIT
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ConfigReader} from "../utils/ConfigReader.sol";

/// @dev External wrapper so a revert inside the library surfaces as a call `expectRevert` can catch.
contract ConfigReaderHarness {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function readAddrOrZero(string memory json, string memory ptr) external view returns (address) {
        return ConfigReader.readAddrOrZero(VM, json, ptr);
    }

    function readAddrOrZeroIfMissing(string memory json, string memory ptr) external view returns (address) {
        return ConfigReader.readAddrOrZeroIfMissing(VM, json, ptr);
    }

    function readDeployedAdapterAddressOrZeroIfMissing(uint256 chainId, string memory name)
        external
        view
        returns (address)
    {
        return ConfigReader.readDeployedAdapterAddressOrZeroIfMissing(VM, chainId, "balanceAdapters", name);
    }
}

/// @notice Every deploy and manage script reads record addresses through `ConfigReader.readAddrOrZero`, and
///         `SwapMetaAdapter.plan()` reads both the record and its `.pre-swap.json` copy through it. The mainnet and
///         Arbitrum records blank a disabled adapter as `""`; a reader that reverts on a blank makes those scripts
///         revert before doing anything. Anything else that is not an address must revert: scripts act on a zero
///         (deploy again, skip a step), so reading a corrupt entry as absent would fail open.
contract ConfigReaderReadAddrOrZeroTest is Test {
    ConfigReaderHarness internal h;

    // `Blanked` is the shape the real records hold (`1.json` / `42161.json` carry `RenzoRestakedEthWalletMeta: ""`).
    // `Placeholder` (`YOUR_` prefix) is the template shape; `Null` is a hand edit no record writer produces.
    string internal constant RECORD = '{"balanceAdapters":{"Live":"0x00000000000000000000000000000000000000aA",'
        '"Blanked":"","Null":null,"Placeholder":"YOUR_ADAPTER_ADDRESS",'
        '"Zero":"0x0000000000000000000000000000000000000000"}}';

    function setUp() public {
        h = new ConfigReaderHarness();
    }

    function test_missingKey_isZero() public view {
        assertEq(h.readAddrOrZero(RECORD, ".balanceAdapters.Absent"), address(0));
    }

    function test_emptyString_isZero() public view {
        assertEq(h.readAddrOrZero(RECORD, ".balanceAdapters.Blanked"), address(0));
    }

    /// @dev `07` would skip the admin handoff of a proxy read as absent and still report success.
    function test_jsonNull_reverts() public {
        vm.expectRevert();
        h.readAddrOrZero(RECORD, ".balanceAdapters.Null");
    }

    function test_placeholder_isZero() public view {
        assertEq(h.readAddrOrZero(RECORD, ".balanceAdapters.Placeholder"), address(0));
        assertEq(h.readAddrOrZero(RECORD, ".balanceAdapters.Zero"), address(0));
    }

    function test_validAddress_decodes() public view {
        assertEq(h.readAddrOrZero(RECORD, ".balanceAdapters.Live"), address(0xaA));
    }

    /// @dev A malformed non-blank entry must still fail closed, not silently read as "absent".
    function test_malformedAddress_reverts() public {
        string memory bad = '{"balanceAdapters":{"Typo":"0x123"}}';
        vm.expectRevert();
        h.readAddrOrZero(bad, ".balanceAdapters.Typo");
    }

    /// @dev `07` reads the proxies this way: a recorded key that reads as zero is a redeploy that was not persisted,
    ///      and skipping its handoff would leave the deployer EOA admin while the script reports it stripped.
    function test_ifMissing_recordedBlankReverts() public {
        string[3] memory keys = ["Blanked", "Placeholder", "Zero"];
        for (uint256 i; i < keys.length; ++i) {
            string memory path = string.concat(".balanceAdapters.", keys[i]);
            vm.expectRevert(abi.encodeWithSelector(ConfigReader.RecordedAddressBlank.selector, path));
            h.readAddrOrZeroIfMissing(RECORD, path);
        }
    }

    function test_ifMissing_absentIsZeroAndAddressDecodes() public view {
        assertEq(h.readAddrOrZeroIfMissing(RECORD, ".balanceAdapters.Absent"), address(0));
        assertEq(h.readAddrOrZeroIfMissing(RECORD, ".balanceAdapters.Live"), address(0xaA));
    }

    /// @dev `06` reads enabled adapters this way, from the real deployments file of a chain: a reset-blanked key that
    ///      `04` never refilled reverts instead of leaving the adapter unregistered. A throwaway chain id keeps the
    ///      committed records untouched.
    function test_deployedAdapter_ifMissing_readsTheRecordFile() public {
        uint256 chainId = 4_294_967_291;
        string memory path =
            string.concat(vm.projectRoot(), "/script/config/deployments/", vm.toString(chainId), ".json");
        vm.writeFile(path, RECORD);
        // Read everything before asserting, so the file is removed even when an assertion fails: a stray record would
        // add a chain to every preflight tool that globs `deployments/`.
        bytes memory blankErr;
        try h.readDeployedAdapterAddressOrZeroIfMissing(chainId, "Blanked") {}
        catch (bytes memory err) {
            blankErr = err;
        }
        address absent = h.readDeployedAdapterAddressOrZeroIfMissing(chainId, "Absent");
        address live = h.readDeployedAdapterAddressOrZeroIfMissing(chainId, "Live");
        vm.removeFile(path);
        assertEq(
            blankErr, abi.encodeWithSelector(ConfigReader.RecordedAddressBlank.selector, ".balanceAdapters.Blanked")
        );
        assertEq(absent, address(0));
        assertEq(live, address(0xaA));
    }
}
