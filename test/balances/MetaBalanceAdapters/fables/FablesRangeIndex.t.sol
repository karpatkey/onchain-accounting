// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test, Vm} from "forge-std/Test.sol";
import {FablesRangeIndex} from "src/balances/MetaBalanceAdapters/fables/FablesRangeIndex.sol";
import {FablesUserPosition} from "src/balances/MetaBalanceAdapters/fables/IFablesHook.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {MockFablesHook, MockForgedHook} from "test/balances/MetaBalanceAdapters/fables/FablesMocks.sol";
import {MockSickleFactory, MockSickle} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @title FablesRangeIndex (v2) unit tests
/// @author KPK
/// @notice Pins what makes the v2 index safe on a bounded walk: only a consenting party writes a bucket, buckets are
///         per (holder, pool) so one pool cannot crowd another, the bucket key is attested by the hook's own
///         preimage, an entry is live while it holds shares OR owed fees, and the permissionless {prune} can only
///         remove entries that are dead — even when the caller picks the gas limit.
contract FablesRangeIndexTest is Test {
    uint24 internal constant DYNAMIC_FEE = 8_388_608;
    uint256 internal constant RANGE_A = uint256(keccak256("range/A"));
    uint256 internal constant RANGE_B = uint256(keccak256("range/B"));
    uint256 internal constant RANGE_C = uint256(keccak256("range/C"));

    FablesRangeIndex internal index;
    MockSickleFactory internal factory;
    MockFablesHook internal hookOne;
    MockFablesHook internal hookTwo;

    /// @dev Two pools on `hookOne` (tick spacing 10 and 60) and one on `hookTwo`.
    PoolKey internal keyA;
    PoolKey internal keyB;
    PoolKey internal keyC;
    bytes32 internal poolA;
    bytes32 internal poolB;
    bytes32 internal poolC;

    address internal holder = makeAddr("holder");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        factory = new MockSickleFactory();
        index = new FablesRangeIndex(address(factory));
        hookOne = new MockFablesHook(makeAddr("recipient"));
        hookTwo = new MockFablesHook(makeAddr("recipient"));

        keyA = _key(address(hookOne), 10);
        keyB = _key(address(hookOne), 60);
        keyC = _key(address(hookTwo), 10);
        poolA = keccak256(abi.encode(keyA));
        poolB = keccak256(abi.encode(keyB));
        poolC = keccak256(abi.encode(keyC));

        _open(hookOne, keyA, RANGE_A, holder, 100);
        _open(hookOne, keyB, RANGE_B, holder, 200);
        _open(hookTwo, keyC, RANGE_C, holder, 300);
    }

    function _key(address hook, int24 spacing) internal pure returns (PoolKey memory) {
        return
            PoolKey({currency0: address(1), currency1: address(2), fee: DYNAMIC_FEE, tickSpacing: spacing, hooks: hook});
    }

    function _open(MockFablesHook hook, PoolKey memory key, uint256 id, address who, uint256 balance) internal {
        hook.setRange(id, key, -100, 100, true);
        hook.setBalance(who, id, balance);
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = id;
    }

    function _fileAs(address caller, address who, address hook, uint256 id) internal {
        vm.prank(caller);
        index.file(who, hook, _ids(id));
    }

    function _owe(MockFablesHook hook, uint256 id, address who, uint128 owed0, uint128 owed1) internal {
        FablesUserPosition memory p;
        p.owed0 = owed0;
        p.owed1 = owed1;
        hook.setUserPosition(id, who, p);
    }

    /// @dev Fills (holder, poolA) with `n` live ranges on `hookOne`, each with its own ticks, and returns them.
    function _fillPoolA(uint256 n) internal returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = uint256(keccak256(abi.encode("fill", i)));
            // casting to 'int24' is safe because `i` stays below MAX_BUCKET.
            // forge-lint: disable-next-line(unsafe-typecast)
            int24 lower = -int24(int256(i + 1)) * 10;
            hookOne.setRange(ids[i], keyA, lower, -lower, true);
            hookOne.setBalance(holder, ids[i], 1);
        }
        vm.prank(holder);
        index.file(holder, address(hookOne), ids);
    }

    //
    // consent
    //

    function test_versionAndCap() public view {
        assertEq(index.INDEX_VERSION(), 2);
        assertEq(index.MAX_BUCKET(), 64);
        assertEq(address(index.SICKLE_FACTORY()), address(factory));
    }

    function test_holderFilesItsOwnRange() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertTrue(index.isFiled(holder, poolA, RANGE_A));
        uint256[] memory filed = index.filedRanges(holder, poolA);
        assertEq(filed.length, 1);
        assertEq(filed[0], RANGE_A);
        assertEq(index.bucketLength(holder, poolA), 1);
    }

    /// @notice A third party cannot write a holder's bucket, even with a range the holder really holds.
    /// @dev The v1 eviction: gift dust shares in real ranges and file them ahead of the real ones.
    function test_strangerCannotFile() public {
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, holder));
        _fileAs(stranger, holder, address(hookOne), RANGE_A);
    }

    /// @notice The Safe that owns a Sickle files for it — both vfat directions must agree.
    function test_sickleOwnerFilesForItsSickle() public {
        address safe = makeAddr("safe");
        MockSickle sickle = new MockSickle(safe);
        factory.setSickle(safe, address(sickle));
        _open(hookOne, keyA, RANGE_A, address(sickle), 100);

        _fileAs(safe, address(sickle), address(hookOne), RANGE_A);
        assertTrue(index.isFiled(address(sickle), poolA, RANGE_A));

        // A Sickle claiming an owner the factory does not map back is not admitted.
        MockSickle impostor = new MockSickle(safe);
        _open(hookOne, keyA, RANGE_A, address(impostor), 100);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, safe, address(impostor)));
        _fileAs(safe, address(impostor), address(hookOne), RANGE_A);
    }

    function test_approvedFilerFilesUntilRevoked() public {
        address keeper = makeAddr("keeper");
        vm.prank(holder);
        index.setFiler(keeper, true);
        _fileAs(keeper, holder, address(hookOne), RANGE_A);
        assertTrue(index.isFiled(holder, poolA, RANGE_A));

        vm.prank(holder);
        index.setFiler(keeper, false);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, keeper, holder));
        _fileAs(keeper, holder, address(hookOne), RANGE_B);
    }

    function test_unfileNeedsConsent() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, holder));
        index.unfile(holder, poolA, _ids(RANGE_A));

        vm.prank(holder);
        index.unfile(holder, poolA, _ids(RANGE_A));
        assertFalse(index.isFiled(holder, poolA, RANGE_A));

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NotFiled.selector, holder, poolA, RANGE_A));
        index.unfile(holder, poolA, _ids(RANGE_A));
    }

    //
    // what file accepts
    //

    function test_fileRevertsOnAnUnknownRange() public {
        uint256 ghost = uint256(keccak256("never deposited into"));
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.UnknownRange.selector, address(hookOne), ghost));
        _fileAs(holder, holder, address(hookOne), ghost);
    }

    /// @notice A contract returning a REAL pool's key is refused unless it IS that pool's hook.
    function test_fileRefusesAKeyNamingAnotherHook() public {
        MockForgedHook forged = new MockForgedHook(keyA, type(uint128).max, -100, 100);
        vm.expectRevert(
            abi.encodeWithSelector(FablesRangeIndex.HookMismatch.selector, address(forged), RANGE_A, address(hookOne))
        );
        _fileAs(holder, holder, address(forged), RANGE_A);
        assertEq(index.hookOf(poolA), address(0), "nothing recorded for the real pool");
    }

    function test_fileRefusesARangeWithNothingHeld() public {
        address other = makeAddr("other");
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NothingHeld.selector, other, address(hookOne), RANGE_A));
        _fileAs(other, other, address(hookOne), RANGE_A);
    }

    function test_fileIsIdempotent() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertEq(index.bucketLength(holder, poolA), 1);
    }

    function test_oneBadRangeRevertsTheWholeBatch() public {
        uint256[] memory batch = new uint256[](2);
        batch[0] = RANGE_A;
        batch[1] = uint256(keccak256("ghost"));
        vm.prank(holder);
        vm.expectRevert();
        index.file(holder, address(hookOne), batch);
        assertEq(index.bucketLength(holder, poolA), 0, "nothing filed");
    }

    //
    // owed-only ranges
    //

    /// @notice A range with no shares but fees still owed is the holder's money: filed, and not prunable.
    function test_owedOnlyRangeIsFiledAndNotPrunable() public {
        hookOne.setBalance(holder, RANGE_A, 0);
        _owe(hookOne, RANGE_A, holder, 0, 9);
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertTrue(index.isFiled(holder, poolA, RANGE_A), "owed-only range filed");

        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.EntryStillValid.selector, holder, poolA, RANGE_A));
        index.prune(holder, poolA, _ids(RANGE_A));

        _owe(hookOne, RANGE_A, holder, 0, 0);
        vm.prank(stranger);
        index.prune(holder, poolA, _ids(RANGE_A));
        assertFalse(index.isFiled(holder, poolA, RANGE_A), "pruned once nothing is owed");
    }

    //
    // per-(holder, pool) buckets
    //

    /// @notice One hook, two pools: a full bucket in pool A leaves pool B untouched and fileable.
    function test_bucketsArePerPoolNotPerHook() public {
        _fillPoolA(64);
        _fileAs(holder, holder, address(hookOne), RANGE_B);
        assertEq(index.bucketLength(holder, poolA), 64);
        assertEq(index.bucketLength(holder, poolB), 1);
        assertEq(index.filedRanges(holder, poolB)[0], RANGE_B);

        // The 65th live range in pool A has nowhere to go.
        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 1);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.BucketFull.selector, holder, poolA));
        _fileAs(holder, holder, address(hookOne), extra);
    }

    function test_bucketsArePerHolder() public {
        address other = makeAddr("other");
        _open(hookOne, keyA, RANGE_A, other, 5);
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertEq(index.bucketLength(other, poolA), 0);
        _fileAs(other, other, address(hookOne), RANGE_A);
        assertEq(index.bucketLength(other, poolA), 1);
        assertEq(index.bucketLength(holder, poolA), 1);
    }

    /// @notice A full bucket reclaims the first dead entry instead of refusing.
    function test_fullBucketReclaimsADeadSlot() public {
        uint256[] memory ids = _fillPoolA(64);
        hookOne.setBalance(holder, ids[7], 0); // a re-centre emptied it

        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 1);
        vm.expectEmit(address(index));
        emit FablesRangeIndex.Pruned(holder, poolA, ids[7]);
        _fileAs(holder, holder, address(hookOne), extra);

        assertEq(index.bucketLength(holder, poolA), 64);
        assertFalse(index.isFiled(holder, poolA, ids[7]), "dead entry reclaimed");
        assertTrue(index.isFiled(holder, poolA, extra), "new entry filed");
        assertEq(index.filedRanges(holder, poolA)[7], extra, "into the reclaimed slot");
    }

    /// @notice A range with only owed fees is NOT dead, so it is not reclaimed.
    function test_reclaimSparesAnOwedOnlyEntry() public {
        uint256[] memory ids = _fillPoolA(64);
        hookOne.setBalance(holder, ids[3], 0);
        _owe(hookOne, ids[3], holder, 1, 0);

        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 1);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.BucketFull.selector, holder, poolA));
        _fileAs(holder, holder, address(hookOne), extra);
    }

    /// @notice Re-filing an entry that has since emptied is a no-op, not a {FablesRangeIndex.NothingHeld} revert.
    /// @dev A keeper re-submits its whole plan; one range that went dead between filing and now must not sink the batch.
    function test_refilingAnEmptiedEntryIsANoOp() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        hookOne.setBalance(holder, RANGE_A, 0);
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertTrue(index.isFiled(holder, poolA, RANGE_A));
        assertEq(index.bucketLength(holder, poolA), 1);
    }

    //
    // replace
    //

    function _replaceAs(address caller, address who, uint256 evicted, uint256 rangeId) internal {
        vm.prank(caller);
        index.replace(who, address(hookOne), evicted, rangeId);
    }

    /// @notice The revival grief: a stranger sends one share into every dead range the fund still has filed. Every
    ///         entry then reads live, so the reclaim and {FablesRangeIndex.prune} are both closed, and only
    ///         {FablesRangeIndex.replace} still gets the fund's new range into the walk.
    function test_revivedDeadEntriesAreReplacedByTheFund() public {
        address keeper = makeAddr("keeper");
        vm.prank(holder);
        index.setFiler(keeper, true);

        uint256[] memory ids = _fillPoolA(64);
        for (uint256 i; i < ids.length; ++i) {
            hookOne.setBalance(holder, ids[i], 0); // every range re-centred away
        }
        for (uint256 i; i < ids.length; ++i) {
            hookOne.setBalance(holder, ids[i], 1); // and one share of each gifted back by a non-consenting address
        }

        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 100);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.BucketFull.selector, holder, poolA));
        _fileAs(keeper, holder, address(hookOne), extra);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.EntryStillValid.selector, holder, poolA, ids[9]));
        index.prune(holder, poolA, _ids(ids[9]));

        vm.expectEmit(address(index));
        emit FablesRangeIndex.Unfiled(holder, poolA, ids[9]);
        vm.expectEmit(address(index));
        emit FablesRangeIndex.Filed(holder, poolA, extra);
        _replaceAs(keeper, holder, ids[9], extra);

        assertTrue(index.isFiled(holder, poolA, extra), "new range filed");
        assertFalse(index.isFiled(holder, poolA, ids[9]), "evicted range unfiled, live or not");
        assertEq(index.bucketLength(holder, poolA), 64);
        assertEq(index.filedRanges(holder, poolA)[9], extra, "into the evicted slot");

        // The slot map follows: the new entry unfiles cleanly and the bucket stays consistent.
        vm.prank(holder);
        index.unfile(holder, poolA, _ids(extra));
        assertEq(index.bucketLength(holder, poolA), 63);
        assertEq(index.filedRanges(holder, poolA)[9], ids[63], "last moved into the hole");
    }

    /// @notice A bucket with room works the same: the new range takes the evicted one's slot.
    function test_replaceInABucketWithRoom() public {
        uint256[] memory ids = _fillPoolA(3);
        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 1);
        _replaceAs(holder, holder, ids[1], extra);

        uint256[] memory filed = index.filedRanges(holder, poolA);
        assertEq(filed.length, 3);
        assertEq(filed[0], ids[0]);
        assertEq(filed[1], extra);
        assertEq(filed[2], ids[2]);
        assertFalse(index.isFiled(holder, poolA, ids[1]));
    }

    /// @notice The new range passes the same preimage, hook and holdings checks {file} applies.
    function test_replaceValidatesTheNewRangeAsFileDoes() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);

        uint256 ghost = uint256(keccak256("never deposited into"));
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.UnknownRange.selector, address(hookOne), ghost));
        _replaceAs(holder, holder, RANGE_A, ghost);

        MockForgedHook forged = new MockForgedHook(keyA, type(uint128).max, -100, 100);
        vm.prank(holder);
        vm.expectRevert(
            abi.encodeWithSelector(FablesRangeIndex.HookMismatch.selector, address(forged), RANGE_B, address(hookOne))
        );
        index.replace(holder, address(forged), RANGE_A, RANGE_B);

        uint256 unheld = uint256(keccak256("unheld"));
        _open(hookOne, keyA, unheld, makeAddr("someone else"), 5);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NothingHeld.selector, holder, address(hookOne), unheld));
        _replaceAs(holder, holder, RANGE_A, unheld);

        // An owed-only range is held, exactly as {file} reads it.
        uint256 owedOnly = uint256(keccak256("owed only"));
        hookOne.setRange(owedOnly, keyA, -300, 300, true);
        _owe(hookOne, owedOnly, holder, 1, 0);
        _replaceAs(holder, holder, RANGE_A, owedOnly);
        assertTrue(index.isFiled(holder, poolA, owedOnly));
    }

    function test_replaceNeedsConsent() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 1);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, holder));
        _replaceAs(stranger, holder, RANGE_A, extra);
        assertTrue(index.isFiled(holder, poolA, RANGE_A));
    }

    /// @notice The evicted range must be filed in the new range's own (holder, pool) bucket.
    function test_replaceRefusesAnEvictedRangeOutsideTheBucket() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        _fileAs(holder, holder, address(hookOne), RANGE_B); // pool B's bucket
        uint256 extra = uint256(keccak256("extra"));
        _open(hookOne, keyA, extra, holder, 1);

        uint256 never = uint256(keccak256("never filed"));
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NotFiled.selector, holder, poolA, never));
        _replaceAs(holder, holder, never, extra);

        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NotFiled.selector, holder, poolA, RANGE_B));
        _replaceAs(holder, holder, RANGE_B, extra);
        assertTrue(index.isFiled(holder, poolB, RANGE_B), "the other pool's entry is untouched");
    }

    function test_replaceRefusesARangeAlreadyFiled() public {
        uint256[] memory ids = _fillPoolA(2);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.AlreadyFiled.selector, holder, poolA, ids[1]));
        _replaceAs(holder, holder, ids[0], ids[1]);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.AlreadyFiled.selector, holder, poolA, ids[0]));
        _replaceAs(holder, holder, ids[0], ids[0]);
    }

    //
    // hookOf
    //

    /// @notice The pool's hook is recorded from the preimage on first filing and never rewritten.
    function test_hookOfIsWrittenOnceFromThePreimage() public {
        assertEq(index.hookOf(poolA), address(0));
        vm.recordLogs();
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertEq(index.hookOf(poolA), address(hookOne));
        assertEq(_hookRecordedLogs(), 1, "recorded on first filing");

        // Emptying and re-filing the pool never touches the record.
        vm.prank(holder);
        index.unfile(holder, poolA, _ids(RANGE_A));
        vm.recordLogs();
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        assertEq(_hookRecordedLogs(), 0, "not re-recorded");
        assertEq(index.hookOf(poolA), address(hookOne));

        // A contract naming ITSELF in the key files under its own pool id, never under the real one.
        PoolKey memory selfKey = keyA;
        selfKey.hooks = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        MockForgedHook selfNamed = new MockForgedHook(selfKey, 1, -100, 100);
        _fileAs(holder, holder, address(selfNamed), RANGE_A);
        assertEq(index.hookOf(keccak256(abi.encode(selfKey))), address(selfNamed), "its own pool");
        assertEq(index.hookOf(poolA), address(hookOne), "the real pool's record is untouched");
    }

    function _hookRecordedLogs() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == FablesRangeIndex.HookRecorded.selector) ++count;
        }
    }

    //
    // pruning
    //

    function test_pruneRefusesALiveEntry() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.EntryStillValid.selector, holder, poolA, RANGE_A));
        index.prune(holder, poolA, _ids(RANGE_A));
    }

    function test_pruneRefusesAnUnfiledEntry() public {
        vm.expectRevert(abi.encodeWithSelector(FablesRangeIndex.NotFiled.selector, holder, poolA, RANGE_A));
        index.prune(holder, poolA, _ids(RANGE_A));
    }

    /// @notice Pruning the middle entry keeps the bucket and its slot map consistent.
    function test_pruneSwapAndPop() public {
        uint256[] memory ids = _fillPoolA(3);
        hookOne.setBalance(holder, ids[0], 0);
        vm.prank(stranger);
        index.prune(holder, poolA, _ids(ids[0]));

        uint256[] memory left = index.filedRanges(holder, poolA);
        assertEq(left.length, 2);
        assertEq(left[0], ids[2], "last moved into the hole");
        assertEq(left[1], ids[1]);

        // The moved entry's slot was rewritten: unfiling it removes exactly it.
        vm.prank(holder);
        index.unfile(holder, poolA, _ids(ids[2]));
        left = index.filedRanges(holder, poolA);
        assertEq(left.length, 1);
        assertEq(left[0], ids[1]);

        // And the pruned range can be filed again.
        hookOne.setBalance(holder, ids[0], 4);
        _fileAs(holder, holder, address(hookOne), ids[0]);
        assertEq(index.bucketLength(holder, poolA), 2);
    }

    /// @notice A hook that stops answering reads as empty, so its entries stay prunable.
    function test_unansweringHookReadsAsDead() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        hookOne.setBalanceOfReverts(true);
        index.prune(holder, poolA, _ids(RANGE_A));
        assertFalse(index.isFiled(holder, poolA, RANGE_A));
    }

    /// @notice No gas limit a pruner picks can make a live entry look dead.
    /// @dev The probe is fail-open, so a starved `balanceOf` would read as zero. The hook here spends 60k gas before
    ///      answering — inside {StaticCallLib.PROBE_GAS}, so a fully-funded probe sees the balance. Every gas limit
    ///      is tried: each call must either revert or leave the entry filed. With {FablesRangeIndex.PROBE_FLOOR}
    ///      removed, a band of limits starves the probe and prunes the live entry.
    function test_pruneCannotBeGasStarvedIntoEvictingALiveEntry() public {
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        hookOne.setBalanceOfGasBurn(60_000);
        bytes memory call = abi.encodeCall(FablesRangeIndex.prune, (holder, poolA, _ids(RANGE_A)));
        for (uint256 g = 20_000; g <= 400_000; g += 1_000) {
            (bool ok,) = address(index).call{gas: g}(call);
            assertFalse(ok, "a prune of a live entry succeeded");
            assertTrue(index.isFiled(holder, poolA, RANGE_A), "live entry evicted by a gas-starved probe");
        }
    }

    /// @notice The same holds for the second read: an owed-only entry, where `balanceOf` answers zero only after
    ///         spending most of its stipend and `userPosition` is the read that proves it live.
    /// @dev {FablesRangeIndex.PROBE_FLOOR} is checked once, before both reads, so it must fund both: sized for one,
    ///      the first read eats the margin and a band of limits starves the second into "dead".
    function test_pruneCannotStarveTheOwedFeesRead() public {
        hookOne.setBalance(holder, RANGE_A, 0);
        _owe(hookOne, RANGE_A, holder, 1, 0);
        _fileAs(holder, holder, address(hookOne), RANGE_A);
        hookOne.setBalanceOfGasBurn(60_000);
        hookOne.setUserPositionGasBurn(70_000);
        bytes memory call = abi.encodeCall(FablesRangeIndex.prune, (holder, poolA, _ids(RANGE_A)));
        for (uint256 g = 20_000; g <= 400_000; g += 1_000) {
            (bool ok,) = address(index).call{gas: g}(call);
            assertFalse(ok, "a prune of a live entry succeeded");
            assertTrue(index.isFiled(holder, poolA, RANGE_A), "live entry evicted by a gas-starved probe");
        }
    }

    //
    // views
    //

    function test_viewsOnAnUnknownHolder() public {
        address nobody = makeAddr("nobody");
        assertEq(index.filedRanges(nobody, poolA).length, 0);
        assertEq(index.bucketLength(nobody, poolA), 0);
        assertFalse(index.isFiled(nobody, poolA, RANGE_A));
        assertEq(index.hookOf(poolC), address(0));
    }

    function test_constructorRejectsANonContractFactory() public {
        vm.expectRevert();
        new FablesRangeIndex(makeAddr("eoa"));
        // Zero is allowed: a chain without vfat, where only holders and their filers consent.
        FablesRangeIndex bare = new FablesRangeIndex(address(0));
        vm.prank(holder);
        bare.file(holder, address(hookTwo), _ids(RANGE_C));
        assertTrue(bare.isFiled(holder, poolC, RANGE_C));
    }
}
