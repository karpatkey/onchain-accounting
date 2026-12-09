// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {ConsentedNftPositionIndex} from "src/balances/MetaBalanceAdapters/vfat/ConsentedNftPositionIndex.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {StaticCallLib} from "src/utils/StaticCallLib.sol";
import {MockSickleFactory, MockSickle, MockPositionNft} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @notice Minimal concrete {ConsentedNftPositionIndex} over {MockPositionNft}: fail-open `ownerOf`, and the mock's
///         per-id pool as the bucket key (`bytes32(0)` = unreadable).
contract TestNftIndex is ConsentedNftPositionIndex {
    MockPositionNft public immutable NFT;

    constructor(address nft, address sickleFactory_) HolderFilingConsent(sickleFactory_) {
        NFT = MockPositionNft(nft);
    }

    function _holderOf(uint256 id) internal view override returns (address) {
        (bool ok, address owner, bool malformed) =
            StaticCallLib.safeAddrStrict(address(NFT), abi.encodeCall(MockPositionNft.ownerOf, (id)));
        return ok && !malformed ? owner : address(0);
    }

    function _bucketKeyOf(uint256 id) internal view override returns (bytes32 bucket, bool ok) {
        (, bool hasWord, uint256 word) =
            StaticCallLib.probeWord(address(NFT), abi.encodeCall(MockPositionNft.poolOf, (id)));
        return (bytes32(word), hasWord && word != 0);
    }
}

/// @title ConsentedNftPositionIndex unit tests (no fork)
/// @notice Pins the v2 index semantics every NFT discovery index inherits: consented writes, per-(holder, pool)
///         buckets capped at {MAX_BUCKET} with dead-slot reclaim, permissionless pruning of dead entries only, and
///         dismissal that cannot be padded, stops counting once its id leaves the holder, and is capped at
///         {MAX_DISMISSED} with dead-slot reclaim.
contract ConsentedNftPositionIndexTest is Test {
    MockSickleFactory factory;
    MockPositionNft nft;
    TestNftIndex index;

    address safe = makeAddr("safe");
    address stranger = makeAddr("stranger");
    address keeper = makeAddr("keeper");
    address sickle;

    bytes32 constant POOL_A = keccak256("pool A");
    bytes32 constant POOL_B = keccak256("pool B");

    function setUp() public {
        factory = new MockSickleFactory();
        nft = new MockPositionNft();
        index = new TestNftIndex(address(nft), address(factory));
        sickle = address(new MockSickle(safe));
        factory.setSickle(safe, sickle);
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    /// @dev Mints `n` ids from `first` to `holder` in `pool`.
    function _mintRange(address holder, uint256 first, uint256 n, bytes32 pool)
        internal
        returns (uint256[] memory ids)
    {
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = first + i;
            nft.mint(holder, first + i, pool);
        }
    }

    function _file(address caller, address holder, uint256[] memory ids) internal {
        vm.prank(caller);
        index.file(holder, ids);
    }

    function test_constants() public view {
        assertEq(index.INDEX_VERSION(), 2);
        assertEq(index.MAX_BUCKET(), 64);
        assertEq(index.MAX_DISMISSED(), 256);
    }

    //
    // file
    //

    function test_file_strangerRefused() public {
        nft.mint(sickle, 1, POOL_A);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        index.file(sickle, _ids(1));
    }

    /// @notice The verified owner files for its Sickle; the id lands in its pool's bucket.
    function test_file_ownerFilesForSickle() public {
        nft.mint(sickle, 1, POOL_A);
        vm.expectEmit(true, true, true, true, address(index));
        emit ConsentedNftPositionIndex.Filed(sickle, POOL_A, 1);
        _file(safe, sickle, _ids(1));

        uint256[] memory filed = index.filedIds(sickle, POOL_A);
        assertEq(filed.length, 1);
        assertEq(filed[0], 1);
        (bytes32 bucket, bool isFiled, bool dismissed) = index.entryOf(sickle, 1);
        assertEq(bucket, POOL_A);
        assertTrue(isFiled);
        assertFalse(dismissed);
    }

    /// @notice An approved filer files; re-filing is a no-op, not a duplicate.
    function test_file_approvedFilerAndIdempotent() public {
        nft.mint(sickle, 1, POOL_A);
        vm.prank(safe);
        index.setFiler(keeper, true);
        _file(keeper, sickle, _ids(1));
        _file(keeper, sickle, _ids(1));
        assertEq(index.bucketLength(sickle, POOL_A), 1);
    }

    /// @notice A consenting caller still cannot file an id the holder does not hold: write-time ownership check.
    function test_file_refusesIdNotHeld() public {
        nft.mint(stranger, 1, POOL_A);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 1, stranger));
        index.file(sickle, _ids(1));

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 2, address(0)));
        index.file(sickle, _ids(2)); // never minted: fail-open owner read gives address(0)
    }

    function test_file_refusesUnresolvableBucket() public {
        nft.mint(sickle, 1, bytes32(0));
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.BucketUnresolved.selector, 1));
        index.file(sickle, _ids(1));
    }

    /// @notice A full bucket of live ids refuses the next one; once one of them leaves the holder, filing reclaims
    ///         its slot in place (emitting {Pruned} for it) instead of needing a separate prune.
    function test_file_bucketFull_thenReclaimsDeadSlot() public {
        _file(safe, sickle, _mintRange(sickle, 1, 64, POOL_A));
        nft.mint(sickle, 100, POOL_A);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.BucketFull.selector, sickle, POOL_A));
        index.file(sickle, _ids(100));

        nft.burn(10); // a rebalance burns the 10th filed id
        vm.expectEmit(true, true, true, true, address(index));
        emit ConsentedNftPositionIndex.Pruned(sickle, POOL_A, 10);
        vm.expectEmit(true, true, true, true, address(index));
        emit ConsentedNftPositionIndex.Filed(sickle, POOL_A, 100);
        _file(safe, sickle, _ids(100));

        assertEq(index.bucketLength(sickle, POOL_A), 64, "replaced in place, not grown");
        assertEq(index.filedIds(sickle, POOL_A)[9], 100, "the dead slot was reused");
        (, bool deadFiled,) = index.entryOf(sickle, 10);
        assertFalse(deadFiled, "the reclaimed id's entry is gone");

        // The new id's slot bookkeeping is right: unfiling it removes exactly it.
        vm.prank(safe);
        index.unfile(sickle, _ids(100));
        assertEq(index.bucketLength(sickle, POOL_A), 63);
        (, bool newFiled,) = index.entryOf(sickle, 100);
        assertFalse(newFiled);
    }

    /// @notice Buckets are per (holder, pool): a full pool A neither blocks pool B nor another holder's pool A.
    function test_file_bucketsAreIsolated() public {
        _file(safe, sickle, _mintRange(sickle, 1, 64, POOL_A));

        nft.mint(sickle, 100, POOL_B);
        _file(safe, sickle, _ids(100));
        assertEq(index.bucketLength(sickle, POOL_B), 1);

        nft.mint(safe, 200, POOL_A);
        _file(safe, safe, _ids(200));
        assertEq(index.bucketLength(safe, POOL_A), 1);
        assertEq(index.bucketLength(sickle, POOL_A), 64);
    }

    //
    // unfile / prune
    //

    function test_unfile_needsConsent() public {
        nft.mint(sickle, 1, POOL_A);
        _file(safe, sickle, _ids(1));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        index.unfile(sickle, _ids(1));

        vm.prank(safe);
        index.unfile(sickle, _ids(1));
        assertEq(index.bucketLength(sickle, POOL_A), 0);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotFiled.selector, sickle, 1));
        index.unfile(sickle, _ids(1));
    }

    /// @notice Anyone may prune a dead entry; nobody may prune a live one; swap-and-pop keeps the moved entry's slot.
    function test_prune_onlyDead() public {
        _file(safe, sickle, _mintRange(sickle, 1, 3, POOL_A));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.EntryStillValid.selector, sickle, 1));
        index.prune(sickle, _ids(1));

        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotFiled.selector, sickle, 9));
        index.prune(sickle, _ids(9));

        nft.transfer(1, stranger);
        vm.prank(stranger);
        index.prune(sickle, _ids(1));

        uint256[] memory filed = index.filedIds(sickle, POOL_A);
        assertEq(filed.length, 2);
        assertEq(filed[0], 3, "the last id moved into the pruned slot");
        assertEq(filed[1], 2);

        // The moved id's slot was updated: removing it leaves exactly id 2.
        vm.prank(safe);
        index.unfile(sickle, _ids(3));
        filed = index.filedIds(sickle, POOL_A);
        assertEq(filed.length, 1);
        assertEq(filed[0], 2);
    }

    //
    // dismiss / undismiss
    //

    function test_dismiss_rules() public {
        nft.mint(sickle, 1, POOL_A); // a gift
        nft.mint(sickle, 2, POOL_A); // a filed position
        nft.mint(stranger, 3, POOL_A);
        _file(safe, sickle, _ids(2));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        index.dismiss(sickle, _ids(1));

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.AlreadyFiled.selector, sickle, 2));
        index.dismiss(sickle, _ids(2));

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 3, stranger));
        index.dismiss(sickle, _ids(3));

        vm.expectEmit(true, true, false, false, address(index));
        emit ConsentedNftPositionIndex.Dismissed(sickle, 1);
        vm.prank(safe);
        index.dismiss(sickle, _ids(1));
        vm.prank(safe);
        index.dismiss(sickle, _ids(1));
        assertEq(index.dismissedIds(sickle).length, 1, "idempotent: listed once");
        assertEq(index.heldDismissedCount(sickle), 1);
        (, bool filed, bool dismissed) = index.entryOf(sickle, 1);
        assertFalse(filed);
        assertTrue(dismissed);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.AlreadyDismissed.selector, sickle, 1));
        index.file(sickle, _ids(1));
    }

    /// @notice A live dismissal comes off only with consent; once the id has left the holder, anyone may clear it.
    function test_undismiss_rules() public {
        nft.mint(sickle, 1, POOL_A);
        vm.prank(safe);
        index.dismiss(sickle, _ids(1));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        index.undismiss(sickle, _ids(1));
        assertEq(index.heldDismissedCount(sickle), 1);

        nft.transfer(1, stranger);
        assertEq(index.heldDismissedCount(sickle), 0, "a dismissal stops counting once its id leaves, unaided");
        assertEq(index.dismissedIds(sickle).length, 1, "still listed until someone clears it");
        vm.expectEmit(true, true, false, false, address(index));
        emit ConsentedNftPositionIndex.Undismissed(sickle, 1);
        vm.prank(stranger);
        index.undismiss(sickle, _ids(1));
        assertEq(index.dismissedIds(sickle).length, 0);

        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotDismissed.selector, sickle, 1));
        index.undismiss(sickle, _ids(1));
    }

    /// @notice With consent a live dismissal can be lifted and the id filed.
    function test_undismiss_withConsent_thenFile() public {
        nft.mint(sickle, 1, POOL_A);
        vm.prank(safe);
        index.dismiss(sickle, _ids(1));
        vm.prank(safe);
        index.undismiss(sickle, _ids(1));
        assertEq(index.dismissedIds(sickle).length, 0);
        assertEq(index.heldDismissedCount(sickle), 0);
        _file(safe, sickle, _ids(1));
        assertEq(index.bucketLength(sickle, POOL_A), 1);
    }

    /// @notice Dismissals are per holder.
    function test_heldDismissedCount_perHolder() public {
        nft.mint(sickle, 1, POOL_A);
        nft.mint(safe, 2, POOL_A);
        vm.prank(safe);
        index.dismiss(sickle, _ids(1));
        vm.prank(safe);
        index.dismiss(safe, _ids(2));
        assertEq(index.heldDismissedCount(sickle), 1);
        assertEq(index.heldDismissedCount(safe), 1);
        assertEq(index.dismissedIds(sickle)[0], 1);
        assertEq(index.dismissedIds(safe)[0], 2);
    }

    /// @notice Only listed ids the holder still holds count: a burned or transferred one stops counting without any
    ///         write, so a stale dismissal can never offset a later, real coverage gap.
    function test_heldDismissedCount_countsOnlyIdsStillHeld() public {
        uint256[] memory ids = _mintRange(sickle, 1, 3, POOL_A);
        vm.prank(safe);
        index.dismiss(sickle, ids);
        assertEq(index.heldDismissedCount(sickle), 3);

        nft.burn(2);
        assertEq(index.heldDismissedCount(sickle), 2, "burned");
        nft.transfer(3, stranger);
        assertEq(index.heldDismissedCount(sickle), 1, "transferred away");
        assertEq(index.dismissedIds(sickle).length, 3, "the list is untouched; only the count is live");

        nft.transfer(3, sickle);
        assertEq(index.heldDismissedCount(sickle), 2, "the same gift returned counts again");
    }

    /// @notice {MAX_DISMISSED} live dismissals fill the list and the next one is refused; once a listed id leaves
    ///         the holder, dismissing reclaims its slot in place (emitting {Undismissed} for it).
    function test_dismiss_listFull_thenReclaimsDeadSlot() public {
        uint256 cap = index.MAX_DISMISSED();
        uint256[] memory gifts = _mintRange(sickle, 1, cap, POOL_A);
        vm.prank(safe);
        index.dismiss(sickle, gifts);
        assertEq(index.dismissedIds(sickle).length, cap);
        assertEq(index.heldDismissedCount(sickle), cap);

        nft.mint(sickle, 1000, POOL_A);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.DismissedFull.selector, sickle));
        index.dismiss(sickle, _ids(1000));
        (,, bool refused) = index.entryOf(sickle, 1000);
        assertFalse(refused, "past the cap the gift stays undismissed: the gap stays visible");

        nft.burn(10); // the 10th dismissed id leaves the holder
        vm.expectEmit(true, true, false, false, address(index));
        emit ConsentedNftPositionIndex.Undismissed(sickle, 10);
        vm.expectEmit(true, true, false, false, address(index));
        emit ConsentedNftPositionIndex.Dismissed(sickle, 1000);
        vm.prank(safe);
        index.dismiss(sickle, _ids(1000));

        uint256[] memory listed = index.dismissedIds(sickle);
        assertEq(listed.length, cap, "replaced in place, not grown");
        assertEq(listed[9], 1000, "the dead slot was reused");
        for (uint256 i; i < listed.length; ++i) {
            assertTrue(listed[i] != 10, "the reclaimed id is no longer listed");
        }
        (,, bool deadDismissed) = index.entryOf(sickle, 10);
        assertFalse(deadDismissed, "the reclaimed id's entry is gone");
        assertEq(index.heldDismissedCount(sickle), cap);

        // The new id's slot bookkeeping is right: undismissing it removes exactly it.
        vm.prank(safe);
        index.undismiss(sickle, _ids(1000));
        listed = index.dismissedIds(sickle);
        assertEq(listed.length, cap - 1);
        assertEq(listed[9], cap, "the last id moved into the freed slot");
    }

    /// @notice Undismissing a middle element swaps the last one into its slot and keeps that one's bookkeeping, so
    ///         it can still be undismissed itself.
    function test_undismiss_swapAndPopKeepsListAndEntriesConsistent() public {
        uint256[] memory gifts = _mintRange(sickle, 1, 3, POOL_A);
        vm.prank(safe);
        index.dismiss(sickle, gifts);

        vm.prank(safe);
        index.undismiss(sickle, _ids(2));
        uint256[] memory listed = index.dismissedIds(sickle);
        assertEq(listed.length, 2);
        assertEq(listed[0], 1);
        assertEq(listed[1], 3, "the last id moved into the freed slot");
        (,, bool d2) = index.entryOf(sickle, 2);
        (,, bool d3) = index.entryOf(sickle, 3);
        assertFalse(d2);
        assertTrue(d3);

        vm.prank(safe);
        index.undismiss(sickle, _ids(3));
        listed = index.dismissedIds(sickle);
        assertEq(listed.length, 1);
        assertEq(listed[0], 1);
        assertEq(index.heldDismissedCount(sickle), 1);

        _file(safe, sickle, _ids(2));
        assertEq(index.bucketLength(sickle, POOL_A), 1, "an undismissed id can be filed");
    }
}
