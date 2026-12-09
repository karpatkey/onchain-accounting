// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {SwapMetaAdapter, INavAdmin} from "script/manage/SwapMetaAdapter.s.sol";
import {SafeTxBuilder} from "script/utils/SafeTxBuilder.sol";
import {ConfigReader} from "script/utils/ConfigReader.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {IPoolKeyRegistry} from "src/balances/MetaBalanceAdapters/uniswap/v4/IPoolKeyRegistry.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";

/// @dev The slice of NAVCalculator `SwapMetaAdapter` drives: registration flags and per-adapter instance sets.
contract MockSwapNAV {
    mapping(address => bool) public isAdapterRegistered;
    mapping(address => bytes32[]) internal _sets;

    function seed(address adapter, bytes32[] calldata instances) external {
        isAdapterRegistered[adapter] = true;
        _sets[adapter] = instances;
    }

    function getMetaInstances(address adapter) external view returns (bytes32[] memory) {
        return _sets[adapter];
    }

    function removeMetaInstances(address adapter, bytes32[] calldata) external {
        delete _sets[adapter];
    }

    function removeBalanceAdapters(address[] calldata adapters) external {
        for (uint256 i; i < adapters.length; ++i) {
            isAdapterRegistered[adapters[i]] = false;
            delete _sets[adapters[i]];
        }
    }

    function addMetaBalanceAdapter(address adapter, bytes32[] calldata instances) external {
        isAdapterRegistered[adapter] = true;
        _sets[adapter] = instances;
    }

    function hasRole(bytes32, address) external pure returns (bool) {
        return true;
    }
}

/// @dev A meta adapter whose `underlyingAssetsSupportedForInstances` behaves like the V4 family when `keyed`: an
///      instance yields its key's two currencies only once its PoolKey is registered here. Unkeyed, it answers
///      from a fixed per-instance asset table, like every other meta adapter.
contract MockSwapMetaAdapter is IERC165 {
    address public NAV_CALCULATOR;
    bool public keyed;
    mapping(bytes32 => PoolKey) internal _keys;
    mapping(bytes32 => bool) internal _registered;
    mapping(bytes32 => address) public fixedAsset;
    uint256 public registerCalls;

    constructor(address nav, bool keyed_) {
        NAV_CALCULATOR = nav;
        keyed = keyed_;
    }

    function supportsInterface(bytes4 id) external view returns (bool) {
        if (id == type(IPoolKeyRegistry).interfaceId) return keyed;
        return id == type(IMetaBalanceAdapter).interfaceId || id == type(IERC165).interfaceId;
    }

    function protocolName() external pure returns (string memory) {
        return "Mock";
    }

    function setFixedAsset(bytes32 instance, address asset) external {
        fixedAsset[instance] = asset;
    }

    function registerPoolKeys(PoolKey[] calldata keys) external {
        ++registerCalls;
        for (uint256 i; i < keys.length; ++i) {
            bytes32 id = keccak256(abi.encode(keys[i]));
            if (_registered[id]) continue;
            _keys[id] = keys[i];
            _registered[id] = true;
        }
    }

    function poolKeyOf(bytes32 instance) external view returns (PoolKey memory key, bool registered) {
        return (_keys[instance], _registered[instance]);
    }

    function underlyingAssetsSupportedForInstances(bytes32[] calldata instances)
        external
        view
        returns (address[] memory out)
    {
        address[] memory acc = new address[](instances.length * 2);
        uint256 n;
        for (uint256 i; i < instances.length; ++i) {
            if (keyed) {
                if (!_registered[instances[i]]) continue;
                acc[n++] = _keys[instances[i]].currency0;
                acc[n++] = _keys[instances[i]].currency1;
            } else if (fixedAsset[instances[i]] != address(0)) {
                acc[n++] = fixedAsset[instances[i]];
            }
        }
        out = new address[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = acc[i];
        }
    }
}

/// @dev Exposes the per-pair body of `plan()` so it can be exercised without the per-chain config files.
contract SwapMetaAdapterHarness is SwapMetaAdapter {
    function planSwap(address nav, address old, address newA)
        external
        returns (SafeTxBuilder.Transaction[] memory batch, uint256 k, uint256 carried)
    {
        batch = new SafeTxBuilder.Transaction[](4);
        (k, carried) = _planSwap(INavAdmin(nav), nav, old, newA, batch, 0);
    }
}

/// @title SwapMetaAdapterTest
/// @notice A V4-keyed successor is seeded with the predecessor's PoolKeys before the identity check, in both the
///         EOA path (`run`) and the Safe-batch path (`plan`); every other pair swaps exactly as before.
contract SwapMetaAdapterTest is Test {
    /// @dev Fixed addresses: `run()` reads them from the process-wide environment, and every test here sets the
    ///      same values, so tests running in parallel cannot race each other's `vm.setEnv`.
    address internal constant OLD = address(0x01D0000000000000000000000000000000000001);
    address internal constant NEW = address(0x0e10000000000000000000000000000000000002);

    address internal constant USDG = address(0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168);
    address internal constant WETH = address(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);

    MockSwapNAV internal nav;
    SwapMetaAdapterHarness internal script;
    PoolKey internal keyA;
    PoolKey internal keyB;

    function setUp() public {
        vm.chainId(1);
        address navAddr = ConfigReader.readDeployedAddress(vm, 1, "NAVCalculatorProxy");
        deployCodeTo("SwapMetaAdapter.t.sol:MockSwapNAV", navAddr);
        nav = MockSwapNAV(navAddr);
        script = new SwapMetaAdapterHarness();

        keyA = PoolKey({currency0: address(0), currency1: USDG, fee: 500, tickSpacing: 10, hooks: address(0)});
        keyB = PoolKey({currency0: USDG, currency1: WETH, fee: 3000, tickSpacing: 60, hooks: address(0)});
    }

    function _deploy(bool keyed) internal {
        deployCodeTo("SwapMetaAdapter.t.sol:MockSwapMetaAdapter", abi.encode(address(nav), keyed), OLD);
        deployCodeTo("SwapMetaAdapter.t.sol:MockSwapMetaAdapter", abi.encode(address(nav), keyed), NEW);
        vm.setEnv("OLD_ADAPTER", vm.toString(OLD));
        vm.setEnv("NEW_ADAPTER", vm.toString(NEW));
    }

    /// @dev Registers both keys on the predecessor and registers it on the NAV with their two instances.
    function _keyedPredecessor() internal returns (bytes32[] memory set) {
        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = keyA;
        keys[1] = keyB;
        MockSwapMetaAdapter(OLD).registerPoolKeys(keys);
        set = new bytes32[](2);
        set[0] = keccak256(abi.encode(keyA));
        set[1] = keccak256(abi.encode(keyB));
        nav.seed(OLD, set);
    }

    function _assertSeeded(bytes32[] memory set) internal view {
        for (uint256 i; i < set.length; ++i) {
            (PoolKey memory got, bool registered) = MockSwapMetaAdapter(NEW).poolKeyOf(set[i]);
            (PoolKey memory want,) = MockSwapMetaAdapter(OLD).poolKeyOf(set[i]);
            assertTrue(registered, "successor seeded with the predecessor's key");
            assertEq(keccak256(abi.encode(got)), keccak256(abi.encode(want)), "same preimage");
        }
    }

    // ── run() ─────────────────────────────────────────────────────────────────────────────────────────────────

    /// @notice The defect: an unseeded V4 successor reports no assets, so the identity check refused a genuine
    ///         same-protocol swap. With seeding the swap completes and the successor can value every instance.
    function test_run_keyedPredecessor_seedsEmptySuccessorAndSwaps() public {
        _deploy(true);
        bytes32[] memory set = _keyedPredecessor();

        script.run();

        _assertSeeded(set);
        assertEq(MockSwapMetaAdapter(NEW).registerCalls(), 1, "one registerPoolKeys call");
        assertTrue(nav.isAdapterRegistered(NEW), "successor registered");
        assertFalse(nav.isAdapterRegistered(OLD), "predecessor deregistered");
        assertEq(nav.getMetaInstances(NEW).length, 2, "instance set carried");
    }

    /// @notice Only keys the successor lacks are sent; an already-seeded instance is not re-submitted.
    function test_run_partiallySeededSuccessor_sendsOnlyTheMissingKey() public {
        _deploy(true);
        bytes32[] memory set = _keyedPredecessor();
        PoolKey[] memory one = new PoolKey[](1);
        one[0] = keyA;
        MockSwapMetaAdapter(NEW).registerPoolKeys(one);

        script.run();

        _assertSeeded(set);
        assertEq(MockSwapMetaAdapter(NEW).registerCalls(), 2, "the pre-seed plus one seeding call");
    }

    /// @notice A fully seeded successor triggers no registration call at all.
    function test_run_fullySeededSuccessor_sendsNothing() public {
        _deploy(true);
        _keyedPredecessor();
        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = keyA;
        keys[1] = keyB;
        MockSwapMetaAdapter(NEW).registerPoolKeys(keys);

        script.run();

        assertEq(MockSwapMetaAdapter(NEW).registerCalls(), 1, "only the pre-seed");
    }

    /// @notice Non-registry adapters are untouched: a matching pair swaps, a mismatched pair still reverts
    ///         `AdapterMismatch`, and nothing is registered on either.
    function test_run_nonRegistryPair_unchanged() public {
        _deploy(false);
        bytes32[] memory set = new bytes32[](1);
        set[0] = bytes32(uint256(7));
        nav.seed(OLD, set);
        MockSwapMetaAdapter(OLD).setFixedAsset(set[0], USDG);
        MockSwapMetaAdapter(NEW).setFixedAsset(set[0], WETH);

        vm.expectRevert(abi.encodeWithSelector(SwapMetaAdapter.AdapterMismatch.selector, OLD, NEW));
        script.run();

        MockSwapMetaAdapter(NEW).setFixedAsset(set[0], USDG);
        script.run();
        assertTrue(nav.isAdapterRegistered(NEW));
        assertEq(MockSwapMetaAdapter(NEW).registerCalls(), 0, "no seeding on a non-registry pair");
    }

    /// @notice Seeding needs BOTH ends to advertise the registry: a keyed predecessor paired with a successor that
    ///         does not is not seeded, so the identity check sees the real mismatch and refuses.
    function test_run_onlyPredecessorIsRegistry_notSeeded() public {
        _deploy(true);
        bytes32[] memory set = _keyedPredecessor();
        deployCodeTo("SwapMetaAdapter.t.sol:MockSwapMetaAdapter", abi.encode(address(nav), false), NEW);
        MockSwapMetaAdapter(NEW).setFixedAsset(set[0], USDG);

        vm.expectRevert(abi.encodeWithSelector(SwapMetaAdapter.AdapterMismatch.selector, OLD, NEW));
        script.run();
    }

    // ── plan() ────────────────────────────────────────────────────────────────────────────────────────────────

    /// @notice The Safe batch carries the seeding call FIRST, targeted at the successor with exactly the missing
    ///         keys, followed by the unchanged three swap calls; the identity check passed against the seeded state.
    function test_plan_keyedPredecessor_batchSeedsSuccessorFirst() public {
        _deploy(true);
        bytes32[] memory set = _keyedPredecessor();

        (SafeTxBuilder.Transaction[] memory batch, uint256 k, uint256 carried) = script.planSwap(address(nav), OLD, NEW);

        assertEq(k, 4, "registerPoolKeys + removeMetaInstances + removeBalanceAdapters + addMetaBalanceAdapter");
        assertEq(carried, 2);
        assertEq(batch[0].to, NEW, "seeding targets the successor");
        assertEq(batch[0].operation, 0);
        PoolKey[] memory expected = new PoolKey[](2);
        expected[0] = keyA;
        expected[1] = keyB;
        assertEq(batch[0].data, abi.encodeCall(IPoolKeyRegistry.registerPoolKeys, (expected)));
        assertEq(batch[1].data, abi.encodeCall(INavAdmin.removeMetaInstances, (OLD, set)));
        assertEq(batch[3].data, abi.encodeCall(INavAdmin.addMetaBalanceAdapter, (NEW, set)));
        // The batch has not run, but the local simulation registered the keys so the identity check could pass.
        _assertSeeded(set);
    }

    /// @notice A non-registry pair produces the same three-call batch as before: no seeding entry.
    function test_plan_nonRegistryPair_batchUnchanged() public {
        _deploy(false);
        bytes32[] memory set = new bytes32[](1);
        set[0] = bytes32(uint256(7));
        nav.seed(OLD, set);
        MockSwapMetaAdapter(OLD).setFixedAsset(set[0], USDG);
        MockSwapMetaAdapter(NEW).setFixedAsset(set[0], USDG);

        (SafeTxBuilder.Transaction[] memory batch, uint256 k,) = script.planSwap(address(nav), OLD, NEW);

        assertEq(k, 3);
        assertEq(batch[0].to, address(nav), "first call is the NAV's removeMetaInstances");
        assertEq(batch[0].data, abi.encodeCall(INavAdmin.removeMetaInstances, (OLD, set)));
    }
}
