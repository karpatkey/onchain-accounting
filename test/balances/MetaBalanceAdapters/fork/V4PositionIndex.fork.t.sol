// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {TestEnvConfigurator} from "test/TestEnvConfigurator.sol";
import {V4PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/v4/V4PositionIndex.sol";
import {ConsentedNftPositionIndex} from "src/balances/MetaBalanceAdapters/vfat/ConsentedNftPositionIndex.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {IV4PositionManager, PoolKey} from "src/balances/MetaBalanceAdapters/uniswap/v4/IUniswapV4.sol";

interface IERC721Minimal {
    function transferFrom(address from, address to, uint256 tokenId) external;
}

/// @notice The one read this suite needs from the open-filing v1 index deployed on 4663, which this source no longer
///         contains: its whole per-holder list, stale entries included.
interface IV4PositionIndexV1 {
    function indexedTokenIds(address holder) external view returns (uint256[] memory);
}

/// @title V4PositionIndexForkTest
/// @notice The v2 consented index against the live Uniswap V4 PositionManager and vfat SickleFactory on Robinhood
///         Chain (chain id 4663), populated the way production will be: the vault's Safe files its Sickle's live ids,
///         read off the deployed v1 index.
///
/// @dev **What is true at {FORK_BLOCK} = 90,186,157** (all measured, 16 Oct 2026):
///        - `tokenOfOwnerByIndex` is absent from `0x58daec31…4fa7` — the premise the whole contract exists for.
///        - `balanceOf(SICKLE) == 8`, and those eight ids are {liveIds}.
///        - The v1 index `0x025e980A…D301` holds 20 filed ids for the Sickle, 8 of them live.
///        - 2475032 is BURNED (`ownerOf` reverts `NOT_MINTED`); `nextTokenId() == 3855591`, so that id was never
///          minted.
///        - 3214040 and 3270386 share the USDG/META 0.3% pool `0x5875d407…ae36`.
///
/// @dev Unrun in CI without an archive RPC for 4663; correct by construction against the facts above.
contract V4PositionIndexForkTest is TestEnvConfigurator {
    uint256 public constant FORK_BLOCK = 90_186_157;

    address public constant POSITION_MANAGER = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;
    address public constant SICKLE_FACTORY = 0x3575Aa02Ae85D8Cd2AaE6DCaA5D8750cFc9622e6;
    address public constant V1_INDEX = 0x025e980Ad119Db4656DFdeF6C5B170eA51A5D301;
    address public constant SAFE = 0x01F18eadd996e41235A9155Ec9aF5878c6ED6294;
    address public constant SICKLE = 0x6f94B45B68d9d446706436eB9D55E3a600a723Ba;

    bytes32 public constant META_POOL = 0x5875d407a42965b0e768c8925cea290e06fa50603ef34fc99eb92a1050e6ae36;

    uint256 public constant BURNED_TOKEN = 2475032;
    uint256 public constant NEVER_MINTED = 3855591;

    V4PositionIndex internal index;
    IV4PositionManager internal posm = IV4PositionManager(POSITION_MANAGER);
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        uint256 fork_ = createForkWithCadence(getAlchemyUrl("robinhood-mainnet"));
        vm.selectFork(fork_);
        vm.rollFork(FORK_BLOCK);
        index = new V4PositionIndex(POSITION_MANAGER, SICKLE_FACTORY);
    }

    /// @notice The eight V4 positions the Sickle holds at {FORK_BLOCK}.
    function liveIds() internal pure returns (uint256[] memory ids) {
        ids = new uint256[](8);
        ids[0] = 3214040;
        ids[1] = 3270258;
        ids[2] = 3270259;
        ids[3] = 3270386;
        ids[4] = 3270387;
        ids[5] = 3270388;
        ids[6] = 3271001;
        ids[7] = 3272091;
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    /// @dev The v1 list for `holder`, kept to the ids `holder` still owns (`ownerOf` reverts for a burned one).
    function _liveFromV1(address holder) internal view returns (uint256[] memory live) {
        uint256[] memory all = IV4PositionIndexV1(V1_INDEX).indexedTokenIds(holder);
        live = new uint256[](all.length);
        uint256 n;
        for (uint256 i; i < all.length; ++i) {
            try posm.ownerOf(all[i]) returns (address owner) {
                if (owner == holder) live[n++] = all[i];
            } catch {}
        }
        assembly ("memory-safe") {
            mstore(live, n)
        }
    }

    function _fileAsSafe(uint256[] memory ids) internal {
        vm.prank(SAFE);
        index.file(SICKLE, ids);
    }

    /// @notice The premise: V4's PositionManager is Solmate ERC721, with no enumeration to walk.
    function test_positionManagerIsNotEnumerable() public {
        (bool ok,) = POSITION_MANAGER.staticcall(
            abi.encodeWithSignature("tokenOfOwnerByIndex(address,uint256)", SICKLE, uint256(0))
        );
        assertFalse(ok, "no enumeration extension on chain");
        assertEq(posm.balanceOf(SICKLE), 8, "balanceOf works, which is why coverage can have a denominator");
    }

    /// @notice The migration path: the Safe (the Sickle's verified owner on the real SickleFactory) files the live
    ///         ids found on the v1 index, and each lands in the bucket of the pool its own PoolKey hashes to.
    function test_safeFilesTheSicklesLiveIdsFromTheV1Index() public {
        assertEq(IV4PositionIndexV1(V1_INDEX).indexedTokenIds(SICKLE).length, 20, "twenty ever filed on v1");
        uint256[] memory live = _liveFromV1(SICKLE);
        uint256[] memory expected = liveIds();
        assertEq(live.length, expected.length, "eight of them live");
        assertEq(index.canFile(SAFE, SICKLE), true, "the two-way vfat check admits the Safe");

        _fileAsSafe(live);

        for (uint256 i; i < live.length; ++i) {
            (PoolKey memory key,) = posm.getPoolAndPositionInfo(live[i]);
            (bytes32 bucket, bool filed, bool dismissed) = index.entryOf(SICKLE, live[i]);
            assertTrue(filed);
            assertFalse(dismissed);
            assertEq(bucket, keccak256(abi.encode(key)), "bucket = the pool id the adapter derives");
        }
        assertEq(index.bucketLength(SICKLE, META_POOL), 2, "3214040 and 3270386 share the META pool");
    }

    function test_strangerCannotFile() public {
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, SICKLE));
        vm.prank(stranger);
        index.file(SICKLE, _ids(3214040));
    }

    /// @notice A burned id is the residue of every vfat rebalance, and the v1 list is full of them: refused, not
    ///         filed.
    function test_burnedOrUnmintedIdIsNotHeld() public {
        vm.expectRevert(
            abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, SICKLE, BURNED_TOKEN, address(0))
        );
        _fileAsSafe(_ids(BURNED_TOKEN));

        vm.expectRevert(
            abi.encodeWithSelector(ConsentedNftPositionIndex.NotHeld.selector, SICKLE, NEVER_MINTED, address(0))
        );
        _fileAsSafe(_ids(NEVER_MINTED));
    }

    function test_pruneRefusesALiveEntry() public {
        _fileAsSafe(_ids(3214040));
        vm.expectRevert(
            abi.encodeWithSelector(ConsentedNftPositionIndex.EntryStillValid.selector, SICKLE, uint256(3214040))
        );
        index.prune(SICKLE, _ids(3214040));
    }

    /// @notice The rebalance shape, driven through the real ERC721: ownership moves, the entry goes stale, and anyone
    ///         may prune it; the other entry in the bucket survives.
    function test_aRealTransferMakesAnEntryPrunable() public {
        _fileAsSafe(liveIds());

        vm.prank(SICKLE);
        IERC721Minimal(POSITION_MANAGER).transferFrom(SICKLE, stranger, 3214040);

        vm.prank(stranger);
        index.prune(SICKLE, _ids(3214040));
        (, bool filed,) = index.entryOf(SICKLE, 3214040);
        assertFalse(filed);
        uint256[] memory left = index.filedIds(SICKLE, META_POOL);
        assertEq(left.length, 1);
        assertEq(left[0], 3270386);
    }

    /// @notice The deployed v1 index cannot stand in for a v2 one: it does not answer `INDEX_VERSION`.
    function test_theV1IndexIsNotAV2Index() public view {
        (bool ok, bytes memory ret) = V1_INDEX.staticcall(abi.encodeWithSignature("INDEX_VERSION()"));
        assertTrue(!ok || ret.length < 32, "v1 has no INDEX_VERSION");
        assertEq(index.INDEX_VERSION(), 2);
    }
}
