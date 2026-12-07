// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8;

import {console2} from "forge-std/console2.sol";
import {
    DeriveCelestiaAttestedBalanceAdapterTest
} from "test/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.t.sol";
import {DeriveBlobBuilder} from "test/balances/AttestedBalanceAdapters/derive/DeriveBlobBuilder.sol";
import {ForgedBlob} from "test/balances/AttestedBalanceAdapters/derive/DeriveForgedBlob.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {IDeriveOptionPricer} from "src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
import {DeriveRecord} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecord.sol";
import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";
import {IAttestedBalanceAdapter} from "src/balances/IAttestedBalanceAdapter.sol";
import {INAVCalculator} from "src/nav/INAVCalculator.sol";
import {IDeriveRecordProofs} from "src/balances/AttestedBalanceAdapters/derive/IDeriveRecordProofs.sol";

/// @notice Forged and malformed proofs the adapter must refuse: shares spliced from two blobs or two batches, a blob
///         under another namespace, a proof against the previous commitment, an owner one bit off, a record cut at
///         every byte, repeated or descending ids, a replay after the next batch, feed items stale, late, one-signer,
///         unknown-signer or malleated, every limit plus one, and tree paths with a node added or dropped. Each test
///         asserts the refusal and its exact error, so a refusal for another reason does not pass. A batch that posts
///         no blob stales a cached entry, and a replay after it is accepted (ADR 0031's residual). Refusal lines of
///         CelestiaShareProof (WrongNamespace, IndexOutOfRange, BadShareSize, BadNmtDepth, BadNodeSize, BadRfcPath),
///         DeriveRecord.Truncated and the share/subaccount limits had no test before.
/// @dev Inherits the adapter's test contract for its fixtures, so its tests run again here.
contract DeriveProofRefusalsTest is DeriveCelestiaAttestedBalanceAdapterTest {
    using DeriveBlobBuilder for DeriveBlobBuilder.Blob;
    using ForgedBlob for ForgedBlob.Blob;

    // ──────────────────────────────────────────────────────────────── helpers

    function _sel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length >= 4) {
            assembly ("memory-safe") {
                s := mload(add(ret, 32))
            }
        }
    }

    function _submitRaw(address account, bytes memory data) internal returns (bool ok, bytes memory ret) {
        vm.prank(keeper);
        (ok, ret) = address(adapter).call(abi.encodeCall(adapter.submit, (account, data)));
    }

    /// @dev Must be refused, and for exactly `sel` (so a refusal for an unrelated reason cannot pass).
    function _refused(address account, bytes memory data, bytes4 sel, string memory what) internal {
        (bool ok, bytes memory ret) = _submitRaw(account, data);
        assertFalse(ok, string.concat("ACCEPTED: ", what));
        assertEq(_sel(ret), sel, string.concat("refused for another reason: ", what));
    }

    function _enc(
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first,
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps
    ) internal pure returns (bytes memory) {
        return abi.encode(first, ps, abi.encode(DeriveBlobBuilder.noFeeds()));
    }

    function _ps(DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory out)
    {
        out = new DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[](1);
        out[0] = p;
    }

    /// @dev 20 records of one balance value, ids 100.., all bob's but the one that straddles shares 0 and 1, which
    ///      is `alice`'s. Sets the VAPP commitment to the blob's.
    function _straddle(int256 bal) internal returns (DeriveBlobBuilder.Blob memory b, uint256 k) {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](20);
        for (uint256 i; i < recs.length; ++i) {
            recs[i] = _rec(100 + i, bob, DERIVE_A, bal);
        }
        b = DeriveBlobBuilder.build(recs);
        while (b.ends[k] <= CelestiaShareProof.FIRST_DATA) ++k;
        require(b.starts[k] < CelestiaShareProof.FIRST_DATA, "fixture: record straddles shares 0 and 1");
        recs[k].owner = alice;
        b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
    }

    // ──────────────────────────────────────────────────────────────── (a) splices

    /// @dev Control: the straddling record is accepted with its own shares.
    function test_forged_a0_control_straddlingRecordAccepted() public {
        (DeriveBlobBuilder.Blob memory b, uint256 k) = _straddle(7e12);
        _submit(alice, b.payload(b.proof(k, 100 + k, false)));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 7 ether);
    }

    /// @dev Shares of the record taken from TWO blobs: the live batch's share 0 and another batch's share 1 (same
    ///      layout, balance 1000x). Every mix of the two is refused, because every share must hash into the live
    ///      commitment on its own.
    function test_forged_a1_sharesFromTwoBlobs() public {
        (DeriveBlobBuilder.Blob memory live, uint256 k) = _straddle(7e12);
        // "other": the same ids and layout, a balance 1000x larger. Same share count, so the same tree shape.
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](20);
        for (uint256 i; i < recs.length; ++i) {
            recs[i] = _rec(100 + i, i == k ? alice : bob, DERIVE_A, 7000e12);
        }
        DeriveBlobBuilder.Blob memory other = DeriveBlobBuilder.build(recs);
        assertEq(other.shares.length, live.shares.length, "fixture: same shape");
        assertEq(other.starts[k], live.starts[k], "fixture: same layout");
        vapp.setCommitment(live.commitment);

        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = live.proof(k, 100 + k, false);
        assertEq(p.shares.length, 2);
        bytes4 ip = IDeriveRecordProofs.InvalidShareProof.selector;

        // [live 0, other 1]
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p1 = live.proof(k, 100 + k, false);
        p1.shares[1] = other.shareProof(1);
        _refused(alice, live.payload(p1), ip, "live share 0 + other share 1");

        // [other 0, live 1]
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p2 = live.proof(k, 100 + k, false);
        p2.shares[0] = other.shareProof(0);
        _refused(alice, live.payload(p2), ip, "other share 0 + live share 1");

        // all record shares from the other blob, the blob's first share from the live one
        _refused(alice, live.payload(other.proof(k, 100 + k, false)), ip, "all record shares from the other blob");

        // first share (it fixes the tree shape) from the other blob, record shares from the live one
        _refused(alice, _enc(other.shareProof(0), _ps(live.proof(k, 100 + k, false))), ip, "first share from other");

        // everything from the other blob, whose commitment is not the live one
        _refused(alice, other.payload(other.proof(k, 100 + k, false)), ip, "whole payload from the other blob");

        // and the control: the other blob is what the adapter would have accepted had VAPP committed to it
        vapp.setCommitment(other.commitment);
        _submit(alice, other.payload(other.proof(k, 100 + k, false)));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 7000 ether);
    }

    /// @dev Genuine proofs for the right indices, presented in a shape that is not "k consecutive shares in order":
    ///      [0,2], [1,0], [0,0], [0,1,1]. Refused by the contiguity rule.
    function test_forged_a2_sharesNotConsecutive() public {
        (DeriveBlobBuilder.Blob memory b, uint256 k) = _straddle(7e12);
        bytes4 nc = IDeriveRecordProofs.SharesNotContiguous.selector;
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(k, 100 + k, false);

        p.shares[1] = b.shareProof(2);
        _refused(alice, b.payload(p), nc, "[0,2]");

        p = b.proof(k, 100 + k, false);
        (p.shares[0], p.shares[1]) = (b.shareProof(1), b.shareProof(0));
        _refused(alice, b.payload(p), nc, "[1,0]");

        p = b.proof(k, 100 + k, false);
        p.shares[1] = b.shareProof(0);
        _refused(alice, b.payload(p), nc, "[0,0]");

        p = b.proof(k, 100 + k, false);
        DeriveCelestiaAttestedBalanceAdapter.ShareProof[] memory three =
            new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](3);
        (three[0], three[1], three[2]) = (b.shareProof(0), b.shareProof(1), b.shareProof(1));
        p.shares = three;
        _refused(alice, b.payload(p), nc, "[0,1,1]");
    }

    // ──────────────────────────────────────────────────────────────── (b) namespace

    bytes29 internal constant OTHER_NS = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdd");

    function _recsFor(address owner, int256 bal) internal view returns (DeriveBlobBuilder.Rec[] memory recs) {
        recs = new DeriveBlobBuilder.Rec[](3);
        recs[0] = _rec(100, owner, DERIVE_A, bal);
        recs[1] = _rec(101, bob, DERIVE_A, 1e12);
        recs[2] = _rec(900, address(0xFEED), DERIVE_A, 1e12);
    }

    function _forgedRecs(address owner, int256 bal) internal view returns (ForgedBlob.Rec[] memory recs) {
        recs = new ForgedBlob.Rec[](3);
        DeriveBlobBuilder.Rec[] memory src = _recsFor(owner, bal);
        for (uint256 i; i < 3; ++i) {
            recs[i].id = src[i].id;
            recs[i].owner = src[i].owner;
            recs[i].coll = new ForgedBlob.Coll[](1);
            recs[i].coll[0] = ForgedBlob.Coll(src[i].coll[0].asset, src[i].coll[0].balance);
        }
    }

    /// @dev A whole blob under ANOTHER namespace, with a perfectly valid commitment tree for it, and VAPP pointed at
    ///      that commitment: every hash checks out, so only the namespace rule can refuse it.
    function test_forged_b1_blobUnderAnotherNamespace() public {
        ForgedBlob.Blob memory b = ForgedBlob.buildNs(_forgedRecs(alice, 1_000_000e12), OTHER_NS);
        vapp.setCommitment(b.commitment);
        _refused(
            alice,
            b.payload(b.proof(0, 100, false)),
            CelestiaShareProof.WrongNamespace.selector,
            "blob and tree under another namespace"
        );
    }

    /// @dev A genuine share with any single byte of its 29-byte namespace flipped, proof otherwise intact.
    function testFuzz_forged_b2_oneNamespaceByteFlipped(uint8 at, uint8 xorMask) public {
        at = uint8(bound(at, 0, 28));
        xorMask = uint8(bound(xorMask, 1, 255));
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        p.shares[0].share[at] = bytes1(uint8(p.shares[0].share[at]) ^ xorMask);
        _refused(
            alice, b.payload(p), CelestiaShareProof.WrongNamespace.selector, "namespace byte flipped in a record share"
        );
        // and in the first share
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first = b.shareProof(0);
        first.share[at] = bytes1(uint8(first.share[at]) ^ xorMask);
        _refused(alice, _enc(first, _ps(b.proof(0, 100, false))), CelestiaShareProof.WrongNamespace.selector, "first");
    }

    /// @dev The namespace header is the right one but the tree was built with the leaves hashed under another
    ///      namespace (what a blob from another namespace would give once relabelled): the leaf hash differs.
    function test_forged_b3_rightHeaderLeavesHashedUnderAnotherNamespace() public {
        // shares carry the right namespace header; the tree is built as if they were under OTHER_NS
        ForgedBlob.Blob memory honest = ForgedBlob.buildNs(_forgedRecs(alice, 1_000_000e12), ForgedBlob.NS);
        ForgedBlob.Blob memory forged = ForgedBlob.fromDataLeafNs(honest.data, ForgedBlob.NS, OTHER_NS);
        vapp.setCommitment(forged.commitment);
        assertTrue(forged.commitment != honest.commitment);
        _refused(
            alice,
            forged.payload(forged.proofAt(100, honest.starts[0], honest.ends[0] + 12, honest.starts[0], false, 0)),
            IDeriveRecordProofs.InvalidShareProof.selector,
            "tree hashed under another namespace"
        );
    }

    // ──────────────────────────────────────────────────────────────── (c) not the newest batch

    /// @dev Batch N has alice's record (7), batch N+1 is a different blob (alice's record: 1). Proofs of N against
    ///      the commitment of N+1, in every mix.
    function test_forged_c1_proofAgainstPreviousCommitment() public {
        DeriveBlobBuilder.Blob memory n = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveBlobBuilder.Blob memory n1 = _blob(_rec(100, alice, DERIVE_A, 1e12), _rec(101, bob, DERIVE_A, 1e12));
        vapp.setCommitment(n1.commitment);
        bytes4 ip = IDeriveRecordProofs.InvalidShareProof.selector;

        _refused(alice, n.payload(n.proof(0, 100, false)), ip, "all from the previous batch");
        _refused(alice, _enc(n1.shareProof(0), _ps(n.proof(0, 100, false))), ip, "first from newest, record from old");
        _refused(alice, _enc(n.shareProof(0), _ps(n1.proof(0, 100, false))), ip, "first from old, record from newest");

        // control: the newest batch's own proof is accepted and says 1
        _submit(alice, n1.payload(n1.proof(0, 100, false)));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 1 ether);
    }

    // ──────────────────────────────────────────────────────────────── (d) owner

    /// @dev The record's owner differs from the account in ONE bit of one byte (any of the 20 bytes).
    function testFuzz_forged_d1_ownerDiffersInOneBit(uint8 byteAt, uint8 bitAt) public {
        byteAt = uint8(bound(byteAt, 0, 19));
        bitAt = uint8(bound(bitAt, 0, 7));
        uint160 mask = uint160(1) << (uint256(bitAt) + 8 * (19 - uint256(byteAt)));
        address near = address(uint160(alice) ^ mask);
        assertTrue(near != alice);
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, near, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        _refused(
            alice,
            b.payload(b.proof(0, 100, false)),
            DeriveCelestiaAttestedBalanceAdapter.WrongOwner.selector,
            "owner differs in one bit"
        );
    }

    /// @dev recordOffset points at ANOTHER account's record (id 101, bob's), while the proof claims alice's id 100:
    ///      the decoded id differs. And the reverse: claims 101, offset at 100.
    function test_forged_d2_offsetAtAnotherAccountsRecord() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 9e12));
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        // honest framing of record 0 is by record 1's head; pointing the offset at record 1 decodes bob's record
        p.recordOffset = b.starts[1] - 0; // the same share 0 payload offset (share 0 holds both)
        _refused(
            alice, b.payload(p), IDeriveRecordProofs.WrongSubaccount.selector, "offset at record 101 while claiming 100"
        );
        // claim 101 for alice (bob's record at that offset): ids match, owner does not
        p.subaccountId = 101;
        _refused(
            alice,
            b.payload(p),
            DeriveCelestiaAttestedBalanceAdapter.WrongOwner.selector,
            "bob's record claimed by alice"
        );
    }

    // ──────────────────────────────────────────────────────────────── (e) truncation

    /// @dev A record laid out so the share boundary (blob data offset `CelestiaShareProof.FIRST_DATA`) falls `j` bytes
    ///      into it, the shares after the first withheld: every cut inside the record is refused; so is a cut exactly
    ///      at its end when it must be framed by a following head. Sweeps every `j` through collateral, options and
    ///      tail.
    function _cutBlob(uint256 j, address owner)
        internal
        returns (ForgedBlob.Blob memory b, uint256 start, uint256 end)
    {
        ForgedBlob.Rec memory r;
        r.id = 300;
        r.owner = owner;
        r.coll = new ForgedBlob.Coll[](2);
        r.coll[0] = ForgedBlob.Coll(DERIVE_A, 7e12);
        r.coll[1] = ForgedBlob.Coll(DERIVE_SIX, 5e12);
        r.opts = new ForgedBlob.Opt[](3);
        for (uint256 i; i < 3; ++i) {
            r.opts[i] = ForgedBlob.Opt(OPT_HYPE, 50e8 + i, true, 1e12, EXPIRED);
        }
        bytes memory rec = ForgedBlob.record(r);
        end = rec.length;
        require(j <= rec.length, "j");
        uint256 pad = CelestiaShareProof.FIRST_DATA - j;
        // [zero padding][record][next record head 301][next section]
        bytes memory next = ForgedBlob.record(_next(301));
        b = ForgedBlob.fromData(
            abi.encodePacked(new bytes(pad), rec, next, uint8(0x35), uint8(2), address(0x1234)), ForgedBlob.NS
        );
        vapp.setCommitment(b.commitment);
        start = pad;
        end = pad + rec.length;
    }

    function _next(uint256 id) internal pure returns (ForgedBlob.Rec memory r) {
        r.id = id;
        r.owner = address(0xFEED);
        r.coll = new ForgedBlob.Coll[](1);
        r.coll[0] = ForgedBlob.Coll(DERIVE_A, 1e12);
    }

    /// @dev Every cut leaves valid record bytes followed by nothing (the final cut withholds the next head), so the
    ///      decoder must run off the end: `Truncated` at every byte, never another error.
    function test_forged_e1_cutInsideRecordRefusedAtEveryByte() public {
        (, uint256 s0, uint256 e0) = _cutBlob(1, alice);
        uint256 len = e0 - s0;
        for (uint256 j = 1; j <= len; ++j) {
            (ForgedBlob.Blob memory b, uint256 start,) = _cutBlob(j, alice);
            // only share 0 is given: the data ends at the share boundary, `j` bytes into the record
            DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proofAt(300, 0, 1, start, false, 0);
            _refused(alice, b.payload(p), DeriveRecord.Truncated.selector, string.concat("cut ", vm.toString(j)));
        }
    }

    /// @dev The cut at exactly the record's end, framed by the previous record, is what the design accepts; and the
    ///      same cut when framed by the next head is refused (the head is in the withheld share).
    function test_forged_e2_cutExactlyAtRecordEnd() public {
        // [prev record 299 (bob)][record 300 (alice)] ending exactly at the share boundary, then 301 in share 1
        ForgedBlob.Rec memory prev = _next(299);
        ForgedBlob.Rec memory r = _next(300);
        r.owner = alice;
        bytes memory pr = ForgedBlob.record(prev);
        bytes memory rr = ForgedBlob.record(r);
        uint256 pad = CelestiaShareProof.FIRST_DATA - pr.length - rr.length;
        bytes memory data = abi.encodePacked(
            new bytes(pad), pr, rr, ForgedBlob.record(_next(301)), uint8(0x35), uint8(2), address(0x1234)
        );
        ForgedBlob.Blob memory b = ForgedBlob.fromData(data, ForgedBlob.NS);
        vapp.setCommitment(b.commitment);

        uint256 prevStart = pad;
        uint256 start = pad + pr.length;
        // by the next head, with share 0 only: the head is in share 1, withheld
        _refused(
            alice,
            b.payload(b.proofAt(300, 0, 1, start, false, 0)),
            DeriveRecord.Truncated.selector,
            "cut at record end, framed by the next head"
        );
        // by the previous record, share 0 only: accepted (the design: the previous record ends where this starts)
        _submit(alice, b.payload(b.proofAt(300, 0, 1, start, true, prevStart)));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 1 ether);
    }

    /// @dev recordOffset past the end of the data, and exactly at its end.
    function test_forged_e3_offsetPastData() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        p.recordOffset = CelestiaShareProof.FIRST_DATA + 4; // 4 bytes past the payload of the proof's only share
        _refused(alice, b.payload(p), DeriveRecord.Truncated.selector, "offset at/after the end of the data");
        p.recordOffset = type(uint256).max / 2;
        _refused(alice, b.payload(p), DeriveRecord.Truncated.selector, "offset far past the data");
    }

    // ──────────────────────────────────────────────────────────────── (f) ids

    function test_forged_f1_idsRepeatedOrDescending() public {
        DeriveBlobBuilder.Blob memory b = _blobOf3(alice);
        bytes4 na = DeriveCelestiaAttestedBalanceAdapter.SubaccountsNotAscending.selector;
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps =
            new DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[](3);

        (ps[0], ps[1], ps[2]) = (b.proof(0, 100, false), b.proof(1, 101, false), b.proof(0, 100, false));
        _refused(alice, b.payload(ps), na, "[100,101,100]: repeat after a larger id");

        (ps[0], ps[1], ps[2]) = (b.proof(2, 102, false), b.proof(1, 101, false), b.proof(0, 100, false));
        _refused(alice, b.payload(ps), na, "[102,101,100]: descending");

        (ps[0], ps[1], ps[2]) = (b.proof(0, 100, false), b.proof(0, 100, false), b.proof(1, 101, false));
        _refused(alice, b.payload(ps), na, "[100,100,101]: repeat first");

        // control: ascending is accepted and sums to 3
        (ps[0], ps[1], ps[2]) = (b.proof(0, 100, false), b.proof(1, 101, false), b.proof(2, 102, false));
        _submit(alice, b.payload(ps));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 6 ether);
    }

    function _blobOf3(address owner) internal returns (DeriveBlobBuilder.Blob memory b) {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](4);
        recs[0] = _rec(100, owner, DERIVE_A, 1e12);
        recs[1] = _rec(101, owner, DERIVE_A, 2e12);
        recs[2] = _rec(102, owner, DERIVE_A, 3e12);
        recs[3] = _rec(900, address(0xFEED), DERIVE_A, 1e12);
        b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
    }

    // ──────────────────────────────────────────────────────────────── (g) replay after a later batch

    function test_forged_g1_replayAfterNextBatch() public {
        DeriveBlobBuilder.Blob memory n = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        bytes memory old = n.payload(n.proof(0, 100, false));
        _submit(alice, old);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 7 ether);

        // the next batch: alice spent most of it (record 100 now 1)
        DeriveBlobBuilder.Blob memory n1 = _blob(_rec(100, alice, DERIVE_A, 1e12), _rec(101, bob, DERIVE_A, 1e12));
        (amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 0, "read 0 after the next batch");
        assertEq(adapter.getAdapterPositions(alice, address(0)).length, 0, "no legs after the next batch");
        (address[] memory a, uint256[] memory amts,) = adapter.getAdapterBalances(alice);
        assertEq(a.length, 0);
        assertEq(amts.length, 0);

        _refused(alice, old, IDeriveRecordProofs.InvalidShareProof.selector, "replay of the old payload");

        // permissionless clear of the stale entry works, and the entry list empties
        vm.prank(address(0xBAD));
        adapter.clearAttestation(alice, address(tokenA));
        assertEq(adapter.assetsOf(alice).length, 0);

        _submit(alice, n1.payload(n1.proof(0, 100, false)));
        (amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 1 ether);
    }

    /// @dev A batch that posts no blob leaves VAPP's commitment as it was but raises its Celestia height, which the
    ///      epoch hashes, so the cached entry reads 0.
    function test_forged_g2_blobLessBatchStalesEntry() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        _submit(alice, b.payload(b.proof(0, 100, false)));
        assertTrue(adapter.isAttestationLive(alice, address(tokenA)));

        vapp.advanceHeight();
        assertEq(vapp.celestiaLastCommitment(), b.commitment, "fixture: the commitment is unchanged");
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 0, "read 0 after a blob-less batch");
        assertEq(adapter.getAdapterPositions(alice, address(0)).length, 0, "no legs after a blob-less batch");
        assertFalse(adapter.isAttestationLive(alice, address(tokenA)));
    }

    /// @dev The residual of ADR 0031, Before acceptance 3: after a blob-less batch the old shares still prove
    ///      against the unchanged commitment, so a submitter's replay of the same payload is accepted under the new
    ///      epoch.
    function test_forged_g3_replayAfterBlobLessBatchAccepted() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        bytes memory old = b.payload(b.proof(0, 100, false));
        _submit(alice, old);
        vapp.advanceHeight();

        _submit(alice, old);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 7 ether, "the replay is accepted");
        assertTrue(adapter.isAttestationLive(alice, address(tokenA)));
        (uint64 height, bytes32 headerHash, bytes32 commitment) = vapp.getCelestiaAnchor();
        (, bytes32 epoch,) = adapter.attestations(alice, address(tokenA));
        assertEq(
            epoch,
            keccak256(abi.encode(height, headerHash, commitment, vapp.stateRoot(), vapp.lastOpTimestamp())),
            "cached under the new anchor"
        );
    }

    // ──────────────────────────────────────────────────────────────── (h) feeds beyond the PR's tests

    function _liveFeedsAt(uint256 spotTs, uint256 fwdTs, uint256 rateTs, uint256 volTs, uint256 deadline)
        internal
        view
        returns (IDeriveOptionPricer.Feeds memory fd)
    {
        fd = DeriveBlobBuilder.noFeeds();
        fd.spots = _spots1(_spot(OPT_HYPE, SPOT, spotTs, deadline));
        fd.forwards = _fwds1(_fwd(OPT_HYPE, LIVE, 0, 0, fwdTs, deadline));
        fd.rates = _rates1(_rate(OPT_HYPE, LIVE, rateTs, deadline));
        fd.vols = _vols1(_vol(OPT_HYPE, LIVE, volTs, deadline));
    }

    function _liveSubmitData(IDeriveOptionPricer.Feeds memory fd) internal returns (bytes memory) {
        DeriveBlobBuilder.Opt[] memory os = _opts1(_opt(OPT_HYPE, 75e8, true, 10e12, LIVE));
        DeriveBlobBuilder.Rec memory r = _recWith(100, alice, _coll2(_c(DERIVE_HYPE, 1e12), _c(DERIVE_SIX, 0)), os);
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        return b.payload(_proofsOf(b, 1), fd);
    }

    /// @dev A live option priced from items that are exactly 300 s old (accepted) and 301 s old (refused), one item
    ///      kind at a time: spot, forward, rate, vol. (The PR's tests only cover forward and spot at 301.)
    function test_forged_h1_feedAgeBoundaryEachKind() public {
        bytes4 stale = IDeriveOptionPricer.FeedStale.selector;
        // all exactly 300 s old: accepted
        _submit(alice, _liveSubmitData(_liveFeedsAt(NOW_T - 300, NOW_T - 300, NOW_T - 300, NOW_T - 300, DEADLINE)));

        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T - 301, NOW_T, NOW_T, NOW_T, DEADLINE)), stale, "spot 301 s old"
        );
        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T - 301, NOW_T, NOW_T, DEADLINE)), stale, "forward 301 s old"
        );
        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T, NOW_T - 301, NOW_T, DEADLINE)), stale, "rate 301 s old"
        );
        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T - 301, DEADLINE)), stale, "vol 301 s old"
        );
    }

    /// @dev Audit P-1: a submitter must not mix items from different moments of the 5-minute window to value one
    ///      option. Its four items spread over exactly MAX_FEED_SPREAD (60 s) are accepted, also at the far end of the
    ///      window; one second more is refused with whichever kind is the outlier, older or newer.
    function test_feedSpreadBoundaryEachKind() public {
        bytes4 sel = IDeriveOptionPricer.FeedsNotCoherent.selector;
        _submit(alice, _liveSubmitData(_liveFeedsAt(NOW_T - 60, NOW_T, NOW_T, NOW_T, DEADLINE)));
        _submit(alice, _liveSubmitData(_liveFeedsAt(NOW_T - 300, NOW_T - 240, NOW_T - 300, NOW_T - 240, DEADLINE)));

        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T - 61, NOW_T, NOW_T, NOW_T, DEADLINE)), sel, "spot 61 s older"
        );
        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T - 61, NOW_T, NOW_T, DEADLINE)), sel, "forward 61 s older"
        );
        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T, NOW_T - 61, NOW_T, DEADLINE)), sel, "rate 61 s older"
        );
        _refused(alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T - 61, DEADLINE)), sel, "vol 61 s older");
        _refused(
            alice,
            _liveSubmitData(_liveFeedsAt(NOW_T - 300, NOW_T - 300, NOW_T - 239, NOW_T - 300, DEADLINE)),
            sel,
            "rate 61 s newer"
        );
    }

    /// @dev The spread is per option, not per call: two expiries whose items were published 100 s apart, each with its
    ///      own four items within 50 s, are accepted, and the second option adds its value to the first's (the pricer
    ///      also refuses unused items, so acceptance means both expiries' items priced an option).
    function test_feedSpreadIsPerOption() public {
        uint256 live2 = LIVE + 7 days;
        IDeriveOptionPricer.Feeds memory fd = DeriveBlobBuilder.noFeeds();
        fd.spots = _spots1(_spot(OPT_HYPE, SPOT, NOW_T - 150, DEADLINE));
        fd.forwards = _fwds1(_fwd(OPT_HYPE, LIVE, 0, 0, NOW_T - 200, DEADLINE));
        fd.rates = _rates1(_rate(OPT_HYPE, LIVE, NOW_T - 200, DEADLINE));
        fd.vols = _vols1(_vol(OPT_HYPE, LIVE, NOW_T - 200, DEADLINE));
        _submit(alice, _liveSubmitData(fd));
        uint256 one = _cashLeg(alice);
        assertGt(one, 0, "the first long call is worth something");

        DeriveBlobBuilder.Opt[] memory os = new DeriveBlobBuilder.Opt[](2);
        os[0] = _opt(OPT_HYPE, 75e8, true, 10e12, LIVE);
        os[1] = _opt(OPT_HYPE, 75e8, true, 10e12, live2);
        DeriveBlobBuilder.Rec memory r = _recWith(100, alice, _coll2(_c(DERIVE_HYPE, 1e12), _c(DERIVE_SIX, 0)), os);
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        fd.forwards = new IDeriveOptionPricer.ForwardFeed[](2);
        fd.forwards[0] = _fwd(OPT_HYPE, LIVE, 0, 0, NOW_T - 200, DEADLINE);
        fd.forwards[1] = _fwd(OPT_HYPE, live2, 0, 0, NOW_T - 100, DEADLINE);
        fd.rates = new IDeriveOptionPricer.RateFeed[](2);
        fd.rates[0] = _rate(OPT_HYPE, LIVE, NOW_T - 200, DEADLINE);
        fd.rates[1] = _rate(OPT_HYPE, live2, NOW_T - 100, DEADLINE);
        fd.vols = new IDeriveOptionPricer.VolFeed[](2);
        fd.vols[0] = _vol(OPT_HYPE, LIVE, NOW_T - 200, DEADLINE);
        fd.vols[1] = _vol(OPT_HYPE, live2, NOW_T - 100, DEADLINE);

        _submit(alice, b.payload(_proofsOf(b, 1), fd));
        assertGt(_cashLeg(alice), one, "the second expiry's call is valued too");
    }

    /// @dev Deadline: an item whose deadline is this very second is accepted; one second later it is refused, for
    ///      each kind.
    function test_forged_h2_deadlineBoundaryEachKind() public {
        bytes4 ex = IDeriveOptionPricer.FeedExpired.selector;
        _submit(alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, NOW_T)));
        _refused(
            alice, _liveSubmitData(_liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, NOW_T - 1)), ex, "all deadlines 1 s past"
        );

        IDeriveOptionPricer.Feeds memory fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.vols = _vols1(_vol(OPT_HYPE, LIVE, NOW_T, NOW_T - 1)); // only the vol item expired
        _refused(alice, _liveSubmitData(fd), ex, "only the vol item past its deadline");
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.rates = _rates1(_rate(OPT_HYPE, LIVE, NOW_T, NOW_T - 1));
        _refused(alice, _liveSubmitData(fd), ex, "only the rate item past its deadline");
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.spots = _spots1(_spot(OPT_HYPE, SPOT, NOW_T, NOW_T - 1));
        _refused(alice, _liveSubmitData(fd), ex, "only the spot item past its deadline");
    }

    /// @dev One signer only, an unknown signer, a duplicate signer, a signature over another market's domain, over
    ///      another kind's domain, a high-s (malleated) copy of a genuine signature standing in as the second signer,
    ///      and a tampered value under genuine signatures: each on each kind.
    function test_forged_h3_signaturesEachKind() public {
        IDeriveOptionPricer.Feeds memory fd;

        // spot: signed once
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        bytes[] memory one = new bytes[](1);
        one[0] = fd.spots[0].signatures[0];
        fd.spots[0].signatures = one;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.FeedSignatureCount.selector, "spot: one signature");

        // vol: three signatures (one too many)
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        bytes[] memory three = new bytes[](3);
        three[0] = fd.vols[0].signatures[0];
        three[1] = fd.vols[0].signatures[1];
        three[2] = fd.vols[0].signatures[0];
        fd.vols[0].signatures = three;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.FeedSignatureCount.selector, "vol: three signatures");

        // rate: unknown second signer
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.rates[0].signatures = _signBy(KEY_1, KEY_3, _rateDigest(fd.rates[0]));
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "rate: unknown signer");

        // forward: both signatures by the same known signer
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.forwards[0].signatures = _signBy(KEY_2, KEY_2, _fwdDigest(fd.forwards[0]));
        _refused(
            alice, _liveSubmitData(fd), IDeriveOptionPricer.DuplicateSignature.selector, "forward: duplicate signer"
        );

        // spot signed over the domain of ANOTHER market's spot feed (OPT_ETH): recovers a stranger
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        IDeriveOptionPricer.SpotFeed memory sp = fd.spots[0];
        bytes32 otherDomain = _digest(
            "LyraSpotFeed", _feedAddr(OPT_ETH, 1), abi.encode(sp.price, sp.confidence), sp.deadline, sp.timestamp
        );
        fd.spots[0].signatures = _signBy(KEY_1, KEY_2, otherDomain);
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "spot: other market's domain");

        // forward signed as if it were a vol item (other kind's domain)
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        IDeriveOptionPricer.ForwardFeed memory fw = fd.forwards[0];
        bytes32 asVol = _digest(
            "LyraVolFeed",
            _feedAddr(OPT_HYPE, 2),
            abi.encode(fw.expiry, fw.settlementStartAggregate, fw.currentSpotAggregate, fw.fwdDiff, fw.confidence),
            fw.deadline,
            fw.timestamp
        );
        fd.forwards[0].signatures = _signBy(KEY_1, KEY_2, asVol);
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "forward: other kind's domain");

        // a value changed by 1 under the genuine signatures
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.spots[0].price += 1;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "spot: price + 1");
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.vols[0].a += 1;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "vol: a + 1");
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.rates[0].rate += 1;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "rate: rate + 1");
        // the timestamp is under the signature too: re-stamping a stale item as fresh is refused
        fd = _liveFeedsAt(NOW_T - 1000, NOW_T, NOW_T, NOW_T, DEADLINE);
        fd.spots[0].timestamp = NOW_T;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "spot: stale item re-stamped");
        // and so is the deadline
        fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, NOW_T);
        fd.vols[0].deadline = DEADLINE;
        _refused(alice, _liveSubmitData(fd), IDeriveOptionPricer.UnknownSigner.selector, "vol: deadline extended");
    }

    /// @dev Malleability: the second signature is the high-s twin of the first signer's genuine signature (same
    ///      signer, "different" bytes). Must be refused, not read as two signers.
    function test_forged_h4_malleatedSignatureIsNotASecondSigner() public {
        IDeriveOptionPricer.Feeds memory fd = _liveFeedsAt(NOW_T, NOW_T, NOW_T, NOW_T, DEADLINE);
        bytes memory s1 = fd.spots[0].signatures[0];
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := mload(add(s1, 32))
            s := mload(add(s1, 64))
            v := byte(0, mload(add(s1, 96)))
        }
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes32 sHigh = bytes32(n - uint256(s));
        uint8 vFlip = v == 27 ? 28 : 27;
        bytes[] memory sigs = new bytes[](2);
        sigs[0] = s1;
        sigs[1] = abi.encodePacked(r, sHigh, vFlip);
        fd.spots[0].signatures = sigs;
        (bool ok,) = _submitRaw(alice, _liveSubmitData(fd));
        assertFalse(ok, "ACCEPTED: high-s twin of the first signature counted as a second signer");
    }

    // ──────────────────────────────────────────────────────────────── structural proof rules the PR's tests lack

    function test_forged_s1_indexBeyondShareCountAndZeroLengthProofs() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        uint256 n = b.shares.length;
        // index = numShares: a share that does not exist
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        p.shares[0].index = n;
        _refused(alice, b.payload(p), CelestiaShareProof.IndexOutOfRange.selector, "share index == numShares");
        p.shares[0].index = type(uint256).max;
        _refused(alice, b.payload(p), CelestiaShareProof.IndexOutOfRange.selector, "share index = 2^256-1");

        // empty proofs list
        _refused(
            alice,
            _enc(b.shareProof(0), new DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[](0)),
            DeriveCelestiaAttestedBalanceAdapter.EmptyPayload.selector,
            "no subaccount proofs"
        );
        // a subaccount proof with zero shares
        p = b.proof(0, 100, false);
        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](0);
        _refused(alice, b.payload(p), IDeriveRecordProofs.NoShares.selector, "zero shares");
    }

    function test_forged_s2_limitsPlusOne() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        uint256 maxSub = adapter.MAX_SUBACCOUNTS();
        uint256 maxShares = adapter.MAX_SHARES_PER_SUBACCOUNT();
        // MAX_SUBACCOUNTS + 1 copies
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps =
            new DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[](maxSub + 1);
        for (uint256 i; i < ps.length; ++i) {
            ps[i] = b.proof(0, 100, false);
        }
        _refused(
            alice, b.payload(ps), DeriveCelestiaAttestedBalanceAdapter.TooManySubaccounts.selector, "9 subaccounts"
        );

        // MAX_SHARES_PER_SUBACCOUNT + 2 shares in one proof: refused before any share is verified (one share past
        // the record's own may carry the next head, so + 1 gets as far as the share proofs)
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        for (uint256 n = maxShares + 2; n > maxShares; --n) {
            p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](n);
            for (uint256 i; i < n; ++i) {
                p.shares[i] = b.shareProof(0);
                p.shares[i].index = i;
            }
            if (n == maxShares + 2) {
                _refused(alice, b.payload(p), IDeriveRecordProofs.TooManyShares.selector, "34 shares");
            } else {
                _refused(alice, b.payload(p), CelestiaShareProof.IndexOutOfRange.selector, "33 forged shares");
            }
        }
    }

    /// @dev Blob of bob's one-row record 100, then alice's record 101 of `rows` collateral rows (one real, the rest
    ///      zero-balance rows of unmapped assets), both starting in share 0. Sets the VAPP commitment to the blob's.
    function _framedByPrevious(uint256 rows) internal returns (DeriveBlobBuilder.Blob memory b) {
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](rows);
        coll[0] = DeriveBlobBuilder.Coll(DERIVE_A, 2e12);
        for (uint256 i = 1; i < rows; ++i) {
            coll[i] = DeriveBlobBuilder.Coll(address(uint160(0xE000 + i)), 0);
        }
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](2);
        recs[0] = _rec(100, bob, DERIVE_A, 1e12);
        recs[1] = _recWith(101, alice, coll, _noOpts());
        b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
    }

    /// @dev Smallest row count whose `usePrevious` proof of record 101 needs `want` shares. Rows are 31 bytes, so the
    ///      record's end is linear in the row count (read from a 2-row blob).
    function _rowsForFramedShares(uint256 want) internal returns (uint256 n) {
        DeriveBlobBuilder.Blob memory two = _framedByPrevious(2);
        uint256 end2 = two.ends[1];
        for (n = 2;; ++n) {
            uint256 last = end2 + 31 * (n - 2) - 1; // last byte the proof covers
            uint256 lastShare = CelestiaShareProof.shareOf(last, CelestiaShareProof.FIRST_DATA);
            if (lastShare + 1 >= want) break;
        }
    }

    /// @dev The own-record cap on the `usePrevious` path. Record 101 starts in share 0, the share its framing previous
    ///      record starts in, so no share precedes its own and it gets the same 32 as a record framed by the next
    ///      head: 32 accepted, 33 refused. Counting the previous-record allowance (96) as shares before the record
    ///      would let a 33-share record through.
    function test_forged_s2_usePreviousOwnRecordCapIsThirtyTwo() public {
        vm.pauseGasMetering();
        uint256 n33 = _rowsForFramedShares(33);
        DeriveBlobBuilder.Blob memory b = _framedByPrevious(n33);
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(1, 101, true);
        assertEq(p.shares.length, 33, "fixture: 33 shares");
        assertLt(p.recordOffset, CelestiaShareProof.FIRST_DATA, "fixture: the record starts in the first share");
        bytes memory refused = b.payload(p);

        b = _framedByPrevious(_rowsForFramedShares(32));
        p = b.proof(1, 101, true);
        assertEq(p.shares.length, 32, "fixture: 32 shares");
        assertLt(p.recordOffset, CelestiaShareProof.FIRST_DATA, "fixture: the record starts in the first share");
        bytes memory accepted = b.payload(p);
        vm.resumeGasMetering();

        vm.prank(keeper);
        adapter.submit(alice, accepted);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 2 ether, "32 shares accepted");

        _framedByPrevious(n33); // back to the 33-share blob's commitment
        _expectSubmitRevert(alice, refused, abi.encodeWithSelector(IDeriveRecordProofs.TooManyShares.selector, 101, 33));
    }

    function test_forged_s3_shareLengthNot512() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        bytes4 bad = CelestiaShareProof.BadShareSize.selector;
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        p.shares[0].share = bytes.concat(p.shares[0].share, hex"00"); // 513
        _refused(alice, b.payload(p), bad, "record share of 513 bytes");
        p = b.proof(0, 100, false);
        bytes memory s = p.shares[0].share;
        assembly ("memory-safe") {
            mstore(s, 511)
        }
        _refused(alice, b.payload(p), bad, "record share of 511 bytes");
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first = b.shareProof(0);
        first.share = bytes.concat(first.share, hex"00");
        _refused(alice, _enc(first, _ps(b.proof(0, 100, false))), bad, "first share of 513 bytes");
        first = b.shareProof(0);
        first.share = new bytes(0);
        _refused(alice, _enc(first, _ps(b.proof(0, 100, false))), bad, "first share empty");
    }

    // ──────────────────────────────────────────────────────────────── real-batch proof malleation (NMT/RFC paths)

    function _realFirst()
        internal
        view
        returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first, bytes32 c)
    {
        (, first, c) = _loadReal("hype_split_122119.json");
    }

    function _realProof() internal view returns (DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p) {
        p = _proofFrom(_readFixture("hype_split_122119.json"));
    }

    /// @dev Real batch (557 shares, subtree width 16, NMT depth 4): the NMT path with an element of the wrong length,
    ///      one element too few, one too many; the RFC path with one element too many / too few; on the record share
    ///      and on the first share. All refused.
    function test_forged_s4_realBatchPathMalleation() public {
        (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first, bytes32 c) = _realFirst();
        vapp.setCommitment(c);
        // control
        _submit(HYPE_SPLIT_SAFE, _enc(first, _ps(_realProof())));

        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = _realProof();
        assertEq(p.shares[0].nmtSiblings.length, 4, "fixture: depth-4 NMT path");
        uint256 rfc = p.shares[0].rfcSiblings.length;
        console2.log("record share rfc path length:", rfc);

        // NMT element of 89 and 91 bytes
        p.shares[0].nmtSiblings[1] = _cut(p.shares[0].nmtSiblings[1]);
        _refused(
            HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadNodeSize.selector, "nmt sibling of 89 bytes"
        );
        p = _realProof();
        p.shares[0].nmtSiblings[1] = bytes.concat(p.shares[0].nmtSiblings[1], hex"00");
        _refused(
            HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadNodeSize.selector, "nmt sibling of 91 bytes"
        );

        // NMT path one short / one long
        p = _realProof();
        p.shares[0].nmtSiblings = _dropLast(p.shares[0].nmtSiblings);
        _refused(HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadNmtDepth.selector, "nmt path one short");
        p = _realProof();
        p.shares[0].nmtSiblings = _addOne(p.shares[0].nmtSiblings);
        _refused(HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadNmtDepth.selector, "nmt path one long");
        p = _realProof();
        p.shares[0].nmtSiblings = new bytes[](0);
        _refused(HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadNmtDepth.selector, "nmt path empty");

        // RFC path one short / one long / empty: `_rfcRoot` runs out of path before the root (short, empty) or walks
        // past it (long), so the length guard refuses before any commitment comparison.
        p = _realProof();
        p.shares[0].rfcSiblings = _dropLast32(p.shares[0].rfcSiblings);
        _refused(HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadRfcPath.selector, "rfc path one short");
        p = _realProof();
        p.shares[0].rfcSiblings = _addOne32(p.shares[0].rfcSiblings);
        _refused(HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadRfcPath.selector, "rfc path one long");
        p = _realProof();
        p.shares[0].rfcSiblings = new bytes32[](0);
        _refused(HYPE_SPLIT_SAFE, _enc(first, _ps(p)), CelestiaShareProof.BadRfcPath.selector, "rfc path empty");

        // the same on the first share (the one that fixes the tree shape)
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory f = first;
        f.nmtSiblings = _dropLast(f.nmtSiblings);
        _refused(
            HYPE_SPLIT_SAFE, _enc(f, _ps(_realProof())), CelestiaShareProof.BadNmtDepth.selector, "first: nmt short"
        );
        (f,) = _realFirst();
        f.rfcSiblings = _addOne32(f.rfcSiblings);
        _refused(
            HYPE_SPLIT_SAFE, _enc(f, _ps(_realProof())), CelestiaShareProof.BadRfcPath.selector, "first: rfc one long"
        );
        (f,) = _realFirst();
        f.rfcSiblings = _dropLast32(f.rfcSiblings);
        _refused(
            HYPE_SPLIT_SAFE, _enc(f, _ps(_realProof())), CelestiaShareProof.BadRfcPath.selector, "first: rfc one short"
        );
    }

    function _cut(bytes memory x) internal pure returns (bytes memory out) {
        out = new bytes(x.length - 1);
        for (uint256 i; i < out.length; ++i) {
            out[i] = x[i];
        }
    }

    function _dropLast(bytes[] memory a) internal pure returns (bytes[] memory out) {
        out = new bytes[](a.length - 1);
        for (uint256 i; i < out.length; ++i) {
            out[i] = a[i];
        }
    }

    function _addOne(bytes[] memory a) internal pure returns (bytes[] memory out) {
        out = new bytes[](a.length + 1);
        for (uint256 i; i < a.length; ++i) {
            out[i] = a[i];
        }
        out[a.length] = a[0];
    }

    function _dropLast32(bytes32[] memory a) internal pure returns (bytes32[] memory out) {
        out = new bytes32[](a.length - 1);
        for (uint256 i; i < out.length; ++i) {
            out[i] = a[i];
        }
    }

    function _addOne32(bytes32[] memory a) internal pure returns (bytes32[] memory out) {
        out = new bytes32[](a.length + 1);
        for (uint256 i; i < a.length; ++i) {
            out[i] = a[i];
        }
        out[a.length] = keccak256("extra");
    }
}
