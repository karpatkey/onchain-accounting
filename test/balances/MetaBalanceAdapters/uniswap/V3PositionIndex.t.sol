// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {V3PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/V3PositionIndex.sol";
import {ConsentedNftPositionIndex} from "src/balances/MetaBalanceAdapters/vfat/ConsentedNftPositionIndex.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {NotAContract} from "src/errors.sol";
import {MockPositionManager} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3Mocks.sol";
import {
    MockTransferablePositionManager,
    MockHostilePositionsNpm
} from "test/balances/MetaBalanceAdapters/uniswap/V3PositionIndexMocks.sol";
import {MockSickleFactory, MockSickle} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @title V3PositionIndex unit tests (no fork)
/// @notice The shared bucket/consent/dismissal semantics are pinned by `ConsentedNftPositionIndex.t.sol`; this file
///         pins what V3 adds: the NPM-backed hooks (strict fail-open `ownerOf`, the `(token0, token1, fee)` bucket read
///         off `positions`) and the {V3PositionIndex.bucketOf} key the adapter recomputes.
contract V3PositionIndexTest is Test {
    MockTransferablePositionManager npm;
    MockSickleFactory factory;
    V3PositionIndex index;

    address safe = makeAddr("safe");
    address stranger = makeAddr("stranger");
    address keeper = makeAddr("keeper");
    address sickle;

    address constant T0 = address(0x1000);
    address constant T1 = address(0x2000);

    function setUp() public {
        npm = new MockTransferablePositionManager();
        factory = new MockSickleFactory();
        index = new V3PositionIndex(address(npm), address(factory));
        sickle = address(new MockSickle(safe));
        factory.setSickle(safe, sickle);
    }

    function _mint(address owner, uint256 id, address t0, address t1, uint24 fee) internal {
        npm.mint(
            owner,
            id,
            MockPositionManager.PositionData({
                token0: t0,
                token1: t1,
                fee: fee,
                tickLower: -60,
                tickUpper: 60,
                liquidity: 1,
                feeGrowthInside0LastX128: 0,
                feeGrowthInside1LastX128: 0,
                tokensOwed0: 0,
                tokensOwed1: 0
            })
        );
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _file(address caller, address holder, uint256 id) internal {
        vm.prank(caller);
        index.file(holder, _ids(id));
    }

    //
    // Construction
    //

    function test_constructor_pinsImmutablesAndVersion() public view {
        assertEq(address(index.POSITION_MANAGER()), address(npm));
        assertEq(address(index.SICKLE_FACTORY()), address(factory));
        assertEq(index.INDEX_VERSION(), 2);
        assertEq(index.MAX_BUCKET(), 64);
    }

    function test_constructor_rejectsNonContractPositionManager() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new V3PositionIndex(address(0), address(factory));

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new V3PositionIndex(makeAddr("eoaNpm"), address(factory));
    }

    /// @notice A chain without vfat deploys the index with no factory; holders and their filers can still file.
    function test_constructor_acceptsNoSickleFactory() public {
        V3PositionIndex bare = new V3PositionIndex(address(npm), address(0));
        _mint(safe, 1, T0, T1, 3000);
        vm.prank(safe);
        bare.file(safe, _ids(1));
        assertEq(bare.bucketLength(safe, bare.bucketOf(T0, T1, 3000)), 1);
    }

    //
    // Bucket key
    //

    function test_bucketOf_isTheAbiEncodedTriple() public view {
        assertEq(index.bucketOf(T0, T1, 3000), keccak256(abi.encode(T0, T1, uint24(3000))));
        assertTrue(index.bucketOf(T0, T1, 3000) != index.bucketOf(T0, T1, 500), "fee tier is part of the key");
        assertTrue(index.bucketOf(T0, T1, 3000) != index.bucketOf(T1, T0, 3000), "token order is part of the key");
    }

    /// @notice An id is filed under the bucket of the triple its `positions` reports — the key the adapter reads.
    function test_file_bucketsByPositionTriple() public {
        _mint(sickle, 1, T0, T1, 3000);
        _mint(sickle, 2, T0, T1, 500);
        _file(safe, sickle, 1);
        _file(safe, sickle, 2);

        uint256[] memory a = index.filedIds(sickle, index.bucketOf(T0, T1, 3000));
        uint256[] memory b = index.filedIds(sickle, index.bucketOf(T0, T1, 500));
        assertEq(a.length, 1);
        assertEq(a[0], 1);
        assertEq(b.length, 1, "a different fee tier is a different pool, so a different bucket");
        assertEq(b[0], 2);

        (bytes32 bucket, bool filed, bool dismissed) = index.entryOf(sickle, 1);
        assertEq(bucket, index.bucketOf(T0, T1, 3000));
        assertTrue(filed);
        assertFalse(dismissed);
    }

    //
    // Consent (through the base)
    //

    function test_file_strangerIsRefused() public {
        _mint(sickle, 1, T0, T1, 3000);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        index.file(sickle, _ids(1));
    }

    function test_file_sickleOwnerAndApprovedFilerAreAdmitted() public {
        _mint(sickle, 1, T0, T1, 3000);
        _mint(sickle, 2, T0, T1, 3000);
        _file(safe, sickle, 1);

        vm.prank(safe);
        index.setFiler(keeper, true);
        _file(keeper, sickle, 2);
        assertEq(index.bucketLength(sickle, index.bucketOf(T0, T1, 3000)), 2);
    }

    //
    // Ownership hook
    //

    function test_file_refusesAnIdTheHolderDoesNotHold() public {
        _mint(stranger, 1, T0, T1, 3000);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 1, stranger));
        index.file(sickle, _ids(1));
    }

    /// @notice A burned id reverts `ownerOf` on the NPM; the hook reads that as "nobody" instead of reverting.
    function test_file_burnedIdIsNotHeld() public {
        _mint(sickle, 1, T0, T1, 3000);
        npm.burnFully(1);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 1, address(0)));
        index.file(sickle, _ids(1));
    }

    /// @notice Once a filed id is burned, anyone can prune it — the read path already skips it.
    function test_prune_burnedIdIsPermissionless() public {
        _mint(sickle, 1, T0, T1, 3000);
        _file(safe, sickle, 1);
        npm.burnFully(1);

        vm.prank(stranger);
        index.prune(sickle, _ids(1));
        assertEq(index.bucketLength(sickle, index.bucketOf(T0, T1, 3000)), 0);
    }

    /// @notice A full bucket reclaims a burned entry rather than refusing the new id.
    function test_file_fullBucketReclaimsABurnedEntry() public {
        for (uint256 id = 1; id <= 64; ++id) {
            _mint(sickle, id, T0, T1, 3000);
            _file(safe, sickle, id);
        }
        _mint(sickle, 65, T0, T1, 3000);
        bytes32 bucket = index.bucketOf(T0, T1, 3000);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.BucketFull.selector, sickle, bucket));
        index.file(sickle, _ids(65));

        npm.burnFully(7);
        _file(safe, sickle, 65);
        uint256[] memory ids = index.filedIds(sickle, index.bucketOf(T0, T1, 3000));
        assertEq(ids.length, 64);
        assertEq(ids[6], 65, "the burned slot was reused");
    }

    /// @notice A transferred-away id stops being the old holder's: refused for it, fileable for the new one.
    function test_transfer_movesFilingRights() public {
        _mint(sickle, 1, T0, T1, 3000);
        npm.transfer(1, stranger);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, sickle, 1, stranger));
        index.file(sickle, _ids(1));
        _file(stranger, stranger, 1);
    }

    //
    // Bucket hook, fail-open
    //

    function _hostile(MockHostilePositionsNpm.Mode mode) internal returns (V3PositionIndex hostile) {
        MockHostilePositionsNpm bad = new MockHostilePositionsNpm(safe);
        bad.setMode(mode);
        hostile = new V3PositionIndex(address(bad), address(0));
    }

    function _expectUnresolved(V3PositionIndex hostile) internal {
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ConsentedNftPositionIndex.BucketUnresolved.selector, 1));
        hostile.file(safe, _ids(1));
    }

    function test_bucketKey_revertingPositionsIsUnresolved() public {
        _expectUnresolved(_hostile(MockHostilePositionsNpm.Mode.Revert));
    }

    /// @notice A reply shorter than the 12-word tuple is not read at all, even though it reaches word 2.
    function test_bucketKey_shortReplyIsUnresolved() public {
        _expectUnresolved(_hostile(MockHostilePositionsNpm.Mode.Short));
    }

    /// @notice A dirty token word is rejected, not masked into a different pool's bucket.
    function test_bucketKey_dirtyTokenIsUnresolved() public {
        _expectUnresolved(_hostile(MockHostilePositionsNpm.Mode.DirtyToken0));
    }

    function test_bucketKey_oversizedFeeIsUnresolved() public {
        _expectUnresolved(_hostile(MockHostilePositionsNpm.Mode.OversizedFee));
    }
}
