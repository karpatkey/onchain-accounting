// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {BalanceAdapterTestBase} from "test/balances/BalanceAdapterTestBase.fork.sol";
import {FablesRangeIndex} from "src/balances/MetaBalanceAdapters/fables/FablesRangeIndex.sol";
import {IFablesHook} from "src/balances/MetaBalanceAdapters/fables/IFablesHook.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";

/// @title FablesRangeIndexForkTest
/// @author KPK
/// @notice Fork tests for the v2 discovery index against a REAL Fables hook and a REAL vfat Sickle on chain 4663, at a
///         pinned block.
///
/// @dev The hook is the live kRHETH Fables hook `0x06a8…6080`, the holder is the vault's vfat Sickle `0x744b…cac6`
///      (owned by the Avatar Safe `0x2EeB…8aa4`, both vfat directions agreeing), and the range is the one it holds.
///      MEASURED 16 Oct 2026 at {FORK_BLOCK} = 90,186,157: `balanceOf(sickle, rangeId)` is 6,467,343,454,345,013 and
///      `rangeKey(rangeId).set` is true, ticks [-198070, -196620], in pool `0xbac3…e551`.
///
///      Everything runs against a FRESHLY deployed v2 index: the deployed v1 index is not readable through v2.
contract FablesRangeIndexForkTest is BalanceAdapterTestBase {
    uint256 public constant FORK_BLOCK = 90_186_157;

    address public constant HOOK = 0x06a889870C8f83640D6816319f72e2aA579b6080;
    address public constant AVATAR = 0x2EeB414D0bc548094a574E6801f5365498D28aa4;
    address public constant SICKLE = 0x744b5597203E2a49169c2E49Bc671A065Ec6cac6;
    address public constant SICKLE_FACTORY = 0x3575Aa02Ae85D8Cd2AaE6DCaA5D8750cFc9622e6;
    address public constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    bytes32 public constant POOL_ID = 0xbac3aa3b91584a53a579b3c999a56756e954e59247e497bad1d25a4334bde551;
    uint256 public constant RANGE_ID = 0x28f2d251381722a5606bd2aeae9f0e2889a215a774d1deb95131dc24d352c4af;
    uint256 public constant SHARES = 6_467_343_454_345_013;
    uint24 public constant DYNAMIC_FEE = 8_388_608;

    FablesRangeIndex public index;
    address public stranger;

    function setUp() public override {
        super.setUp();
        index = new FablesRangeIndex(SICKLE_FACTORY);
        stranger = makeAddr("stranger");
    }

    function _setupFork() internal override {
        fork = createForkWithCadence(getAlchemyUrl("robinhood-mainnet"));
        vm.selectFork(fork);
        vm.rollFork(FORK_BLOCK);
    }

    function _key() internal pure returns (PoolKey memory) {
        return PoolKey({currency0: address(0), currency1: USDG, fee: DYNAMIC_FEE, tickSpacing: 10, hooks: HOOK});
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = id;
    }

    function _fileAsAvatar() internal {
        vm.prank(AVATAR);
        index.file(SICKLE, HOOK, _ids(RANGE_ID));
    }

    /// @notice The fixture is what this suite claims it is, read straight off the hook.
    function test_fixtureIsLiveAtTheForkBlock() public view {
        (PoolKey memory key,,, bool set) = IFablesHook(HOOK).rangeKey(RANGE_ID);
        assertTrue(set, "the hook has a preimage for this range");
        assertEq(keccak256(abi.encode(key)), POOL_ID, "in the kRHETH pool");
        assertEq(keccak256(abi.encode(_key())), POOL_ID, "whose key this suite pins");
        assertEq(IFablesHook(HOOK).balanceOf(SICKLE, RANGE_ID), SHARES, "the Sickle holds the shares");
    }

    /// @notice The Safe that owns the Sickle files for it; the bucket and the pool's hook come from the live preimage.
    function test_avatarFilesForItsSickle() public {
        assertTrue(index.canFile(AVATAR, SICKLE), "both vfat directions agree");
        _fileAsAvatar();

        assertTrue(index.isFiled(SICKLE, POOL_ID, RANGE_ID));
        assertEq(index.bucketLength(SICKLE, POOL_ID), 1);
        assertEq(index.filedRanges(SICKLE, POOL_ID)[0], RANGE_ID, "filed into its pool's bucket");
        assertEq(index.hookOf(POOL_ID), HOOK, "recorded from the live preimage");
    }

    /// @notice A stranger cannot file into the vault Sickle's bucket, even the range it really holds.
    function test_strangerCannotFile() public {
        assertFalse(index.canFile(stranger, SICKLE));
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, SICKLE));
        index.file(SICKLE, HOOK, _ids(RANGE_ID));
    }

    /// @notice A real hook, but a range the filer holds nothing in: refused.
    function test_realHookRefusesAHolderWithNothingHeld() public {
        address outsider = makeAddr("outsider");
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NothingHeld.selector, outsider, HOOK, RANGE_ID));
        index.file(outsider, HOOK, _ids(RANGE_ID));
    }

    /// @notice A rangeId the live hook has never seen is refused rather than skipped.
    function test_realHookRefusesAnUnknownRange() public {
        uint256 ghost = uint256(keccak256("never deposited into"));
        vm.prank(AVATAR);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.UnknownRange.selector, HOOK, ghost));
        index.file(SICKLE, HOOK, _ids(ghost));
    }

    /// @notice An open prune cannot be used to blind the adapter: a live entry is refused.
    function test_pruneRefusesTheLiveVaultEntry() public {
        _fileAsAvatar();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.EntryStillValid.selector, SICKLE, POOL_ID, RANGE_ID));
        index.prune(SICKLE, POOL_ID, _ids(RANGE_ID));
    }

    /// @notice A vfat re-centre empties a range; with nothing owed, the entry is then prunable by anyone.
    /// @dev The balance is mocked rather than driving the hook's own withdraw. At this block the hook has settled
    ///      nothing into the Sickle's `owed`, so the real `userPosition` read completes the "dead" verdict.
    function test_emptiedRangeIsPrunable() public {
        _fileAsAvatar();
        vm.mockCall(
            HOOK, abi.encodeWithSelector(IFablesHook.balanceOf.selector, SICKLE, RANGE_ID), abi.encode(uint256(0))
        );
        vm.prank(stranger);
        index.prune(SICKLE, POOL_ID, _ids(RANGE_ID));
        assertFalse(index.isFiled(SICKLE, POOL_ID, RANGE_ID));
        assertEq(index.bucketLength(SICKLE, POOL_ID), 0);
    }

    /// @notice A hook that stops answering reads as empty, so the entry is prunable rather than stuck.
    function test_unansweringHookReadsAsDead() public {
        _fileAsAvatar();
        vm.mockCallRevert(HOOK, abi.encodeWithSelector(IFablesHook.balanceOf.selector), "gone");
        vm.mockCallRevert(HOOK, abi.encodeWithSelector(IFablesHook.userPosition.selector), "gone");
        index.prune(SICKLE, POOL_ID, _ids(RANGE_ID));
        assertFalse(index.isFiled(SICKLE, POOL_ID, RANGE_ID));
    }
}
