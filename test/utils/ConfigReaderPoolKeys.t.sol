// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ConfigReader} from "script/utils/ConfigReader.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";

/// @notice `06_Configure` registers Fables PoolKeys from config and checks each key's pool id, mapped to its
///         namespaced instance, against a governed instance, so a key decoded with two fields swapped would fail
///         that check for a correct config (or, worse, register a different pool). Members are written in a
///         different order per entry to prove the decode follows the names, not the position.
contract ConfigReaderPoolKeysTest is Test {
    function test_poolKeysDecodeByFieldName() public view {
        string memory json = '{"poolKeys":[{"currency0":"0x0000000000000000000000000000000000000001",'
            '"currency1":"0x0000000000000000000000000000000000000002","fee":8388608,"tickSpacing":60,'
            '"hooks":"0x00000000000000000000000000000000000000aA"},'
            '{"hooks":"0x00000000000000000000000000000000000000bB","tickSpacing":-10,"fee":3000,'
            '"currency1":"0x0000000000000000000000000000000000000004",'
            '"currency0":"0x0000000000000000000000000000000000000003"}]}';

        PoolKey[] memory keys = ConfigReader.decodePoolKeys(vm, json, ".poolKeys");

        assertEq(keys.length, 2);
        assertEq(
            keccak256(abi.encode(keys[0])),
            keccak256(abi.encode(PoolKey(address(1), address(2), 8_388_608, 60, address(0xaA))))
        );
        assertEq(
            keccak256(abi.encode(keys[1])),
            keccak256(abi.encode(PoolKey(address(3), address(4), 3000, -10, address(0xbB))))
        );
    }

    /// @dev forge returns a one-element `[*]` projection as the bare value, so a count taken from it reverts.
    function test_poolKeysDecodeSingleKey() public view {
        string memory json = '{"poolKeys":[{"currency0":"0x0000000000000000000000000000000000000001",'
            '"currency1":"0x0000000000000000000000000000000000000002","fee":500,"tickSpacing":-60,'
            '"hooks":"0x00000000000000000000000000000000000000aA"}]}';

        PoolKey[] memory keys = ConfigReader.decodePoolKeys(vm, json, ".poolKeys");

        assertEq(keys.length, 1);
        assertEq(
            keccak256(abi.encode(keys[0])),
            keccak256(abi.encode(PoolKey(address(1), address(2), 500, -60, address(0xaA))))
        );
    }

    function test_poolKeysDecodeEmptyArray() public view {
        PoolKey[] memory keys = ConfigReader.decodePoolKeys(vm, '{"poolKeys":[]}', ".poolKeys");

        assertEq(keys.length, 0);
    }

    /// @notice 16780216 truncates to 3000 and 16777276 to 60 as 24-bit values: a cast would turn a typo into a
    ///         different, valid-looking pool instead of an error.
    function test_poolKeysRejectOutOfRangeFee() public {
        vm.expectRevert(bytes(".poolKeys[0].fee: out of uint24 range"));
        this.decode(_oneKey("16780216", "60"));
    }

    function test_poolKeysRejectOutOfRangeTickSpacing() public {
        vm.expectRevert(bytes(".poolKeys[0].tickSpacing: out of int24 range"));
        this.decode(_oneKey("3000", "16777276"));
        vm.expectRevert(bytes(".poolKeys[0].tickSpacing: out of int24 range"));
        this.decode(_oneKey("3000", "-8388609"));
    }

    function test_poolKeysAcceptTheRangeBounds() public view {
        PoolKey[] memory keys = this.decode(_oneKey("16777215", "-8388608"));
        assertEq(keys[0].fee, type(uint24).max);
        assertEq(keys[0].tickSpacing, type(int24).min);
    }

    function decode(string memory json) external view returns (PoolKey[] memory) {
        return ConfigReader.decodePoolKeys(vm, json, ".poolKeys");
    }

    function _oneKey(string memory fee, string memory tickSpacing) internal pure returns (string memory) {
        return string.concat(
            '{"poolKeys":[{"currency0":"0x0000000000000000000000000000000000000001",',
            '"currency1":"0x0000000000000000000000000000000000000002","fee":',
            fee,
            ',"tickSpacing":',
            tickSpacing,
            ',"hooks":"0x00000000000000000000000000000000000000aA"}]}'
        );
    }
}
