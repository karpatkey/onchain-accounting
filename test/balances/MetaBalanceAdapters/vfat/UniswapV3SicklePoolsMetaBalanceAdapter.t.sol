// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {
    UniswapV3SicklePoolsMetaBalanceAdapter
} from "src/balances/MetaBalanceAdapters/vfat/UniswapV3SicklePoolsMetaBalanceAdapter.sol";
import {V3PositionIndex} from "src/balances/MetaBalanceAdapters/uniswap/V3PositionIndex.sol";
import {HolderFilingConsent} from "src/balances/MetaBalanceAdapters/vfat/HolderFilingConsent.sol";
import {SickleHeldPositions} from "src/balances/MetaBalanceAdapters/vfat/SickleHeldPositions.sol";
import {TickMath} from "src/balances/MetaBalanceAdapters/uniswap/lib/TickMath.sol";
import {FixedPoint128} from "src/balances/MetaBalanceAdapters/uniswap/lib/FixedPoint128.sol";
import {IBalanceAdapter} from "src/balances/IBalanceAdapter.sol";
import {IMetaBalanceAdapter} from "src/balances/IMetaBalanceAdapter.sol";
import {IPositionDescribable} from "src/balances/IPositionDescribable.sol";
import {IPositionEnumerable} from "src/balances/IPositionEnumerable.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {ProtocolIds} from "src/utils/ProtocolIds.sol";
import {PositionKind} from "src/utils/PositionKind.sol";
import {NotAContract} from "src/errors.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Mock_NAVCalculator} from "test/mocks/nav_calculator.sol";
import {
    MockUniswapV3Pool,
    MockPositionManager,
    MockToken
} from "test/balances/MetaBalanceAdapters/uniswap/UniswapV3Mocks.sol";
import {MockTransferablePositionManager} from "test/balances/MetaBalanceAdapters/uniswap/V3PositionIndexMocks.sol";
import {
    MockSickleFactory,
    MockSickle,
    MockRevertingOwnerSickle
} from "test/balances/MetaBalanceAdapters/vfat/SickleMocks.sol";

/// @notice An index-shaped contract reporting a chosen storage generation, for the constructor's binding check.
contract V3IndexBindingStub {
    address public immutable POSITION_MANAGER;
    address public immutable SICKLE_FACTORY;
    uint256 public immutable INDEX_VERSION;

    constructor(address positionManager, address sickleFactory, uint256 version) {
        POSITION_MANAGER = positionManager;
        SICKLE_FACTORY = sickleFactory;
        INDEX_VERSION = version;
    }
}

/// @title UniswapV3SicklePoolsMetaBalanceAdapter unit tests (no fork)
/// @notice Pins that the adapter values exactly the NFTs filed for the account and its admitted Sickle — never a
///         gifted one, never past the shared {SickleHeldPositions.INSTANCE_BUDGET} — with the V3 pools adapter's
///         identity, maths and gating, and that {coverage} shows every held position it does not value.
contract UniswapV3SicklePoolsMetaBalanceAdapterTest is Test {
    Mock_NAVCalculator nav;
    MockTransferablePositionManager npm;
    MockSickleFactory factory;
    V3PositionIndex index;
    UniswapV3SicklePoolsMetaBalanceAdapter meta;

    MockToken usdg; // token0
    MockToken crcl; // token1
    MockUniswapV3Pool pool; // USDG/CRCL 0.3%

    address avatar = makeAddr("avatar");
    address stranger = makeAddr("stranger");
    address sickle;

    function setUp() public {
        nav = new Mock_NAVCalculator();
        npm = new MockTransferablePositionManager();
        factory = new MockSickleFactory();
        index = new V3PositionIndex(address(npm), address(factory));

        usdg = new MockToken("USDG", 6);
        crcl = new MockToken("CRCL", 18);
        nav.registerAsset(address(usdg), 6, "USDG");
        nav.registerAsset(address(crcl), 18, "CRCL");

        pool = new MockUniswapV3Pool(address(usdg), address(crcl), 3000, 60);
        // Tick 0 is inside every minted position's range, so both principal legs are non-zero.
        pool.setSlot0(TickMath.getSqrtRatioAtTick(0), 0);

        sickle = address(new MockSickle(avatar));
        factory.setSickle(avatar, sickle);

        meta = new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), address(index), address(nav), address(factory));
        nav.setMetaInstances(address(meta), _instances());
    }

    //
    // Helpers
    //

    function _mintAt(address owner, uint256 id, uint128 liq, uint128 owed0, uint128 owed1, int24 halfWidth) internal {
        npm.mint(
            owner,
            id,
            MockPositionManager.PositionData({
                token0: address(usdg),
                token1: address(crcl),
                fee: 3000,
                tickLower: -halfWidth,
                tickUpper: halfWidth,
                liquidity: liq,
                feeGrowthInside0LastX128: 0,
                feeGrowthInside1LastX128: 0,
                tokensOwed0: owed0,
                tokensOwed1: owed1
            })
        );
    }

    function _mint(address owner, uint256 id, uint128 liq, uint128 owed0, uint128 owed1) internal {
        _mintAt(owner, id, liq, owed0, owed1, 100);
    }

    function _ids(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _range(uint256 first, uint256 n) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            ids[i] = first + i;
        }
    }

    /// @dev Files `ids` for `holder`, consenting as the holder itself or, for the Sickle, as its owner.
    function _file(address holder, uint256[] memory ids) internal {
        vm.prank(holder == sickle ? avatar : holder);
        index.file(holder, ids);
    }

    function _mintAndFile(address owner, uint256 id, uint128 liq, uint128 owed0, uint128 owed1) internal {
        _mint(owner, id, liq, owed0, owed1);
        _file(owner, _ids(id));
    }

    function _instances() internal view returns (bytes32[] memory ins) {
        ins = new bytes32[](1);
        ins[0] = bytes32(uint256(uint160(address(pool))));
    }

    function _read(address account, address assetFilter)
        internal
        view
        returns (INAVCalculator.PositionBalance[] memory)
    {
        return meta.getAdapterPositionsForInstances(account, _instances(), assetFilter);
    }

    function _assertCoverage(uint256 valued, uint256 held, uint256 dismissed, string memory why) internal view {
        (uint256 v, uint256 h, uint256 d) = meta.coverage(avatar);
        assertEq(v, valued, string.concat(why, ": valued"));
        assertEq(h, held, string.concat(why, ": held"));
        assertEq(d, dismissed, string.concat(why, ": dismissed"));
    }

    function _instanceIds(INAVCalculator.PositionBalance[] memory p) internal pure returns (uint256[] memory out) {
        out = new uint256[](p.length);
        for (uint256 i; i < p.length; ++i) {
            out[i] = uint256(p[i].positionInstanceId);
        }
    }

    //
    // Constructor guards
    //

    function test_constructor_rejectsNonContractPositionManager() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(0), address(index), address(nav), address(factory));

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "PositionManager"));
        new UniswapV3SicklePoolsMetaBalanceAdapter(makeAddr("eoaNpm"), address(index), address(nav), address(factory));
    }

    function test_constructor_rejectsNonContractIndex() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "V3PositionIndex"));
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), address(0), address(nav), address(factory));

        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "V3PositionIndex"));
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), makeAddr("eoaIdx"), address(nav), address(factory));
    }

    /// @notice An index over a different NPM would file ids this adapter then values against the wrong contract.
    function test_constructor_rejectsIndexOverAnotherPositionManager() public {
        MockPositionManager other = new MockPositionManager();
        V3PositionIndex foreign = new V3PositionIndex(address(other), address(factory));
        vm.expectRevert(
            abi.encodeWithSelector(
                UniswapV3SicklePoolsMetaBalanceAdapter.PositionIndexMismatch.selector, address(other), address(npm)
            )
        );
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), address(foreign), address(nav), address(factory));
    }

    /// @notice A v1 (open-filing) index, or one consenting through another Sickle factory, is refused at deploy.
    function test_constructor_rejectsAnIndexOfAnotherGenerationOrFactory() public {
        address v1 = address(new V3IndexBindingStub(address(npm), address(factory), 1));
        vm.expectRevert(abi.encodeWithSelector(SickleHeldPositions.UnsupportedIndexVersion.selector, 1));
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), v1, address(nav), address(factory));

        MockSickleFactory otherFactory = new MockSickleFactory();
        V3PositionIndex otherBinding = new V3PositionIndex(address(npm), address(otherFactory));
        vm.expectRevert(
            abi.encodeWithSelector(
                SickleHeldPositions.IndexSickleFactoryMismatch.selector, address(otherFactory), address(factory)
            )
        );
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), address(otherBinding), address(nav), address(factory));
    }

    function test_constructor_rejectsNonContractNavCalculator() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "NAVCalculator"));
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), address(index), address(0), address(factory));
    }

    function test_constructor_rejectsNonContractSickleFactory() public {
        vm.expectRevert(abi.encodeWithSelector(NotAContract.selector, "SickleFactory"));
        new UniswapV3SicklePoolsMetaBalanceAdapter(address(npm), address(index), address(nav), address(0));
    }

    function test_constructor_pinsImmutables() public view {
        assertEq(address(meta.POSITION_MANAGER()), address(npm));
        assertEq(address(meta.POSITION_INDEX()), address(index));
        assertEq(address(meta.SICKLE_FACTORY()), address(factory));
        assertEq(address(meta.NAV_CALCULATOR()), address(nav));
        assertEq(meta.INSTANCE_BUDGET(), 64);
    }

    //
    // ERC-165
    //

    function test_supportsInterface() public view {
        assertTrue(meta.supportsInterface(type(IMetaBalanceAdapter).interfaceId));
        assertTrue(meta.supportsInterface(type(IBalanceAdapter).interfaceId));
        assertTrue(meta.supportsInterface(type(IPositionDescribable).interfaceId));
        assertTrue(meta.supportsInterface(type(IPositionEnumerable).interfaceId));
        assertTrue(meta.supportsInterface(type(IERC165).interfaceId));
        assertFalse(meta.supportsInterface(0xffffffff));
        assertFalse(meta.supportsInterface(0x80ac58cd), "ERC-721");
    }

    //
    // Only filed positions are valued
    //

    /// @notice The positive control for the whole redesign: a Sickle-held NFT nobody filed is not valued, and
    ///         coverage shows it; filing it is what makes it count.
    function test_unfiledPosition_isNotValuedUntilFiled() public {
        _mint(sickle, 1, 1_000_000, 42, 1337);
        assertEq(_read(avatar, address(0)).length, 0, "held but not filed: not valued");
        _assertCoverage(0, 1, 0, "unfiled");

        _file(sickle, _ids(1));
        assertEq(_read(avatar, address(0)).length, 4, "filed: valued");
        _assertCoverage(1, 1, 0, "filed");
    }

    /// @notice An account with no Sickle still reports its own filed NFTs.
    function test_noSickle_ownLegsOnly() public {
        _mintAndFile(stranger, 1, 1_000_000, 42, 1337);
        assertEq(meta.sickleOf(stranger), address(0));

        INAVCalculator.PositionBalance[] memory p = _read(stranger, address(0));
        assertEq(p.length, 4, "4 legs for the account's own NFT");
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].positionInstanceId, bytes32(uint256(1)));
        }
    }

    /// @notice The shape every live 4663 vault has: the Safe owns nothing directly, the Sickle owns the NFT.
    function test_sickleHeldPositions_areReportedForTheAccount() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        assertEq(npm.balanceOf(avatar), 0, "the account itself holds no NFT");

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4, "the Sickle's 4 legs are the account's");
        assertEq(p[0].positionId, abi.encode(address(pool)));
        assertEq(p[0].positionInstanceId, bytes32(uint256(1)));
    }

    /// @notice Legs from BOTH holders in ONE call, the account's first.
    function test_bothHolders_inOneCall_accountFirst() public {
        _mintAndFile(avatar, 1, 1_000_000, 42, 1337);
        _mintAndFile(sickle, 2, 500_000, 7, 9);

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 8, "4 legs per NFT, two NFTs across two holders");
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].positionId, abi.encode(address(pool)), "one pool, one positionId");
            assertEq(p[i].positionInstanceId, bytes32(uint256(i < 4 ? 1 : 2)), "account legs, then Sickle legs");
        }
    }

    /// @notice A factory entry that fails the reverse `owner()` check contributes NOTHING, even when the foreign
    ///         Sickle's NFT is filed under that Sickle.
    function test_factoryEntryFailingReverseCheck_reportsOnlyOwnLegs() public {
        address foreign = address(new MockSickle(stranger));
        factory.setSickle(avatar, foreign);
        _mintAndFile(avatar, 1, 1_000_000, 42, 1337);
        _mint(foreign, 2, 999_000_000_000, 1, 1);
        vm.prank(foreign);
        index.file(foreign, _ids(2));

        assertEq(meta.sickleOf(avatar), address(0), "both directions must agree");
        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4, "only the account's own NFT");
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].positionInstanceId, bytes32(uint256(1)), "the foreign Sickle's NFT is not borrowed");
        }
    }

    /// @notice A Sickle whose `owner()` reverts is not admitted and does not take the read down.
    function test_sickleWithRevertingOwner_failsOpen() public {
        address broken = address(new MockRevertingOwnerSickle());
        factory.setSickle(avatar, broken);
        _mintAndFile(avatar, 1, 1_000_000, 42, 1337);

        assertEq(meta.sickleOf(avatar), address(0));
        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4, "the account's own legs survive");
        assertEq(p[0].positionInstanceId, bytes32(uint256(1)));
    }

    //
    // Read-time re-verification
    //

    /// @notice A filed id that left the holder is skipped at read time, before anyone prunes it.
    function test_filedIdTransferredAway_isNotValued() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        _mintAndFile(sickle, 2, 500_000, 7, 9);
        npm.transfer(1, stranger);

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4, "only the id still held");
        assertEq(p[0].positionInstanceId, bytes32(uint256(2)));
        _assertCoverage(1, 1, 0, "the stale entry is neither valued nor held");
    }

    /// @notice A filed id that was burned (every vfat re-centre burns one) reads as not held, not as a revert.
    function test_filedIdBurned_isSkipped() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        _mintAndFile(sickle, 2, 500_000, 7, 9);
        npm.burnFully(1);

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4);
        assertEq(p[0].positionInstanceId, bytes32(uint256(2)));
    }

    /// @notice The adapter re-checks the triple rather than trusting the bucket it read the id from.
    /// @dev A real NPM never changes an id's pool; the mock re-mint is the only way to reach this branch, and it is
    ///      what stops a mis-keyed index (or a future index bug) from attributing one pool's NFT to another.
    function test_filedIdWithDifferentTriple_isSkipped() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        MockToken other = new MockToken("OTH", 18);
        nav.registerAsset(address(other), 18, "OTH");
        npm.mint(
            address(0xdead), // keeps the re-mint off the Sickle's enumeration
            1,
            MockPositionManager.PositionData({
                token0: address(usdg),
                token1: address(other),
                fee: 3000,
                tickLower: -100,
                tickUpper: 100,
                liquidity: 1_000_000,
                feeGrowthInside0LastX128: 0,
                feeGrowthInside1LastX128: 0,
                tokensOwed0: 1,
                tokensOwed1: 1
            })
        );
        npm.setOwner(1, sickle);
        assertEq(index.filedIds(sickle, index.bucketOf(address(usdg), address(crcl), 3000))[0], 1, "still filed");
        assertEq(_read(avatar, address(0)).length, 0, "the triple no longer matches this pool");
    }

    /// @notice NFTs in a different pool live in a different bucket and are never walked for this instance.
    function test_otherPoolNfts_areNotWalked() public {
        MockToken other = new MockToken("OTH", 18);
        nav.registerAsset(address(other), 18, "OTH");
        npm.mint(
            sickle,
            9,
            MockPositionManager.PositionData({
                token0: address(usdg),
                token1: address(other),
                fee: 3000,
                tickLower: -100,
                tickUpper: 100,
                liquidity: 1_000_000,
                feeGrowthInside0LastX128: 0,
                feeGrowthInside1LastX128: 0,
                tokensOwed0: 1,
                tokensOwed1: 1
            })
        );
        _file(sickle, _ids(9));
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4, "only the NFT filed under this pool's triple");
        assertEq(p[0].positionInstanceId, bytes32(uint256(1)));
        assertEq(meta.instanceValued(avatar, _instances()[0]), 1, "the other pool's NFT is not counted here");
    }

    //
    // Consent and gifts
    //

    /// @notice A third party cannot write into the Sickle's buckets, so it cannot push dust ahead of real positions.
    function test_strangerCannotFileIntoTheSicklesBucket() public {
        _mint(sickle, 1, 1, 0, 0);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(HolderFilingConsent.NotAuthorised.selector, stranger, sickle));
        index.file(sickle, _ids(1));
    }

    /// @notice 100 dust NFTs gifted into the governed pool: never valued, the real legs are unchanged, and coverage
    ///         shows the gap until the owner dismisses them.
    function test_giftedDustFlood_isNeverValued_andCoverageClearsOnDismiss() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        INAVCalculator.PositionBalance[] memory before = _read(avatar, address(0));
        _assertCoverage(1, 1, 0, "before the gifts");

        uint256[] memory dust = _range(1000, 100);
        for (uint256 i; i < dust.length; ++i) {
            _mint(sickle, dust[i], 1, 0, 0);
        }

        INAVCalculator.PositionBalance[] memory afterGift = _read(avatar, address(0));
        assertEq(afterGift.length, before.length, "the gifts add no legs");
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterGift[i].amount, before[i].amount);
            assertEq(afterGift[i].positionInstanceId, before[i].positionInstanceId);
        }
        _assertCoverage(1, 101, 0, "the gifts are held and unvalued: a visible gap");

        vm.prank(avatar);
        index.dismiss(sickle, dust);
        _assertCoverage(1, 101, 100, "dismissed: valued + dismissed == held");
        assertEq(_read(avatar, address(0)).length, before.length, "dismissal values nothing either");
    }

    /// @notice The round-2 coverage bug: a dismissed gift later leaves the Sickle, nobody calls `undismiss`, and a
    ///         re-centre mints a position nobody files. Only dismissed ids still held count, so the unfiled position
    ///         shows as a gap instead of the stale dismissal offsetting it.
    function test_staleDismissalCannotHideALaterUnfiledPosition() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337); // R
        _mint(sickle, 2, 1, 0, 0); // G, a gift
        vm.prank(avatar);
        index.dismiss(sickle, _ids(2));
        _assertCoverage(1, 2, 1, "R filed, G dismissed");

        npm.transfer(2, stranger); // G leaves; nobody undismisses it
        _mint(sickle, 3, 1_000_000, 0, 0); // R2, a re-centre nobody filed

        assertEq(index.dismissedIds(sickle).length, 1, "the stale dismissal is still listed");
        _assertCoverage(1, 2, 0, "the stale dismissal no longer counts");
        (uint256 v, uint256 h, uint256 d) = meta.coverage(avatar);
        assertLt(v + d, h, "the unfiled re-centre reads as a gap");
    }

    //
    // Shared budget
    //

    /// @notice Sickle first: with 60 filed for the Sickle, the account gets the last 4 of the 64-entry budget.
    function test_sickleTakes60_accountGetsTheRemaining4() public {
        for (uint256 id = 1; id <= 60; ++id) {
            _mintAt(sickle, id, 1_000_000, 0, 0, int24(int256(60 * id)));
        }
        _file(sickle, _range(1, 60));
        for (uint256 id = 101; id <= 105; ++id) {
            _mintAt(avatar, id, 1_000_000, 0, 0, 60);
        }
        _file(avatar, _range(101, 5));

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        uint256[] memory seen = _instanceIds(p);
        uint256 own;
        bool saw105;
        for (uint256 i; i < seen.length; ++i) {
            if (seen[i] > 100) ++own;
            if (seen[i] == 105) saw105 = true;
        }
        assertEq(own, 4 * 2, "4 account positions x 2 principal legs");
        assertFalse(saw105, "the account's 5th filed id is past the budget");
        assertEq(seen[0], 101, "account rows come first");
        assertEq(meta.instanceValued(avatar, _instances()[0]), 64);
        _assertCoverage(64, 65, 0, "the position past the budget is a visible gap");
    }

    /// @notice A full Sickle bucket leaves the account nothing; coverage shows it.
    function test_fullSickleBucket_crowdsOutTheAccount() public {
        for (uint256 id = 1; id <= 64; ++id) {
            _mintAt(sickle, id, 1_000_000, 0, 0, int24(int256(60 * id)));
        }
        _file(sickle, _range(1, 64));
        _mintAndFile(avatar, 200, 1_000_000, 0, 0);

        uint256[] memory seen = _instanceIds(_read(avatar, address(0)));
        for (uint256 i; i < seen.length; ++i) {
            assertTrue(seen[i] != 200, "the account's position is not walked");
        }
        _assertCoverage(64, 65, 0, "the account's position is a visible gap");
    }

    //
    // Identity, gating, valuation
    //

    /// @notice Every identity field on a Sickle-held leg, and the exact positionId bytes.
    function test_identityFields_onSickleHeldLegs() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        assertEq(p.length, 4);

        bytes memory expectedPid = abi.encode(address(pool));
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].positionId, expectedPid, "positionId = abi.encode(pool)");
            assertEq(p[i].balanceAdapter, address(meta));
            assertEq(p[i].protocolBrand, ProtocolIds.UNISWAP);
            assertEq(p[i].protocolId, ProtocolIds.UNISWAP_V3);
            assertEq(p[i].protocolSubId, ProtocolIds.UNISWAP_V3);
            assertFalse(p[i].isDebt);
            assertFalse(p[i].isLocked, "LP liquidity and unclaimed fees are always withdrawable");
            assertEq(p[i].positionInstanceId, bytes32(uint256(1)), "the NFT id rides here");
        }
        assertEq(uint8(p[0].positionKind), uint8(PositionKind.Supplied));
        assertEq(uint8(p[1].positionKind), uint8(PositionKind.Supplied));
        assertEq(uint8(p[2].positionKind), uint8(PositionKind.Fees));
        assertEq(uint8(p[3].positionKind), uint8(PositionKind.Fees));
        assertEq(p[0].balanceAsset.asset, address(usdg));
        assertEq(p[1].balanceAsset.asset, address(crcl));
        assertEq(p[2].amount, 42, "settled tokensOwed0 with no fee growth");
        assertEq(p[3].amount, 1337, "settled tokensOwed1 with no fee growth");
    }

    /// @notice Fees are NOT `tokensOwed`: a never-poked position with non-zero fee growth reports the accrual.
    function test_fees_accrueWithoutAPoke() public {
        _mintAndFile(sickle, 1, 1_000_000, 0, 0);
        pool.setFeeGrowthGlobal(2 * FixedPoint128.Q128, 0);

        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(0));
        uint256 usdgFee;
        for (uint256 i; i < p.length; ++i) {
            if (p[i].positionKind == PositionKind.Fees && p[i].balanceAsset.asset == address(usdg)) {
                usdgFee = p[i].amount;
            }
        }
        assertEq(usdgFee, 2 * 1_000_000, "feeGrowthInside-since-poke, with tokensOwed zero");
    }

    function test_assetFilter() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        INAVCalculator.PositionBalance[] memory p = _read(avatar, address(usdg));
        assertEq(p.length, 2, "Supplied + Fees, USDG only");
        for (uint256 i; i < p.length; ++i) {
            assertEq(p[i].balanceAsset.asset, address(usdg));
        }
        assertEq(_read(avatar, makeAddr("unrelatedToken")).length, 0, "a filter matching neither pool token");
    }

    /// @notice Unregistering either pool token drops the whole instance for both holders, and coverage counts
    ///         those positions as not valued.
    function test_unregisteredToken_dropsWholeInstance_andShowsInCoverage() public {
        _mintAndFile(avatar, 1, 1_000_000, 42, 1337);
        _mintAndFile(sickle, 2, 500_000, 7, 9);
        assertEq(_read(avatar, address(0)).length, 8);
        _assertCoverage(2, 2, 0, "registered");

        nav.unregisterAssetHelper(address(crcl));
        assertEq(_read(avatar, address(0)).length, 0, "one unregistered leg drops the instance for both holders");
        _assertCoverage(0, 2, 0, "unregistered: nothing valued");
    }

    /// @notice A reverting pool is dropped for both holders, and coverage counts it as nothing valued instead of
    ///         reverting itself.
    function test_revertingPool_isolatesBothHolders_andCoverageStillAnswers() public {
        _mintAndFile(avatar, 1, 1_000_000, 42, 1337);
        _mintAndFile(sickle, 2, 500_000, 7, 9);
        pool.setSlot0Reverts(true);
        assertEq(_read(avatar, address(0)).length, 0, "the instance is dropped for both holders");
        _assertCoverage(0, 2, 0, "a reverting instance counts zero");
    }

    function test_positionLabels() public view {
        string[] memory labels = meta.positionLabels(abi.encode(address(pool)));
        assertEq(labels.length, 2);
        assertEq(labels[0], "AMM Liquidity Pool");
        assertEq(labels[1], "USDG/CRCL 0.3%");

        assertEq(meta.positionLabels(abi.encode(address(0xC0DE1E55))).length, 1, "an unreadable pool: category only");
        assertEq(meta.positionLabels(hex"01").length, 0, "a malformed positionId");
    }

    /// @notice `positionIds()` enumerates the governed set, byte-identical to the emitted `positionId`.
    function test_positionIds_matchEmittedPositionIds() public {
        _mintAndFile(sickle, 1, 1_000_000, 42, 1337);
        bytes[] memory ids = meta.positionIds();
        assertEq(ids.length, 1);
        assertEq(ids[0], abi.encode(address(pool)));

        INAVCalculator.PositionBalance[] memory p = meta.getAdapterPositions(avatar, address(0));
        assertEq(p.length, 4, "the governed-set read sees the Sickle's legs");
        assertEq(p[0].positionId, ids[0]);
    }

    function test_noArgMethods() public view {
        (address[] memory assets, uint256[] memory amounts, bool[] memory debts) = meta.getAdapterBalances(avatar);
        assertEq(assets.length, 0);
        assertEq(amounts.length, 0);
        assertEq(debts.length, 0);
        (uint256 amount, bool found) = meta.getAdapterBalanceForAsset(avatar, address(usdg));
        assertEq(amount, 0);
        assertFalse(found);
        assertEq(meta.underlyingAssetsSupported().length, 2, "the governed pool's two tokens");
    }

    function test_underlyingAssetsForInstances() public view {
        address[] memory a = meta.underlyingAssetsSupportedForInstances(_instances());
        assertEq(a.length, 2);
        assertEq(a[0], address(usdg));
        assertEq(a[1], address(crcl));
    }

    //
    // Gas — cold, distinct ticks per position
    //

    /// @dev Upper bounds ~8% above the cold cost measured on these mocks (64 Sickle: 6,943,960; 32 + 32:
    ///      7,572,638); a regression that makes the walk materially dearer trips these before it reaches an
    ///      `eth_call` cap. A split read costs more than the same count on one holder, and the gap grows with the row
    ///      count (measured +10k at 1 + 1, +210k at 16 + 16, +630k at 32 + 32), so the two-holder case gets its own pin.
    uint256 internal constant GAS_PIN_FULL_SICKLE = 7_500_000;
    uint256 internal constant GAS_PIN_SPLIT = 8_200_000;

    function _coolAll() internal {
        vm.cool(address(meta));
        vm.cool(address(npm));
        vm.cool(address(index));
        vm.cool(address(pool));
        vm.cool(address(nav));
        vm.cool(address(factory));
        vm.cool(sickle);
        vm.cool(avatar);
    }

    function _measuredRead() internal returns (uint256 used, uint256 legs) {
        bytes32[] memory ins = _instances();
        _coolAll();
        uint256 g = gasleft();
        INAVCalculator.PositionBalance[] memory p = meta.getAdapterPositionsForInstances(avatar, ins, address(0));
        used = g - gasleft();
        legs = p.length;
    }

    /// @notice A full 64-entry Sickle bucket, every position with its own tick pair, read cold.
    function test_gas_fullSickleBucket_cold() public {
        pool.setFeeGrowthGlobal(5 * FixedPoint128.Q128, 3 * FixedPoint128.Q128);
        for (uint256 id = 1; id <= 64; ++id) {
            int24 w = int24(int256(60 * id));
            _mintAt(sickle, id, 1_000_000, 1, 1, w);
            pool.setTickFeeGrowth(-w, id, id);
            pool.setTickFeeGrowth(w, id, id);
        }
        _file(sickle, _range(1, 64));

        (uint256 used, uint256 legs) = _measuredRead();
        emit log_named_uint("cold gas, 64 Sickle positions", used);
        assertEq(legs, 64 * 4);
        assertLt(used, GAS_PIN_FULL_SICKLE);
    }

    /// @notice 32 positions per holder, both populated, read cold.
    function test_gas_splitAcrossBothHolders_cold() public {
        pool.setFeeGrowthGlobal(5 * FixedPoint128.Q128, 3 * FixedPoint128.Q128);
        for (uint256 id = 1; id <= 64; ++id) {
            int24 w = int24(int256(60 * id));
            _mintAt(id <= 32 ? sickle : avatar, id, 1_000_000, 1, 1, w);
            pool.setTickFeeGrowth(-w, id, id);
            pool.setTickFeeGrowth(w, id, id);
        }
        _file(sickle, _range(1, 32));
        _file(avatar, _range(33, 32));

        (uint256 used, uint256 legs) = _measuredRead();
        emit log_named_uint("cold gas, 32 Sickle + 32 account positions", used);
        assertEq(legs, 64 * 4);
        assertLt(used, GAS_PIN_SPLIT);
    }
}
