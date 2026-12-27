// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {ICustomPriceFeed} from "src/prices/ICustomPriceFeed.sol";
import {INavSourcedPriceFeed} from "src/prices/INavSourcedPriceFeed.sol";
import {DeriveCelestiaSpot_CustomPriceFeed as Feed} from "src/prices/protocols/DeriveCelestiaSpot_CustomPriceFeed.sol";
import {DeriveSpotBlobBuilder as B} from "test/prices/protocols/derive/DeriveSpotBlobBuilder.sol";
import {DeriveSpotFixture as F} from "test/prices/protocols/derive/DeriveSpotFixture.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";
// forge-lint: disable-next-line(unaliased-plain-import)
import "src/errors.sol";

/// @notice Constructs the feed from a NON-test contract so a constructor revert is catchable (see
///         `ETHPlusDeployer`: `new` inside a test contract becomes a cheatcode under dynamic test linking).
contract SpotFeedDeployer {
    function deploy(address vapp, bytes32 vkey, address verifier, address asset, bytes16 currency)
        external
        returns (address)
    {
        return address(new Feed(vapp, vkey, verifier, asset, currency));
    }
}

/// @title DeriveCelestiaSpot_CustomPriceFeed unit tests (no fork)
/// @dev Real fixtures (`test/integration/derive-celestia/spot_*.json`, built by
///      `script/test/derive-celestia-price-proof.py` from real Derive batches and checked against the commitment
///      VAPP recorded) prove the happy path and the other-market refusal; synthetic blobs (`DeriveSpotBlobBuilder`)
///      break one decode rule at a time. VAPP's views are mocked; the proof, the tree and the decode are not.
contract DeriveCelestiaSpotFeedTest is Test {
    bytes32 internal constant VKEY = 0x00bc954fe627a8c36173e608608795425e22b4134914c7da5bd233b4718c855b;
    address internal constant VERIFIER = 0x3B6041173B80E77f038f3F2C0f9744f04837185e;
    bytes16 internal constant HYPE = bytes16("HYPE");
    /// @dev A synthetic batch lands "now"; its last operation is `L` and its HYPE price 5 s older.
    uint32 internal constant T0 = 1_800_000_000;

    address internal vapp = makeAddr("vapp");
    Mock_ERC20 internal asset;
    Feed internal feed;

    string internal constant A = "spot_hype_26528462.json";
    string internal constant C1 = "spot_hype_16452971.json";
    string internal constant C2 = "spot_hype_16456777.json";
    string internal constant C3 = "spot_hype_16464502.json";

    function setUp() public {
        vm.etch(vapp, hex"00");
        vm.mockCall(vapp, abi.encodeWithSignature("programVKey()"), abi.encode(VKEY));
        vm.mockCall(vapp, abi.encodeWithSignature("verifier()"), abi.encode(VERIFIER));
        asset = new Mock_ERC20("HYPE", 18);
        feed = new Feed(vapp, VKEY, VERIFIER, address(asset), HYPE);
    }

    // ─────────────────────────────────────────────────────────────── helpers

    function _mock(bytes32 epoch, uint256 lastOp) internal {
        vm.mockCall(vapp, abi.encodeWithSignature("celestiaLastCommitment()"), abi.encode(epoch));
        vm.mockCall(vapp, abi.encodeWithSignature("lastOpTimestamp()"), abi.encode(uint64(lastOp)));
    }

    /// @dev VAPP as it stood when the recorded batch landed, then `update` with that batch's real proof.
    function _updateReal(string memory file) internal returns (F.Batch memory b) {
        string memory json = F.load(file);
        b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.ethTime);
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));
    }

    function _synth(uint256 price18, uint32 t1) internal pure returns (B.Blob memory) {
        return B.build(B.entry(HYPE, price18, t1), 40);
    }

    function _updateSynth(B.Blob memory b, uint256 lastOp, uint256 nowTs) internal {
        _mock(b.commitment, lastOp);
        vm.warp(nowTs);
        feed.update(B.firstShare(b), B.priceProof(b));
    }

    /// @dev The proof arguments of a synthetic blob, built BEFORE `vm.expectRevert`: building them calls the sha256
    ///      precompile, and an armed expectRevert would be consumed by that call instead of by `update`.
    function _args(B.Blob memory b)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory, Feed.PriceProof memory)
    {
        return (B.firstShare(b), B.priceProof(b));
    }

    function _expect(bytes4 selector, bytes memory args) internal {
        vm.expectRevert(bytes.concat(selector, args));
    }

    // ─────────────────────────────────────────────────────────────── real batches

    function test_updateStoresProvenPrice() public {
        string memory json = F.load(A);
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.ethTime);

        uint256 price8 = b.price18 / 1e10;
        vm.expectEmit(true, false, false, true, address(feed));
        emit Feed.PriceUpdated(price8, b.timestamp, b.commitment);
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));

        assertEq(price8, 6_476_840_082, "fixture: HYPE 64.76840082899881 USD floored to 8 decimals");
        (uint256 p, bool stale) = feed.getLatestPrice();
        assertEq(p, price8, "stored price8 = floor(price18 / 1e10)");
        assertFalse(stale, "fresh");
        assertEq(feed.decimals(), 8, "decimals");
        (uint80 round, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answered) = feed.latestRoundData();
        assertEq(updatedAt, b.timestamp, "updatedAt = the price item's own timestamp");
        assertEq(startedAt, b.timestamp);
        assertEq(answer, int256(price8));
        assertEq(round, 0);
        assertEq(answered, 0);
        assertLt(updatedAt, b.ethTime, "the price is older than the block of the submit");
        (uint256 gu, uint256 gh) = feed.governingFeedFreshness();
        assertEq(gu, b.timestamp);
        assertEq(gh, 3600);
        (uint256 lp, uint256 lt, bytes32 le) = feed.latest();
        assertEq(lp, price8);
        assertEq(lt, b.timestamp);
        assertEq(le, b.commitment);
    }

    /// @notice Four real batches (one at the fund's fork block, three from 70 consecutive recorded ones): each
    ///         proves, decodes and stores floor(price18 / 1e10) at the item's timestamp.
    function test_updateStoresProvenPrice_recordedBatches() public {
        string[4] memory files = [A, C1, C2, C3];
        for (uint256 i; i < files.length; ++i) {
            Feed f = new Feed(vapp, VKEY, VERIFIER, address(asset), HYPE);
            string memory json = F.load(files[i]);
            F.Batch memory b = F.batch(json);
            _mock(b.commitment, b.lastOp);
            vm.warp(b.ethTime);
            f.update(F.firstShare(json), F.priceProof(json, ".price"));
            (uint256 p, uint256 t,) = f.latest();
            assertEq(p, b.price18 / 1e10, files[i]);
            assertEq(t, b.timestamp, files[i]);
            assertGt(p, 50e8, "HYPE above 50 USD in the sample");
            assertLt(p, 80e8, "HYPE below 80 USD in the sample");
        }
    }

    function test_refusesAlteredBytes() public {
        string memory json = F.load(A);
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.ethTime);
        Feed.PriceProof memory p = F.priceProof(json, ".price");
        uint256 header = p.shares[0].index == 0 ? 34 : 30;
        uint256 at = header + p.entryOffset + 18; // the first price byte after `fe`
        require(at < 512, "price byte is in the first share");
        p.shares[0].share[at] = bytes1(uint8(p.shares[0].share[at]) ^ 0x01);
        vm.expectRevert(Feed.InvalidShareProof.selector);
        feed.update(F.firstShare(json), p);
    }

    /// @dev Altering the blob's first share breaks the count proof just the same.
    function test_refusesAlteredFirstShare() public {
        string memory json = F.load(A);
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.ethTime);
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first = F.firstShare(json);
        first.share[200] = bytes1(uint8(first.share[200]) ^ 0x01);
        vm.expectRevert(Feed.InvalidShareProof.selector);
        feed.update(first, F.priceProof(json, ".price"));
    }

    /// @notice A newer batch landed (VAPP holds its commitment): the older batch's real proof no longer verifies.
    function test_refusesOlderBatchAfterNewer() public {
        string memory olderJson = F.load(C1);
        string memory newerJson = F.load(C2);
        F.Batch memory newer = F.batch(newerJson);
        _mock(newer.commitment, newer.lastOp);
        vm.warp(newer.ethTime);
        vm.expectRevert(Feed.InvalidShareProof.selector);
        feed.update(F.firstShare(olderJson), F.priceProof(olderJson, ".price"));

        // the older first share with the newer batch's price shares fails the same way
        vm.expectRevert(Feed.InvalidShareProof.selector);
        feed.update(F.firstShare(olderJson), F.priceProof(newerJson, ".price"));

        // control: the newer batch's own proof passes
        feed.update(F.firstShare(newerJson), F.priceProof(newerJson, ".price"));
        (, uint256 t,) = feed.latest();
        assertEq(t, newer.timestamp);
    }

    /// @notice The other currencies' real entries (KHYPE, HEMIBTC, ETH) of the same batch, proven correctly, are
    ///         refused by the HYPE feed: wrong market.
    function test_refusesAnotherMarket() public {
        string memory json = F.load("spot_other_markets_16452971.json");
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.ethTime);

        bytes16[3] memory names = [bytes16("KHYPE"), bytes16("HEMIBTC"), bytes16("ETH")];
        string[3] memory keys = [".markets.KHYPE.price", ".markets.HEMIBTC.price", ".markets.ETH.price"];
        for (uint256 i; i < 3; ++i) {
            // the proofs are real: the entry's shares verify against the commitment, the name is what is wrong
            _expect(Feed.WrongMarket.selector, abi.encode(names[i]));
            feed.update(F.firstShare(json), F.priceProof(json, keys[i]));
        }

        // control: HYPE's own entry of the same blob is accepted
        string memory hype = F.load(C1);
        assertEq(F.batch(hype).commitment, b.commitment, "same blob");
        feed.update(F.firstShare(hype), F.priceProof(hype, ".price"));
        (uint256 p,) = feed.getLatestPrice();
        assertEq(p, F.batch(hype).price18 / 1e10);
    }

    function test_refusesReplay() public {
        F.Batch memory b = _updateReal(A);
        string memory json = F.load(A);
        vm.expectRevert(abi.encodeWithSelector(Feed.NotNewer.selector, b.timestamp, b.timestamp));
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));
    }

    /// @notice A proof of an older price after a newer one landed is refused, even while its batch is current.
    function test_refusesOlderPriceAfterNewer() public {
        B.Blob memory older = _synth(60e18, T0 + 50);
        B.Blob memory newer = _synth(61e18, T0 + 100);
        _updateSynth(newer, T0 + 105, T0 + 400);
        (, uint256 stored,) = feed.latest();
        assertEq(stored, T0 + 100);

        _mock(older.commitment, T0 + 55);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(older);
            vm.expectRevert(abi.encodeWithSelector(Feed.NotNewer.selector, uint256(T0 + 50), uint256(T0 + 100)));
            feed.update(f_, p_);
        }
        // the same timestamp with another price is a replay too
        B.Blob memory same = _synth(99e18, T0 + 100);
        _mock(same.commitment, T0 + 105);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(same);
            vm.expectRevert(abi.encodeWithSelector(Feed.NotNewer.selector, uint256(T0 + 100), uint256(T0 + 100)));
            feed.update(f_, p_);
        }
        (uint256 p,) = feed.getLatestPrice();
        assertEq(p, 61e8, "the stored price is untouched");
    }

    function test_refusesBatchOlderThanLimit() public {
        string memory json = F.load(A);
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);

        vm.warp(b.lastOp + 30 minutes + 1);
        vm.expectRevert(abi.encodeWithSelector(Feed.BatchNotCurrent.selector, b.lastOp));
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));

        vm.warp(b.lastOp + 30 minutes); // exactly the limit passes
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));
        (uint256 p,) = feed.getLatestPrice();
        assertGt(p, 0);
    }

    /// @notice A VAPP whose last operation is after now (a rotated root, a bad clock) is refused, not underflowed.
    function test_refusesBatchFromFuture() public {
        string memory json = F.load(A);
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.lastOp - 1);
        vm.expectRevert(abi.encodeWithSelector(Feed.BatchNotCurrent.selector, b.lastOp));
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));
    }

    function test_refusesWhenProgramChanges() public {
        string memory json = F.load(A);
        F.Batch memory b = F.batch(json);
        _mock(b.commitment, b.lastOp);
        vm.warp(b.ethTime);

        bytes32 otherKey = bytes32(uint256(1));
        vm.mockCall(vapp, abi.encodeWithSignature("programVKey()"), abi.encode(otherKey));
        vm.expectRevert(abi.encodeWithSelector(Feed.ProgramChanged.selector, otherKey, VERIFIER));
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));

        vm.mockCall(vapp, abi.encodeWithSignature("programVKey()"), abi.encode(VKEY));
        vm.mockCall(vapp, abi.encodeWithSignature("verifier()"), abi.encode(address(0xBEEF)));
        vm.expectRevert(abi.encodeWithSelector(Feed.ProgramChanged.selector, VKEY, address(0xBEEF)));
        feed.update(F.firstShare(json), F.priceProof(json, ".price"));
    }

    // ─────────────────────────────────────────────────────────────── synthetic blobs: one decode rule each

    function test_syntheticHappyPath() public {
        B.Blob memory b = _synth(65.123456789012345678e18, T0 + 95);
        _updateSynth(b, T0 + 100, T0 + 700);
        (uint256 p, bool stale) = feed.getLatestPrice();
        assertEq(p, 65.12345678e8, "floored, not rounded");
        assertFalse(stale);
    }

    /// @dev The head crosses a share boundary: two shares are joined.
    function test_entryAcrossTwoShares() public {
        B.Blob memory b = B.build(B.entry(HYPE, 70e18, T0 + 95), 448);
        Feed.PriceProof memory p = B.priceProof(b);
        assertEq(p.shares.length, 2, "the entry head straddles shares 0 and 1");
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);
        feed.update(B.firstShare(b), p);
        (uint256 price,) = feed.getLatestPrice();
        assertEq(price, 70e8);
    }

    function test_narrowPriceTagAccepted() public {
        B.Entry memory e = B.entry(HYPE, 5e18, T0 + 95);
        e.wide = false; // 0xfd u64: up to 18.4 USD
        B.Blob memory b = B.build(e, 40);
        _updateSynth(b, T0 + 100, T0 + 700);
        (uint256 price,) = feed.getLatestPrice();
        assertEq(price, 5e8);
    }

    function test_refusesPriceLagAndFuture() public {
        uint256 lastOp = T0 + 1000;
        // a price after its batch's last operation
        B.Blob memory fut = _synth(60e18, uint32(lastOp + 1));
        _mock(fut.commitment, lastOp);
        vm.warp(lastOp + 400);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(fut);
            vm.expectRevert(abi.encodeWithSelector(Feed.PriceFromFuture.selector, lastOp + 1, lastOp));
            feed.update(f_, p_);
        }

        // a price more than 300 s before it
        B.Blob memory old = _synth(60e18, uint32(lastOp - 301));
        _mock(old.commitment, lastOp);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(old);
            vm.expectRevert(abi.encodeWithSelector(Feed.PriceTooOld.selector, lastOp - 301, lastOp));
            feed.update(f_, p_);
        }

        // exactly 300 s passes, and so does the same instant
        B.Blob memory edge = _synth(60e18, uint32(lastOp - 300));
        _updateSynth(edge, lastOp, lastOp + 400);
        (, uint256 t,) = feed.latest();
        assertEq(t, lastOp - 300);
        B.Blob memory same = _synth(61e18, uint32(lastOp));
        _updateSynth(same, lastOp, lastOp + 400);
        (, t,) = feed.latest();
        assertEq(t, lastOp);
    }

    /// @dev A price proven fine but old by the clock of the submit: age is the price's, so a late submit of a
    ///      batch still inside MAX_BATCH_AGE stores the price with its true timestamp, never a fresher one.
    function test_ageIsThePricesOwnNotTheSubmits() public {
        uint256 lastOp = T0 + 1000;
        B.Blob memory b = _synth(60e18, uint32(lastOp - 5));
        _updateSynth(b, lastOp, lastOp + 29 minutes);
        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertEq(updatedAt, lastOp - 5, "timestamp of the price, not of the block");
        assertEq(answer, 60e8);
        vm.warp(lastOp - 5 + 1 hours);
        (, bool stale) = feed.getLatestPrice();
        assertTrue(stale, "stale one hour after the price, however late it was submitted");
    }

    function test_refusesZeroPrice() public {
        B.Blob memory zero = _synth(0, T0 + 95);
        _mock(zero.commitment, T0 + 100);
        vm.warp(T0 + 700);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(zero);
            vm.expectRevert(Feed.ZeroPrice.selector);
            feed.update(f_, p_);
        }

        // below one 8-decimal unit floors to zero
        B.Blob memory dust = _synth(1e10 - 1, T0 + 95);
        _mock(dust.commitment, T0 + 100);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(dust);
            vm.expectRevert(Feed.ZeroPrice.selector);
            feed.update(f_, p_);
        }

        B.Blob memory one = _synth(1e10, T0 + 95);
        _updateSynth(one, T0 + 100, T0 + 700);
        (uint256 p,) = feed.getLatestPrice();
        assertEq(p, 1);
    }

    function test_refusesBadConfidence() public {
        B.Entry memory e = B.entry(HYPE, 60e18, T0 + 95);
        e.confidence = 1e18 + 1;
        B.Blob memory b = B.build(e, 40);
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.BadConfidence.selector, 1e18 + 1));
            feed.update(f_, p_);
        }

        e.confidence = 0;
        b = B.build(e, 40);
        _mock(b.commitment, T0 + 100);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.BadConfidence.selector, 0));
            feed.update(f_, p_);
        }
    }

    function test_refusesBadDeadline() public {
        B.Entry memory e = B.entry(HYPE, 60e18, T0 + 95);
        e.t2 = e.t1 + 3599;
        B.Blob memory b = B.build(e, 40);
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.BadDeadline.selector, e.t1, e.t2));
            feed.update(f_, p_);
        }

        e.t2 = e.t1 + 3601;
        b = B.build(e, 40);
        _mock(b.commitment, T0 + 100);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.BadDeadline.selector, e.t1, e.t2));
            feed.update(f_, p_);
        }
    }

    function test_refusesMissingTrailer() public {
        B.Entry memory e = B.entry(HYPE, 60e18, T0 + 95);
        e.trailer = false;
        B.Blob memory b = B.build(e, 40);
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.MissingTrailer.selector, bytes18(0)));
            feed.update(f_, p_);
        }
    }

    function test_refusesSyntheticOtherMarket() public {
        B.Blob memory b = B.build(B.entry(bytes16("KHYPE"), 66e18, T0 + 95), 40);
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.WrongMarket.selector, bytes16("KHYPE")));
            feed.update(f_, p_);
        }
    }

    function test_refusesBadOffsetAndShift() public {
        B.Blob memory b = _synth(60e18, T0 + 95);
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first = B.firstShare(b);
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);

        Feed.PriceProof memory p = B.priceProof(b);
        p.entryOffset = 5; // before the room the trailer needs
        vm.expectPartialRevert(Feed.BadOffset.selector);
        feed.update(first, p);

        p = B.priceProof(b);
        p.entryOffset = 482 * 2; // beyond the joined shares
        vm.expectPartialRevert(Feed.BadOffset.selector);
        feed.update(first, p);

        // one byte off the entry: real bytes, misaligned
        p = B.priceProof(b);
        p.entryOffset += 1;
        vm.expectRevert();
        feed.update(first, p);
    }

    function test_refusesBadShareSets() public {
        B.Blob memory b = B.build(B.entry(HYPE, 70e18, T0 + 95), 448); // straddles: shares 0 and 1
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first = B.firstShare(b);
        Feed.PriceProof memory whole = B.priceProof(b);
        _mock(b.commitment, T0 + 100);
        vm.warp(T0 + 700);

        Feed.PriceProof memory p = B.priceProof(b);
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory s0 = p.shares[0];
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory s1 = p.shares[1];

        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](0);
        vm.expectRevert(abi.encodeWithSelector(Feed.BadShareCount.selector, 0));
        feed.update(first, p);

        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](3);
        (p.shares[0], p.shares[1], p.shares[2]) = (s0, s1, s1);
        vm.expectRevert(abi.encodeWithSelector(Feed.BadShareCount.selector, 3));
        feed.update(first, p);

        // out of order, so not contiguous from the first
        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](2);
        (p.shares[0], p.shares[1]) = (s1, s0);
        vm.expectRevert(Feed.SharesNotContiguous.selector);
        feed.update(first, p);

        // a first share that is not index 0
        vm.expectRevert();
        feed.update(s1, whole);
    }

    // ─────────────────────────────────────────────────────────────── staleness and the read surface

    function test_staleAfterHeartbeatKeepsPrice() public {
        F.Batch memory b = _updateReal(A);
        uint256 price8 = b.price18 / 1e10;

        vm.warp(b.timestamp + 1 hours - 1);
        (uint256 p, bool stale) = feed.getLatestPrice();
        assertFalse(stale, "one second inside the heartbeat");
        assertEq(p, price8);

        vm.warp(b.timestamp + 1 hours + 1);
        (p, stale) = feed.getLatestPrice();
        assertTrue(stale, "stale after the heartbeat");
        assertEq(p, price8, "the price is still returned (ADR 0029)");
        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        assertEq(answer, 0, "answer is 0 while stale");
        assertEq(updatedAt, b.timestamp, "updatedAt unchanged");
        assertLe(updatedAt, block.timestamp);
        (uint256 gu, uint256 gh) = feed.governingFeedFreshness();
        assertEq(gu, b.timestamp);
        assertEq(gh, 1 hours);

        vm.warp(b.timestamp + 7 days);
        (p, stale) = feed.getLatestPrice();
        assertTrue(stale);
        assertEq(p, price8, "even a week later the feed returns its last price; the calculator's 7-day cap drops it");
    }

    function test_neverUpdatedIsZeroAndStale() public view {
        (uint256 p, bool stale) = feed.getLatestPrice();
        assertEq(p, 0);
        assertTrue(stale);
        (uint80 r, int256 a, uint256 s, uint256 u, uint80 ar) = feed.latestRoundData();
        assertEq(r, 0);
        assertEq(a, 0);
        assertEq(s, 0);
        assertEq(u, 0);
        assertEq(ar, 0);
        (uint256 gu, uint256 gh) = feed.governingFeedFreshness();
        assertEq(gu, 0);
        assertEq(gh, 3600);
    }

    /// @notice Audit finding M-01: a feed that reports a future `updatedAt` dominates the freshness race once the
    ///         calculator clamps it to now. This feed cannot: t1 <= lastOpTimestamp <= block.timestamp is enforced
    ///         at update, and time only moves forward, so updatedAt is never after the block, whatever any other
    ///         feed registered next to it reports.
    function test_updatedAtNeverAfterBlockTimestamp() public {
        // a price from the future of its batch is refused
        B.Blob memory fut = _synth(60e18, T0 + 200);
        _mock(fut.commitment, T0 + 100);
        vm.warp(T0 + 150);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(fut);
            vm.expectRevert(abi.encodeWithSelector(Feed.PriceFromFuture.selector, uint256(T0 + 200), uint256(T0 + 100)));
            feed.update(f_, p_);
        }

        // a batch from the future of the block is refused
        B.Blob memory b = _synth(60e18, T0 + 195);
        _mock(b.commitment, T0 + 200);
        vm.warp(T0 + 199);
        {
            (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f_, Feed.PriceProof memory p_) = _args(b);
            vm.expectRevert(abi.encodeWithSelector(Feed.BatchNotCurrent.selector, uint256(T0 + 200)));
            feed.update(f_, p_);
        }

        // the accepted price, at the earliest block it can be accepted in and at later ones
        vm.warp(T0 + 200);
        feed.update(B.firstShare(b), B.priceProof(b));
        uint256[4] memory dts = [uint256(0), 1, 1 hours, 30 days];
        for (uint256 i; i < dts.length; ++i) {
            vm.warp(T0 + 200 + dts[i]);
            (,,, uint256 updatedAt,) = feed.latestRoundData();
            assertLe(updatedAt, block.timestamp);
            assertEq(updatedAt, T0 + 195);
            (uint256 gu,) = feed.governingFeedFreshness();
            assertLe(gu, block.timestamp);
        }
    }

    function test_interfaceAndConstants() public view {
        assertTrue(feed.supportsInterface(type(ICustomPriceFeed).interfaceId));
        assertTrue(feed.supportsInterface(type(IERC165).interfaceId));
        assertFalse(feed.supportsInterface(0xffffffff));
        assertEq(feed.underlyingAssetSupported(), address(asset));
        assertEq(feed.BASE_ASSET(), address(0), "no NAV dependency: INavSourcedPriceFeed");
        assertEq(address(feed.VAPP()), vapp);
        assertEq(feed.PINNED_VKEY(), VKEY);
        assertEq(feed.PINNED_VERIFIER(), VERIFIER);
        assertEq(feed.CURRENCY(), HYPE);
        assertEq(feed.HEARTBEAT(), 1 hours);
        assertEq(feed.MAX_BATCH_AGE(), 30 minutes);
        assertEq(feed.MAX_PRICE_LAG(), 300);
        assertEq(feed.decimals(), 8);
        // the interface id the calculator checks is ICustomPriceFeed's, and INavSourcedPriceFeed answers
        (bool ok, bytes memory ret) =
            address(feed).staticcall(abi.encodeWithSelector(INavSourcedPriceFeed.BASE_ASSET.selector));
        assertTrue(ok);
        assertEq(ret.length, 32);
    }

    function test_constructorGuards() public {
        SpotFeedDeployer d = new SpotFeedDeployer();
        vm.expectRevert(InvalidArguments.selector);
        d.deploy(address(0), VKEY, VERIFIER, address(asset), HYPE);
        vm.expectRevert(InvalidArguments.selector);
        d.deploy(vapp, VKEY, address(0), address(asset), HYPE);
        vm.expectRevert(InvalidArguments.selector);
        d.deploy(vapp, VKEY, VERIFIER, address(0), HYPE);
        vm.expectRevert(InvalidArguments.selector);
        d.deploy(vapp, VKEY, VERIFIER, address(asset), bytes16(0));
    }

    /// @notice No owner, no setter, no upgrade, no role: none of these selectors is implemented.
    function test_noOwnerNoSetter() public {
        string[12] memory sigs = [
            "owner()",
            "transferOwnership(address)",
            "renounceOwnership()",
            "setPrice(uint256)",
            "setVapp(address)",
            "setHeartbeat(uint256)",
            "setCurrency(bytes16)",
            "initialize()",
            "upgradeToAndCall(address,bytes)",
            "grantRole(bytes32,address)",
            "pause()",
            "set(uint256)"
        ];
        for (uint256 i; i < sigs.length; ++i) {
            (bool ok,) = address(feed).call(bytes.concat(bytes4(keccak256(bytes(sigs[i]))), new bytes(96)));
            assertFalse(ok, sigs[i]);
        }
        // plain ether and unknown calldata are refused too
        (bool sent,) = address(feed).call{value: 0}("");
        assertFalse(sent, "no receive");
    }

    function test_codeSizeUnderLimit() public view {
        assertLt(address(feed).code.length, 24_576, "EIP-170");
    }
}
