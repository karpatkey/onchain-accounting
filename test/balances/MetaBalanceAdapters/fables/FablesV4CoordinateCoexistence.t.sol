// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {SuperTest} from "test/SuperTest.sol";
import {IBalances} from "src/balances/IBalances.sol";
import {
    FablesSickleRangesMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/vfat/FablesSickleRangesMetaBalanceAdapter.sol";
import {
    UniswapV4SicklePoolsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/vfat/UniswapV4SicklePoolsMetaBalanceAdapter.sol";
import {FablesRangeIndex} from "src/balances/MetaBalanceAdapters/fables/FablesRangeIndex.sol";
import {V4PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {MockV4PoolManager} from "test/balances/MetaBalanceAdapters/fables/FablesMocks.sol";
import {MockSickleFactory} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @title Fables and Uniswap V4 govern the same pool on one NAV
/// @author KPK
/// @notice NAVCalculator lets one adapter claim a coordinate. A Fables pool's hook does not block direct
///         PositionManager liquidity, so the Uniswap V4 adapter (raw pool id) and the Fables adapter must both be
///         able to govern it. The Fables instance is namespaced for exactly that; this runs it through the real
///         claim map rather than asserting two hashes differ.
contract FablesV4CoordinateCoexistenceTest is SuperTest {
    function setUp() public {
        setupAll();
    }

    function _one(bytes32 v) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = v;
    }

    function test_v4AndFablesGovernTheSamePool() public {
        MockV4PoolManager pm = new MockV4PoolManager();
        MockSickleFactory factory = new MockSickleFactory();
        FablesRangeIndex rangeIndex = new FablesRangeIndex(address(factory));
        FablesSickleRangesMetaBalanceAdapter fables =
            new FablesSickleRangesMetaBalanceAdapter(address(pm), address(rangeIndex), address(factory), address(nav));
        // Only the claim map is under test, so any contract stands in for the V4 adapter's PositionManager; its
        // index must still be a v2 V4PositionIndex bound to that same PositionManager, or the constructor refuses it.
        V4PositionIndex positionIndex = new V4PositionIndex(address(pm), address(factory));
        UniswapV4SicklePoolsMetaBalanceAdapter v4 = new UniswapV4SicklePoolsMetaBalanceAdapter(
            address(pm), address(pm), address(positionIndex), address(nav), address(factory)
        );

        PoolKey memory key = PoolKey({
            currency0: address(0), currency1: address(0xBEEF), fee: 8_388_608, tickSpacing: 10, hooks: address(0x2080)
        });
        bytes32 poolId = keccak256(abi.encode(key));

        vm.startPrank(navCalculatorManager);
        nav.addMetaBalanceAdapter(address(v4), _one(poolId));
        nav.addMetaBalanceAdapter(address(fables), _one(fables.instanceOf(poolId)));
        vm.stopPrank();

        assertEq(nav.getMetaInstances(address(v4))[0], poolId, "V4 governs the raw pool id");
        assertEq(nav.getMetaInstances(address(fables))[0], fables.instanceOf(poolId), "Fables governs the same pool");

        // The un-namespaced coordinate is exactly what used to collide.
        vm.prank(navCalculatorManager);
        vm.expectRevert(
            abi.encodeWithSelector(IBalances.MetaInstanceClaimedByAnotherAdapter.selector, poolId, address(v4))
        );
        nav.addMetaInstances(address(fables), _one(poolId));
    }
}
