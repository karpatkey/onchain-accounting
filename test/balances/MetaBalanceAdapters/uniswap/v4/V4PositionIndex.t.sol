// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";

import {V4PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";
import {PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";
import {ConsentedNftPositionIndex} from "src/balances/MetaBalanceAdapters/vfat/ConsentedNftPositionIndex.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {NotAContract} from "src/errors.sol";
import {
    MockRawKeyPositionManager,
    MockV4PositionManager
} from "test/balances/MetaBalanceAdapters/uniswap/v4/UniswapV4Mocks.sol";
import {MockSickle, MockSickleFactory} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @title V4PositionIndex unit tests
/// @notice The V4 binding of the consented index: an id's holder is the PositionManager's `ownerOf` (fail-open) and
///         its bucket is the pool id hashed from the PoolKey the PositionManager reports. The generic rules (consent,
///         cap, reclaim, prune, dismiss) are pinned in `ConsentedNftPositionIndex.t.sol`; here they are exercised
///         through the V4 reads they depend on, with a Safe filing for its vfat Sickle.
contract V4PositionIndexTest is Test {
    MockV4PositionManager internal posm;
    MockSickleFactory internal factory;
    V4PositionIndex internal index;

    address internal safe = makeAddr("safe");
    address internal stranger = makeAddr("stranger");
    address internal keeper = makeAddr("keeper");
    address internal sickle;

    PoolKey internal keyA;
    PoolKey internal keyB;
    bytes32 internal poolA;
    bytes32 internal poolB;

    function setUp() public {
        posm = new MockV4PositionManager();
        factory = new MockSickleFactory();
        index = new V4PositionIndex(address(posm), address(factory));
        sickle = address(new MockSickle(safe));
        factory.setSickle(safe, sickle);

        keyA = PoolKey(address(1), address(2), 3000, 60, address(0));
        keyB = PoolKey(address(0), address(2), 500, 10, address(0));
        poolA = keccak256(abi.encode(keyA));
        poolB = keccak256(abi.encode(keyB));
        for (uint256 id = 1; id <= 4; ++id) {
            posm.mint(sickle, id, id <= 2 ? keyA : keyB, -60, 60, 1e12);
        }
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory out) {
        out = new uint256[](2);
        out[0] = a;
        out[1] = b;
    }

    function _file(address caller, address holder, uint256[] memory ids) internal {
        vm.prank(caller);
        index.file(holder, ids);
    }

    //
    // Construction and premise
    //

    function test_constructor() public {
        assertEq(address(index.POSITION_MANAGER()), address(posm));
        assertEq(address(index.SICKLE_FACTORY()), address(factory));
        assertEq(index.INDEX_VERSION(), 2);
        assertEq(index.MAX_BUCKET(), 64);

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new V4PositionIndex(address(0), address(factory));
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "SickleFactory"));
        new V4PositionIndex(address(posm), makeAddr("eoa"));
        // A chain without vfat: only holders and their own filers can consent.
        assertEq(address(new V4PositionIndex(address(posm), address(0)).SICKLE_FACTORY()), address(0));
    }

    /// @notice The premise of the whole design: the PositionManager cannot be enumerated.
    function test_positionManagerIsNotEnumerable() public {
        (bool ok,) =
            address(posm).staticcall(abi.encodeWithSignature("tokenOfOwnerByIndex(address,uint256)", sickle, 0));
        assertFalse(ok, "no enumeration extension: this is why the index exists");
    }

    //
    // Consent
    //

    /// @notice A third party cannot write into the Sickle's buckets, even with ids the Sickle really holds.
    function test_strangerCannotFile() public {
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        _file(stranger, sickle, _ids(1));
    }

    /// @notice The Safe files for its Sickle (two-way vfat check), and a keeper it approved can too.
    function test_sickleOwnerAndItsFilerCanFile() public {
        _file(safe, sickle, _ids(1));
        (bytes32 bucket, bool filed,) = index.entryOf(sickle, 1);
        assertTrue(filed);
        assertEq(bucket, poolA);

        vm.prank(safe);
        index.setFiler(keeper, true);
        _file(keeper, sickle, _ids(3));
        (bucket, filed,) = index.entryOf(sickle, 3);
        assertTrue(filed);
        assertEq(bucket, poolB);
    }

    //
    // Buckets are pools
    //

    /// @notice The bucket is `keccak256(abi.encode(PoolKey))`, the adapter's instance, and pools never share one.
    function test_bucketIsThePoolIdOfTheReportedKey() public {
        uint256[] memory all = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            all[i] = i + 1;
        }
        _file(safe, sickle, all);

        uint256[] memory a = index.filedIds(sickle, poolA);
        uint256[] memory b = index.filedIds(sickle, poolB);
        assertEq(a.length, 2);
        assertEq(b.length, 2);
        assertEq(a[0], 1);
        assertEq(a[1], 2);
        assertEq(b[0], 3);
        assertEq(b[1], 4);
        assertEq(index.bucketLength(sickle, keccak256("other pool")), 0);
    }

    /// @notice A negative tick spacing is sign-extended in a canonical reply, so it hashes like `abi.encode`.
    function test_negativeTickSpacingKeyHashesLikeAbiEncode() public {
        PoolKey memory odd = PoolKey(address(1), address(2), 100, -1, address(0x4444));
        posm.mint(sickle, 9, odd, -60, 60, 1);
        _file(safe, sickle, _ids(9));
        (bytes32 bucket,,) = index.entryOf(sickle, 9);
        assertEq(bucket, keccak256(abi.encode(odd)));
    }

    /// @notice A non-canonical or short `getPoolAndPositionInfo` reply has no bucket: hashing its raw words would
    ///         not reproduce the pool id the adapter derives, so the id is refused rather than misfiled.
    function test_malformedKeyReplyIsUnresolved() public {
        address holder = makeAddr("holder");
        MockRawKeyPositionManager raw = new MockRawKeyPositionManager(holder);
        V4PositionIndex rawIndex = new V4PositionIndex(address(raw), address(0));

        bytes32[6] memory w = _canonicalWords();
        // Canonical: filed, under the abi.encode hash.
        raw.setWords(w, 6);
        vm.prank(holder);
        rawIndex.file(holder, _ids(1));
        (bytes32 bucket,,) = rawIndex.entryOf(holder, 1);
        assertEq(bucket, keccak256(abi.encode(PoolKey(address(1), address(2), 3000, 60, address(0)))));

        bytes32[6] memory dirtyFee = _canonicalWords();
        dirtyFee[2] = bytes32(uint256(1) << 24);
        _expectUnresolved(raw, rawIndex, holder, dirtyFee, 6, 2);

        bytes32[6] memory dirtyCurrency = _canonicalWords();
        dirtyCurrency[1] = bytes32(uint256(2) | (uint256(1) << 200));
        _expectUnresolved(raw, rawIndex, holder, dirtyCurrency, 6, 3);

        bytes32[6] memory dirtyHooks = _canonicalWords();
        dirtyHooks[4] = bytes32(uint256(1) << 160);
        _expectUnresolved(raw, rawIndex, holder, dirtyHooks, 6, 4);

        bytes32[6] memory unsignedSpacing = _canonicalWords();
        unsignedSpacing[3] = bytes32(uint256(0xffffff)); // -1 as int24, but not sign-extended
        _expectUnresolved(raw, rawIndex, holder, unsignedSpacing, 6, 5);

        _expectUnresolved(raw, rawIndex, holder, w, 5, 6);
    }

    /// @dev A fresh array per call: memory arrays assign by reference, so each mutation needs its own copy.
    function _canonicalWords() internal pure returns (bytes32[6] memory) {
        return [
            bytes32(uint256(1)),
            bytes32(uint256(2)),
            bytes32(uint256(3000)),
            bytes32(uint256(60)),
            bytes32(0),
            bytes32(0)
        ];
    }

    function _expectUnresolved(
        MockRawKeyPositionManager raw,
        V4PositionIndex rawIndex,
        address holder,
        bytes32[6] memory words,
        uint256 replyWords,
        uint256 id
    ) internal {
        raw.setWords(words, replyWords);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.BucketUnresolved.selector, id));
        vm.prank(holder);
        rawIndex.file(holder, _ids(id));
    }

    //
    // Holder reads
    //

    /// @notice A burned or never-minted id reverts in `ownerOf`, which the index absorbs as "held by nobody".
    function test_burnedOrUnmintedIdIsNotHeld() public {
        posm.burn(2);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 2, address(0)));
        _file(safe, sickle, _ids(2));

        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 999, address(0)));
        _file(safe, sickle, _ids(999));
    }

    /// @notice Filing never moves attribution: an id the Sickle does not hold is refused, naming who does.
    function test_idHeldByAnotherIsRefused() public {
        posm.mint(stranger, 50, keyA, -60, 60, 1);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 50, stranger));
        _file(safe, sickle, _ids(50));
    }

    //
    // The rebalance cycle
    //

    /// @notice A full pool bucket accepts the next rebalance's id by reclaiming one that was burned, with no
    ///         separate prune; the other pool's bucket is unaffected.
    function test_fullBucketReclaimsABurnedId() public {
        uint256 cap = index.MAX_BUCKET();
        uint256[] memory ids = new uint256[](cap);
        for (uint256 i; i < cap; ++i) {
            ids[i] = 100 + i;
            posm.mint(sickle, 100 + i, keyA, -60, 60, 1);
        }
        _file(safe, sickle, ids);
        assertEq(index.bucketLength(sickle, poolA), cap);

        posm.mint(sickle, 500, keyA, -60, 60, 1);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.BucketFull.selector, sickle, poolA));
        _file(safe, sickle, _ids(500));

        // Pool B still files: buckets are per pool.
        _file(safe, sickle, _ids(3));

        posm.burn(110); // a vfat rebalance burns the old position...
        _file(safe, sickle, _ids(500)); // ...and the new one takes its slot
        assertEq(index.bucketLength(sickle, poolA), cap);
        assertEq(index.filedIds(sickle, poolA)[10], 500);
        (, bool filed,) = index.entryOf(sickle, 110);
        assertFalse(filed, "the dead entry was reclaimed");
    }

    /// @notice `prune` is open but removes only what the Sickle no longer holds.
    function test_pruneOnlyRemovesDeadEntries() public {
        _file(safe, sickle, _ids(1, 2));
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.EntryStillValid.selector, sickle, 1));
        vm.prank(stranger);
        index.prune(sickle, _ids(1));

        posm.transfer(sickle, stranger, 1);
        vm.prank(stranger);
        index.prune(sickle, _ids(1));
        uint256[] memory left = index.filedIds(sickle, poolA);
        assertEq(left.length, 1);
        assertEq(left[0], 2);
    }

    //
    // Gifts
    //

    /// @notice A gifted id is dismissed by the Safe, cannot be dismissed or undismissed by a stranger while the Sickle
    ///         holds it, stops counting once it has left, and its dismissal becomes permissionlessly removable then.
    function test_dismissAGift() public {
        posm.mint(sickle, 77, keyA, -60, 60, 1); // the gift

        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        vm.prank(stranger);
        index.dismiss(sickle, _ids(77));

        vm.prank(safe);
        index.dismiss(sickle, _ids(77));
        assertEq(index.heldDismissedCount(sickle), 1);
        (, bool filed, bool dismissed) = index.entryOf(sickle, 77);
        assertFalse(filed);
        assertTrue(dismissed);

        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        vm.prank(stranger);
        index.undismiss(sickle, _ids(77));

        posm.transfer(sickle, stranger, 77);
        assertEq(index.heldDismissedCount(sickle), 0, "a stale dismissal cannot mask a later real gap");
        vm.prank(stranger);
        index.undismiss(sickle, _ids(77));
        assertEq(index.dismissedIds(sickle).length, 0);
    }
}
