// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {DeriveBlobBuilder} from "test/balances/AttestedBalanceAdapters/derive/DeriveBlobBuilder.sol";
import {
    DeriveCelestiaAttestedBalanceAdapterTest
} from "test/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.t.sol";
import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {IDeriveOptionPricer} from "src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";
import {Mock_ERC20} from "test/mocks/tokens.sol";

/// @notice Guards for lines of the Derive contracts that none of the adapter's own tests pins. Each test below
///         passes on the code as it is and fails when one named line is changed by one character or condition (a
///         "break", numbered M0xx in its NatSpec): a proof check dropped or loosened, a cap off by one, a rounding
///         direction flipped, the program pin compared by half. The breaks come from mutating the five Derive source
///         files one site at a time (223 sites); these are the 61 that every other test let through.
/// @dev Inherits the adapter's test contract for its fixtures, so its tests run again here; to run only the guards:
///      `forge test --match-contract DeriveCelestiaAttestedBalanceAdapterGapsTest --match-test test_missing_`.
contract DeriveCelestiaAttestedBalanceAdapterGapsTest is DeriveCelestiaAttestedBalanceAdapterTest {
    using DeriveBlobBuilder for DeriveBlobBuilder.Blob;

    // ───────────────────────────────────────────────────────────── helpers (see the PR's fixtures)

    // ───────────────────────────────────────────────────────────── proof checking

    /// @dev Kills M021 (first-share commitment check dropped). Share 0 fixes the share count, so the tree shape every
    ///      other share is placed in. A share 0 with one padding byte changed hashes to another leaf and must be
    ///      refused, even though the record's own share (also share 0 here) is untouched.
    function test_missing_tamperedFirstShareIsRefused() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveCelestiaAttestedBalanceAdapter.ShareProof memory first = b.shareProof(0);
        first.share[500] = bytes1(uint8(first.share[500]) ^ 0x01); // padding area after the data
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps = _ps1(b.proof(0, 100, false));
        bytes memory feeds = abi.encode(DeriveBlobBuilder.noFeeds());
        vm.expectRevert(DeriveCelestiaAttestedBalanceAdapter.InvalidShareProof.selector);
        vm.prank(keeper);
        adapter.submitSubaccounts(alice, first, ps, feeds);
    }

    /// @dev Kills M023 and M024 (contiguity check dropped / `!=` to `>`). The same real share presented twice, at
    ///      the same index, is two valid proofs but not consecutive shares.
    function test_missing_repeatedIndexIsNotContiguous() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        assertEq(p.shares.length, 1, "fixture: the record and its framing sit in share 0");
        DeriveCelestiaAttestedBalanceAdapter.ShareProof[] memory two =
            new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](2);
        two[0] = p.shares[0];
        two[1] = b.shareProof(0);
        p.shares = two;
        _expectSubmitRevert(
            alice,
            b.payload(p),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.SharesNotContiguous.selector, 100)
        );
    }

    /// @dev Kills M023 and M025 (contiguity check dropped / `!=` to `<`). A real share two places on is not the next
    ///      share: a gap would let the joined bytes skip part of what Derive posted.
    function test_missing_gapInShareIndicesIsNotContiguous() public {
        (DeriveBlobBuilder.Blob memory b,) = _threeShareBlob();
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        assertEq(p.shares.length, 1, "fixture: record 100 and its framing sit in share 0");
        DeriveCelestiaAttestedBalanceAdapter.ShareProof[] memory two =
            new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](2);
        two[0] = p.shares[0];
        two[1] = b.shareProof(2);
        p.shares = two;
        _expectSubmitRevert(
            bob,
            b.payload(p),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.SharesNotContiguous.selector, 100)
        );
    }

    // ───────────────────────────────────────────────────────────── framing

    /// @dev Kills M032 (previous-record framing: end offset not compared). The "previous record" must END exactly
    ///      where the record starts. Here it is the record two before, so there is a record in between that nothing
    ///      frames.
    function test_missing_previousRecordMustEndWhereRecordStarts() public {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](3);
        recs[0] = _rec(100, bob, DERIVE_A, 1e12);
        recs[1] = _rec(101, bob, DERIVE_A, 1e12);
        recs[2] = _rec(102, alice, DERIVE_A, 7e12);
        DeriveBlobBuilder.Blob memory b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(2, 102, true);
        p.prevOffset = b.starts[0]; // record 100: id below 102, but it ends where 101 starts, not where 102 starts
        _expectSubmitRevert(
            alice, b.payload(p), abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.BadBoundary.selector, 102)
        );
    }

    /// @dev Kills M033 (previous-record framing: id order not compared). The previous record must have a lower id.
    function test_missing_previousRecordMustHaveLowerId() public {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](2);
        recs[0] = _rec(105, bob, DERIVE_A, 1e12);
        recs[1] = _rec(100, alice, DERIVE_A, 7e12);
        DeriveBlobBuilder.Blob memory b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
        _expectSubmitRevert(
            alice,
            b.payload(b.proof(1, 100, true)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.BadBoundary.selector, 100)
        );
    }

    /// @dev Kills M034 (previous-record framing: `>=` to `>`). An equal id is not a lower id.
    function test_missing_previousRecordWithEqualIdIsRefused() public {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](2);
        recs[0] = _rec(100, bob, DERIVE_A, 1e12);
        recs[1] = _rec(100, alice, DERIVE_A, 7e12);
        DeriveBlobBuilder.Blob memory b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
        _expectSubmitRevert(
            alice,
            b.payload(b.proof(1, 100, true)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.BadBoundary.selector, 100)
        );
    }

    // ───────────────────────────────────────────────────────────── perps, options without a pricer

    /// @dev Kills M016 (`perpCount != 0` to `> 1`). One open perp is already unvalued exposure.
    function test_missing_singlePerpIsRefused() public {
        DeriveBlobBuilder.Rec memory r = _rec(100, alice, DERIVE_A, 5e12);
        r.perps = 1;
        DeriveBlobBuilder.Blob memory b = _blob(r, _rec(101, bob, DERIVE_A, 1e12));
        _expectSubmitRevert(
            alice,
            b.payload(b.proof(0, 100, false)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.PerpsNotAllowed.selector, 100, 1)
        );
    }

    /// @dev Kills M018 (option refusal without a pricer dropped). With no pricer a record that holds options must be
    ///      refused: ignoring a short option would report its collateral whole.
    function test_missing_optionsWithoutPricerAreRefused() public {
        (address[] memory ids, address[] memory toks) = _assets();
        adapter = _construct(ids, toks, address(0), address(0), vapp.programVKey(), vapp.verifier());
        bytes32 role = adapter.SUBMITTER_ROLE();
        vm.prank(admin);
        adapter.grantRole(role, keeper);
        DeriveBlobBuilder.Rec memory r = _rec(100, alice, DERIVE_A, 5e12);
        r.opts = _opts1(_opt(OPT_HYPE, 50e8, true, -1e12, LIVE));
        DeriveBlobBuilder.Blob memory b = _blob(r, _rec(101, bob, DERIVE_A, 1e12));
        _expectSubmitRevert(
            alice,
            b.payload(b.proof(0, 100, false)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.UnmappedOption.selector, 100, OPT_HYPE)
        );
    }

    // ───────────────────────────────────────────────────────────── freshness and program pin

    /// @dev Kills M041 and M042 (MAX_ATTESTATION_AGE 31 and 60 minutes). The PR's staleness test skips by the
    ///      constant itself, so a changed constant moves test and contract together. Literal: 30 minutes.
    function test_missing_batchAgeLimitIsThirtyMinutes() public {
        vapp.setLastOpTimestamp(uint64(block.timestamp));
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        bytes memory data = b.payload(b.proof(0, 100, false));
        _submit(alice, data);

        skip(30 minutes);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 7 ether, "live at exactly 30 minutes");
        _submit(alice, data); // and a submit is still accepted

        skip(1);
        (amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 0, "dead one second later");
        _expectSubmitRevert(
            alice,
            data,
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.BatchTooOld.selector, uint256(NOW_T))
        );
    }

    /// @dev Kills M048 (program pin: verifier not compared). VAPP's owner can swap the SP1 verifier alone; the
    ///      PR's rotation test changes the key and the verifier together, so each half is never tested alone.
    function test_missing_verifierRotationAloneReadsZeroAndRefuses() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        bytes memory data = b.payload(b.proof(0, 100, false));
        _submit(alice, data);
        bytes32 vkey = vapp.programVKey();
        vapp.setProgram(vkey, address(0xB0B));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 0, "verifier changed, key kept");
        _expectSubmitRevert(
            alice,
            data,
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.ProgramChanged.selector, vkey, address(0xB0B))
        );
    }

    /// @dev Kills the vkey-only variant of the program pin: key changed, verifier kept.
    function test_missing_vkeyRotationAloneReadsZeroAndRefuses() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 7e12), _rec(101, bob, DERIVE_A, 1e12));
        bytes memory data = b.payload(b.proof(0, 100, false));
        _submit(alice, data);
        address verifier = vapp.verifier();
        vapp.setProgram(keccak256("new key"), verifier);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 0, "key changed, verifier kept");
        _expectSubmitRevert(
            alice,
            data,
            abi.encodeWithSelector(
                DeriveCelestiaAttestedBalanceAdapter.ProgramChanged.selector, keccak256("new key"), verifier
            )
        );
    }

    // ───────────────────────────────────────────────────────────── caps

    /// @dev Kills M003, M004, M009 (MAX_SUBACCOUNTS bound). Eight proofs are accepted, nine refused.
    function test_missing_subaccountCapIsEight() public {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](10);
        for (uint256 i; i < recs.length; ++i) {
            recs[i] = _rec(100 + i, alice, DERIVE_A, 1e12);
        }
        DeriveBlobBuilder.Blob memory b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
        _expectSubmitRevert(
            alice,
            b.payload(_proofsOf(b, 9)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.TooManySubaccounts.selector, 9)
        );
        _submit(alice, b.payload(_proofsOf(b, 8)));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 8 ether);
    }

    /// @dev Kills M011 and M013 (MAX_TOKENS_PER_ACCOUNT bound, which also bounds the constructor's asset table).
    function test_missing_assetTableCapIsEight() public {
        address[] memory ids = new address[](9);
        address[] memory toks = new address[](9);
        for (uint256 i; i < 9; ++i) {
            ids[i] = address(uint160(0xD100 + i));
            toks[i] = address(new Mock_ERC20("T", 18));
        }
        _expectConstructRevert(ids, toks, ids[0], _pricer(_markets(), feedSigners));
        address[] memory ids8 = new address[](8);
        address[] memory toks8 = new address[](8);
        for (uint256 i; i < 8; ++i) {
            (ids8[i], toks8[i]) = (ids[i], toks[i]);
        }
        _construct(ids8, toks8, ids8[0], _pricer(_markets(), feedSigners), vapp.programVKey(), vapp.verifier());
    }

    /// @dev A blob whose record 100 (alice) holds `n` collateral rows: one real (DERIVE_A, 1 unit) and the rest
    ///      zero-balance rows of unmapped assets, which book nothing. Gas metering is paused: building a 15 KB record
    ///      by repeated concatenation is quadratic in memory.
    function _bigRecordBlob(uint256 n) internal returns (DeriveBlobBuilder.Blob memory b) {
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](n);
        coll[0] = DeriveBlobBuilder.Coll(DERIVE_A, 1e12);
        for (uint256 i = 1; i < n; ++i) {
            coll[i] = DeriveBlobBuilder.Coll(address(uint160(0xE000 + i)), 0);
        }
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](2);
        recs[0] = _recWith(100, alice, coll, _noOpts());
        recs[1] = _rec(101, bob, DERIVE_A, 1e12);
        b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
    }

    /// @dev Smallest row count whose record spans `want` (≥ 17) shares of its own, from share 0, where it starts, to
    ///      the one holding its last byte. From 251 rows on the row count's varint is 3 bytes and rows are 31 bytes,
    ///      so the record's end is linear in `n` (read from a 251-row blob, about 16 shares).
    function _rowsForOwnShares(uint256 want) internal returns (uint256 n) {
        DeriveBlobBuilder.Blob memory base = _bigRecordBlob(251);
        for (n = 251;; ++n) {
            uint256 last = base.ends[0] + 31 * (n - 251) - 1; // the record's last byte
            if (_shareAt(last) + 1 >= want) break;
        }
        DeriveBlobBuilder.Blob memory b = _bigRecordBlob(n);
        assertEq(_shareAt(b.starts[0]), 0, "fixture: the record starts in share 0");
        assertEq(_shareAt(b.ends[0] - 1) + 1, want, "fixture: exact own span");
    }

    /// @dev The blob share holding data byte `pos`.
    function _shareAt(uint256 pos) internal pure returns (uint256) {
        return
            pos < DeriveBlobBuilder.FIRST_DATA
                ? 0
                : 1 + (pos - DeriveBlobBuilder.FIRST_DATA) / DeriveBlobBuilder.CONT_DATA;
    }

    /// @dev The first `n` of `shares`.
    function _firstShares(DeriveCelestiaAttestedBalanceAdapter.ShareProof[] memory shares, uint256 n)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof[] memory out)
    {
        out = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = shares[i];
        }
    }

    /// @dev Kills M006, M007, M010 (MAX_SHARES_PER_SUBACCOUNT bound). A record spanning 32 shares of its own is
    ///      accepted (with the share after it, for the next head), one spanning 33 refused by its own span.
    function test_missing_shareCapIsThirtyTwo() public {
        vm.pauseGasMetering();
        uint256 n32 = _rowsForOwnShares(32);
        uint256 n33 = _rowsForOwnShares(33);
        DeriveBlobBuilder.Blob memory b = _bigRecordBlob(n33);
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        p.shares = _firstShares(p.shares, 33); // the record's own shares: within the pre-decode bound
        bytes memory refused = b.payload(p);
        b = _bigRecordBlob(n32);
        bytes memory accepted = b.payload(b.proof(0, 100, false));
        vm.resumeGasMetering();

        _submit(alice, accepted);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 1 ether, "own span of 32 shares accepted");

        // own span of 33 shares: against the commitment of the 33-share blob
        _bigRecordBlob(n33);
        _expectSubmitRevert(
            alice, refused, abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.TooManyShares.selector, 100, 33)
        );
    }

    /// @dev A record first in its section has no previous record to frame by. When its own 32 shares end exactly on
    ///      a share boundary, the next record's head is in a 33rd share, and the proof carrying it is accepted.
    function test_ownThirtyTwoSharesEndingOnABoundaryFramedByTheNextHead() public {
        vm.pauseGasMetering();
        uint256 boundary = DeriveBlobBuilder.FIRST_DATA + 31 * DeriveBlobBuilder.CONT_DATA; // share 31's payload end
        // Baseline at 251 rows: from there on the row count's varint is 3 bytes, so the end grows by 31 per row.
        uint256 end251 = _bigRecordBlob(251).ends[0];
        assertEq((boundary - end251) % 31, 0, "fixture: 31-byte rows reach the boundary");
        DeriveBlobBuilder.Blob memory b = _bigRecordBlob(251 + (boundary - end251) / 31);
        assertEq(b.ends[0], boundary, "fixture: the record ends on a share boundary");
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        assertEq(p.shares.length, 33, "fixture: the next head is in a 33rd share");
        bytes memory data = b.payload(p);
        vm.resumeGasMetering();

        _submit(alice, data);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 1 ether);
    }

    /// @dev A proof may carry one share past the record's last one (for the next head), not two.
    function test_twoSharesPastTheRecordRefused() public {
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](40);
        coll[0] = DeriveBlobBuilder.Coll(DERIVE_A, 1e12);
        for (uint256 i = 1; i < coll.length; ++i) {
            coll[i] = DeriveBlobBuilder.Coll(address(uint160(0xE000 + i)), 0);
        }
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](2);
        recs[0] = _rec(100, alice, DERIVE_A, 2e12);
        recs[1] = _recWith(101, bob, coll, _noOpts());
        DeriveBlobBuilder.Blob memory b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        assertEq(p.shares.length, 1, "fixture: the record and the next head are in share 0");
        assertGt(b.shares.length, 2, "fixture: the blob has two shares past the record's");

        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](3);
        for (uint256 i; i < 3; ++i) {
            p.shares[i] = b.shareProof(i);
        }
        _expectSubmitRevert(
            alice,
            b.payload(p),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.TooManyShares.selector, 100, 3)
        );

        p.shares = _firstShares(p.shares, 2); // one share past: accepted
        _submit(alice, b.payload(p));
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 2 ether);
    }

    /// @dev A record last in its section is framed by the previous record, which may be anyone's and large. Its
    ///      shares count against MAX_PREVIOUS_SHARES, not against the record's own 32: bob's record of about 40
    ///      shares frames alice's one-share record (refused with TooManyShares before the split).
    function test_previousRecordBeyondThirtyTwoSharesFramesTheLastRecord() public {
        vm.pauseGasMetering();
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](620);
        coll[0] = DeriveBlobBuilder.Coll(DERIVE_A, 1e12);
        for (uint256 i = 1; i < coll.length; ++i) {
            coll[i] = DeriveBlobBuilder.Coll(address(uint160(0xE000 + i)), 0);
        }
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](2);
        recs[0] = _recWith(100, bob, coll, _noOpts());
        recs[1] = _rec(101, alice, DERIVE_A, 2e12);
        DeriveBlobBuilder.Blob memory b = DeriveBlobBuilder.build(recs);
        vapp.setCommitment(b.commitment);
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(1, 101, true);
        assertGt(p.shares.length, adapter.MAX_SHARES_PER_SUBACCOUNT(), "fixture: framing needs more than 32 shares");
        bytes memory data = b.payload(p);
        vm.resumeGasMetering();

        _submit(alice, data);
        (uint256 amount,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(amount, 2 ether);
    }

    /// @dev A previous record spanning more than MAX_PREVIOUS_SHARES shares is refused before any share is verified:
    ///      the span follows from the indices and `recordOffset`. Exactly 96 passes the cap, whether the record starts
    ///      on a share boundary or inside the 96th share.
    function test_previousShareCapIsNinetySix() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 1e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(0, 100, false);
        p.usePrevious = true;
        p.prevOffset = 0;
        uint256 cap = adapter.MAX_PREVIOUS_SHARES();
        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](cap + 1);
        for (uint256 i; i < p.shares.length; ++i) {
            p.shares[i] = b.shareProof(0);
            p.shares[i].index = i;
        }
        // 478 payload bytes in blob share 0, 482 in each after it: share `cap` starts at 478 + 482 * (cap - 1)
        uint256 shareCapStart = 478 + 482 * (cap - 1);

        // the record starts one byte into share `cap`: the previous record touches cap + 1 shares
        p.recordOffset = shareCapStart + 1;
        _expectSubmitRevert(
            alice,
            b.payload(p),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.PreviousRecordTooLarge.selector, 100, cap + 1)
        );

        // exactly `cap` shares: the record starts at share `cap`'s first byte, or on the last byte of share cap - 1
        uint256[2] memory starts = [shareCapStart, shareCapStart - 1];
        for (uint256 i; i < starts.length; ++i) {
            p.recordOffset = starts[i];
            // the cap passes and the share proofs are checked (these indices lie beyond the 2-share blob)
            bytes memory data = b.payload(p);
            vm.expectPartialRevert(CelestiaShareProof.IndexOutOfRange.selector);
            vm.prank(keeper);
            adapter.submit(alice, data);
        }
    }

    /// @dev The previous-record allowance needs the previous record to start in the proof's first share; otherwise
    ///      leading shares could be padding that only widens the record's own 32. Refused as BadBoundary.
    function test_previousRecordMustStartInFirstShare() public {
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_A, 1e12), _rec(101, bob, DERIVE_A, 1e12));
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p = b.proof(1, 101, true);
        p.prevOffset += 478;
        _expectSubmitRevert(
            bob, b.payload(p), abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.BadBoundary.selector, 101)
        );
    }

    // ───────────────────────────────────────────────────────────── equity rule

    function _pricerWithSpots(IDeriveOptionPricer.CollateralSpot[] memory spots) internal {
        (address[] memory ids, address[] memory toks) = _assets();
        adapter = _construct(
            ids, toks, DERIVE_SIX, _pricer(_markets(), feedSigners, spots), vapp.programVKey(), vapp.verifier()
        );
        bytes32 role = adapter.SUBMITTER_ROLE();
        vm.prank(admin);
        adapter.grantRole(role, keeper);
    }

    /// @dev Kills M075 (equity: an unmapped asset with a balance skipped, not refused). Cash 100 and a debt of 50 in
    ///      an asset the adapter does not map: the debt cannot be valued, so the subaccount must be refused. Skipping
    ///      it reports 100 for an account worth 50.
    function test_missing_unmappedDebtInPricedSubaccountIsRefused() public {
        DeriveBlobBuilder.Rec memory r =
            _recWith(100, alice, _coll2(_c(DERIVE_SIX, 100e12), _c(address(0xD9), -50e12)), _noOpts());
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        _expectSubmitRevert(
            alice,
            b.payload(_proofsOf(b, 1)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.UnmappedAsset.selector, 100, address(0xD9))
        );
    }

    /// @dev Kills M056 (positive non-cash collateral valued rounded UP in the equity). 1 unit of HYPE at 1.5 is worth
    ///      1 (rounded down) against a 2 unit debt: equity -1, refused. Rounded up it is 2 and the deficit passes.
    function test_missing_equityValuesCollateralRoundedDown() public {
        DeriveBlobBuilder.Rec memory r = _recWith(100, alice, _coll2(_c(DERIVE_HYPE, 1), _c(DERIVE_SIX, -2)), _noOpts());
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        bytes memory data = b.payload(_proofsOf(b, 1), _spotFeeds(1.5e18));
        _expectSubmitRevert(
            alice, data, abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.NegativeEquity.selector, 100)
        );
    }

    /// @dev Kills M060 (the shortfall is not reduced across non-cash legs). Two non-cash assets, HYPE at 60 and
    ///      the asset A at 40, and a 80 USDC debt: HYPE gives up 60, then A the remaining 20 (0.5 A, not all of it).
    function test_missing_shortfallSpreadsOverNonCashLegsInOrder() public {
        IDeriveOptionPricer.CollateralSpot[] memory spots = new IDeriveOptionPricer.CollateralSpot[](2);
        spots[0] = IDeriveOptionPricer.CollateralSpot({collateralAsset: DERIVE_HYPE, optionAsset: OPT_HYPE});
        spots[1] = IDeriveOptionPricer.CollateralSpot({collateralAsset: DERIVE_A, optionAsset: OPT_ETH});
        _pricerWithSpots(spots);
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](3);
        coll[0] = _c(DERIVE_HYPE, 1e12);
        coll[1] = _c(DERIVE_A, 1e12);
        coll[2] = _c(DERIVE_SIX, -80e12);
        DeriveBlobBuilder.Blob memory b = _blob1(_recWith(100, alice, coll, _noOpts()));
        IDeriveOptionPricer.Feeds memory fd = DeriveBlobBuilder.noFeeds();
        fd.spots = new IDeriveOptionPricer.SpotFeed[](2);
        fd.spots[0] = _spot(OPT_HYPE, 60e18, NOW_T, DEADLINE);
        fd.spots[1] = _spot(OPT_ETH, 40e18, NOW_T, DEADLINE);
        _submit(alice, b.payload(_proofsOf(b, 1), fd));
        assertEq(_hypeLeg(alice), 0, "HYPE fully used");
        (uint256 a,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(a, 0.5 ether, "A gives up only the 20 left");
    }

    /// @dev Kills M068 (a zero balance counts as debt). A subaccount with only non-negative collateral, a zero cash
    ///      row included, books as is and needs no price. Treated as debt it is priced, and asset A has no spot.
    function test_missing_zeroBalanceRowIsNotDebt() public {
        DeriveBlobBuilder.Rec memory r = _recWith(100, alice, _coll2(_c(DERIVE_A, 7e12), _c(DERIVE_SIX, 0)), _noOpts());
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        _submit(alice, b.payload(_proofsOf(b, 1)));
        (uint256 a,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(a, 7 ether);
    }

    /// @dev Kills M074 (spot assets not deduplicated). Four priced subaccounts all hold HYPE: the pricer is asked for
    ///      the HYPE spot once. Asked four times the list overflows the three-slot array sized by the asset table.
    function test_missing_spotAssetsAreDeduplicatedAcrossSubaccounts() public {
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](4);
        for (uint256 i; i < 4; ++i) {
            recs[i] = _recWith(100 + i, alice, _coll2(_c(DERIVE_HYPE, 1e12), _c(DERIVE_SIX, -1e12)), _noOpts());
        }
        DeriveBlobBuilder.Blob memory b = _blobOf(recs);
        _submit(alice, b.payload(_proofsOf(b, 4), _spotFeeds(SPOT)));
        // each: 1 HYPE gives up ceil(1 / 60 HYPE) = 0.016666666667
        assertEq(_hypeLeg(alice), 4 * 0.983333333333 ether);
    }

    /// @dev Kills M079 (zero-balance non-cash row enters the shrink path). Debt forces a shrink; a zero-balance row of
    ///      the non-cash asset A (no spot) must be skipped, not priced.
    function test_missing_zeroBalanceNonCashRowSurvivesShrink() public {
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](3);
        coll[0] = _c(DERIVE_A, 0); // first in record order, so it meets the shortfall before HYPE absorbs it
        coll[1] = _c(DERIVE_HYPE, 1e12);
        coll[2] = _c(DERIVE_SIX, -20e12);
        DeriveBlobBuilder.Blob memory b = _blob1(_recWith(100, alice, coll, _noOpts()));
        _submit(alice, b.payload(_proofsOf(b, 1), _spotFeeds(SPOT)));
        assertEq(_hypeLeg(alice), 0.666666666666 ether); // 1 - ceil(20 / 60) = 1 - 0.333333333334
        (uint256 a,) = adapter.getAdapterBalanceForAsset(alice, address(tokenA));
        assertEq(a, 0);
    }

    /// @dev Kills M078 (`col.balance < 0` to `< -1` in the plain booking). Without a pricer even a debt of one unit
    ///      is refused: cast to uint256 it would be 2^256 - 1, and a 6-decimal token divides it down to ~1e71.
    function test_missing_singleUnitDebtWithoutPricerIsRefused() public {
        (address[] memory ids, address[] memory toks) = _assets();
        adapter = _construct(ids, toks, address(0), address(0), vapp.programVKey(), vapp.verifier());
        bytes32 role = adapter.SUBMITTER_ROLE();
        vm.prank(admin);
        adapter.grantRole(role, keeper);
        DeriveBlobBuilder.Blob memory b = _blob(_rec(100, alice, DERIVE_SIX, -1), _rec(101, bob, DERIVE_A, 1e12));
        _expectSubmitRevert(
            alice,
            b.payload(b.proof(0, 100, false)),
            abi.encodeWithSelector(DeriveCelestiaAttestedBalanceAdapter.NegativeBalance.selector, 100, DERIVE_SIX)
        );
    }

    /// @dev Kills M084 (constructor: duplicate Derive asset id allowed). The PR's duplicate-id test is refused by
    ///      the unmapped cash asset instead, so the duplicate check itself is never reached.
    function test_missing_constructorRefusesDuplicateAssetIdWithCashMapped() public {
        address[] memory ids = new address[](3);
        address[] memory toks = new address[](3);
        (ids[0], ids[1], ids[2]) = (DERIVE_A, DERIVE_SIX, DERIVE_A);
        (toks[0], toks[1], toks[2]) = (address(tokenA), address(tokenSix), address(hype));
        _expectConstructRevert(ids, toks, DERIVE_SIX, _pricer(_markets(), feedSigners));
    }

    // ───────────────────────────────────────────────────────────── feeds (freshness, deadline, signatures, use)

    function _liveFeeds(uint256 tsFwd, uint256 tsSpot, uint256 tsRate, uint256 tsVol)
        internal
        view
        returns (IDeriveOptionPricer.Feeds memory fd)
    {
        fd = DeriveBlobBuilder.noFeeds();
        fd.forwards = _fwds1(_fwd(OPT_HYPE, LIVE, 0, 0, tsFwd, DEADLINE));
        fd.spots = _spots1(_spot(OPT_HYPE, 60e18, tsSpot, DEADLINE));
        fd.rates = _rates1(_rate(OPT_HYPE, LIVE, tsRate, DEADLINE));
        fd.vols = _vols1(_vol(OPT_HYPE, LIVE, tsVol, DEADLINE));
    }

    /// @dev Kills M158 (rate staleness check dropped). A rate signed 301 s ago, with fresh forward, spot and vol,
    ///      must be refused: the PR tests stale-check the forward and the spot only.
    function test_missing_staleRateIsRefused() public {
        DeriveBlobBuilder.Blob memory b = _liveBlob();
        IDeriveOptionPricer.Feeds memory fd = _liveFeeds(NOW_T, NOW_T, NOW_T - 301, NOW_T);
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), fd),
            abi.encodeWithSelector(IDeriveOptionPricer.FeedStale.selector, NOW_T - 301)
        );
    }

    /// @dev Kills M159 (vol staleness check dropped). A vol surface signed 301 s ago must be refused.
    function test_missing_staleVolIsRefused() public {
        DeriveBlobBuilder.Blob memory b = _liveBlob();
        IDeriveOptionPricer.Feeds memory fd = _liveFeeds(NOW_T, NOW_T, NOW_T, NOW_T - 301);
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), fd),
            abi.encodeWithSelector(IDeriveOptionPricer.FeedStale.selector, NOW_T - 301)
        );
    }

    /// @dev Kills M154 (feed age boundary `>` to `>=`) and, with the two tests above, MAX_FEED_AGE changes. Every
    ///      feed exactly 300 s old is accepted.
    function test_missing_feedsExactlyFiveMinutesOldAreAccepted() public {
        DeriveBlobBuilder.Blob memory b = _liveBlob();
        IDeriveOptionPricer.Feeds memory fd = _liveFeeds(NOW_T - 300, NOW_T - 300, NOW_T - 300, NOW_T - 300);
        _submit(alice, b.payload(_ps1(b.proof(0, 100, false)), fd));
        assertGt(_cashLeg(alice), 0, "the long call is worth something");
    }

    /// @dev Kills M132 (deadline boundary `>` to `>=`). A feed whose deadline is this very second is accepted.
    function test_missing_feedWithDeadlineNowIsAccepted() public {
        DeriveBlobBuilder.Blob memory b = _expiredBlob();
        IDeriveOptionPricer.Feeds memory fd = DeriveBlobBuilder.noFeeds();
        fd.forwards = _fwds1(_fwd(OPT_HYPE, EXPIRED, 0, LATEST_EXPIRED, EXPIRED, NOW_T));
        _submit(alice, b.payload(_ps1(b.proof(0, 100, false)), fd));
        assertEq(_cashLeg(alice), 10_000_000, "50-call settled at 60");
    }

    /// @dev Kills M137 (more signatures than signers tolerated). The count must equal the signer set: three
    ///      signatures for two signers are refused.
    function test_missing_extraSignatureIsRefused() public {
        DeriveBlobBuilder.Blob memory b = _expiredBlob();
        IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
        bytes[] memory three = new bytes[](3);
        three[0] = fd.forwards[0].signatures[0];
        three[1] = fd.forwards[0].signatures[1];
        three[2] = _sigOf(KEY_3, _fwdDigest(fd.forwards[0]));
        fd.forwards[0].signatures = three;
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), fd),
            abi.encodeWithSelector(IDeriveOptionPricer.FeedSignatureCount.selector, 3, 2)
        );
    }

    /// @dev Kills M168 (unused rate feed accepted): a signed rate item the valuation did not use is refused.
    function test_missing_unusedRateIsRefused() public {
        DeriveBlobBuilder.Blob memory b = _expiredBlob();
        IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
        fd.rates = _rates1(_rate(OPT_HYPE, EXPIRED, NOW_T, DEADLINE));
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), fd),
            abi.encodeWithSelector(IDeriveOptionPricer.UnusedFeed.selector, OPT_HYPE)
        );
    }

    /// @dev Kills the unused-vol variant of M168.
    function test_missing_unusedVolIsRefused() public {
        DeriveBlobBuilder.Blob memory b = _expiredBlob();
        IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
        fd.vols = _vols1(_vol(OPT_HYPE, EXPIRED, NOW_T, DEADLINE));
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), fd),
            abi.encodeWithSelector(IDeriveOptionPricer.UnusedFeed.selector, OPT_HYPE)
        );
    }

    // ───────────────────────────────────────────────────────────── option rounding, expiry boundary, item caps

    /// @dev Cash in the 18-decimal token A, so a one-unit (1e-12) rounding shows in the leg.
    function _cashIsA() internal {
        (address[] memory ids, address[] memory toks) = _assets();
        adapter = _construct(
            ids,
            toks,
            DERIVE_A,
            _pricer(_markets(), feedSigners, _collateralSpots()),
            vapp.programVKey(),
            vapp.verifier()
        );
        bytes32 role = adapter.SUBMITTER_ROLE();
        vm.prank(admin);
        adapter.grantRole(role, keeper);
    }

    function _aLeg(address account) internal view returns (uint256 amount) {
        (amount,) = adapter.getAdapterBalanceForAsset(account, address(tokenA));
    }

    /// @dev Kills M177 (long option rounded up). One unit of a 50.5-strike call settled at 60 is worth 9.5e-12 USD:
    ///      the long position is credited 9 units (rounded down), not 10.
    function test_missing_longOptionIsRoundedDown() public {
        _cashIsA();
        DeriveBlobBuilder.Rec memory r =
            _recWith(100, alice, _coll1(DERIVE_A, 100e12), _opts1(_opt(OPT_HYPE, 50.5e8, true, 1, EXPIRED)));
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        _submit(alice, b.payload(_proofsOf(b, 1), _expiredFeeds()));
        assertEq(_aLeg(alice), (100e12 + 9) * 1e6);
    }

    /// @dev Kills M178 (short option rounded down). The same option short is a debt of 10 units (rounded up).
    function test_missing_shortOptionIsRoundedUp() public {
        _cashIsA();
        DeriveBlobBuilder.Rec memory r =
            _recWith(100, alice, _coll1(DERIVE_A, 100e12), _opts1(_opt(OPT_HYPE, 50.5e8, true, -1, EXPIRED)));
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        _submit(alice, b.payload(_proofsOf(b, 1), _expiredFeeds()));
        assertEq(_aLeg(alice), (100e12 - 10) * 1e6);
    }

    function _coll1(address asset, int256 bal) internal pure returns (DeriveBlobBuilder.Coll[] memory out) {
        out = new DeriveBlobBuilder.Coll[](1);
        out[0] = _c(asset, bal);
    }

    /// @dev Kills M181 (expiry == now priced as live). A series that expires this very second, with its settlement
    ///      published (forward timestamp = expiry), is settled, not priced from a vol surface at zero time left.
    function test_missing_optionExpiringThisSecondIsSettled() public {
        DeriveBlobBuilder.Rec memory r =
            _recWith(100, alice, _coll1(DERIVE_SIX, 0), _opts1(_opt(OPT_HYPE, 50e8, true, 1e12, NOW_T)));
        DeriveBlobBuilder.Blob memory b = _blob1(r);
        IDeriveOptionPricer.Feeds memory fd = DeriveBlobBuilder.noFeeds();
        fd.forwards = _fwds1(_fwd(OPT_HYPE, NOW_T, 0, LATEST_EXPIRED, NOW_T, DEADLINE));
        _submit(alice, b.payload(_proofsOf(b, 1), fd));
        assertEq(_cashLeg(alice), 10_000_000);
    }

    function _manySpots(uint256 n) internal view returns (IDeriveOptionPricer.SpotFeed[] memory out) {
        out = new IDeriveOptionPricer.SpotFeed[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = _spot(OPT_HYPE, 60e18, NOW_T, DEADLINE);
        }
    }

    /// @dev Kills M171 and M173 (MAX_FEED_ITEMS bound, spots). 32 items pass the cap (and are then refused as
    ///      unused, since only the first matches the asset), 33 do not.
    function test_missing_feedItemCapIsThirtyTwoSpots() public {
        DeriveBlobBuilder.Blob memory b = _expiredBlob();
        IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
        fd.spots = _manySpots(32);
        bytes memory ok = b.payload(_ps1(b.proof(0, 100, false)), fd);
        fd.spots = _manySpots(33);
        bytes memory over = b.payload(_ps1(b.proof(0, 100, false)), fd);
        _expectSubmitRevert(alice, ok, abi.encodeWithSelector(IDeriveOptionPricer.UnusedFeed.selector, OPT_HYPE));
        _expectSubmitRevert(alice, over, abi.encodeWithSelector(IDeriveOptionPricer.TooManyFeedItems.selector, 33));
    }

    /// @dev Kills M172 (cap dropped for vols) and pins the other three item lists: 33 of each is refused.
    function test_missing_feedItemCapAppliesToEveryList() public {
        DeriveBlobBuilder.Blob memory b = _expiredBlob();
        bytes memory fwdsOver;
        bytes memory ratesOver;
        bytes memory volsOver;
        {
            IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
            IDeriveOptionPricer.ForwardFeed[] memory fw = new IDeriveOptionPricer.ForwardFeed[](33);
            for (uint256 i; i < 33; ++i) {
                fw[i] = fd.forwards[0];
            }
            fd.forwards = fw;
            fwdsOver = b.payload(_ps1(b.proof(0, 100, false)), fd);
        }
        {
            IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
            IDeriveOptionPricer.RateFeed[] memory rs = new IDeriveOptionPricer.RateFeed[](33);
            for (uint256 i; i < 33; ++i) {
                rs[i] = _rate(OPT_HYPE, EXPIRED, NOW_T, DEADLINE);
            }
            fd.rates = rs;
            ratesOver = b.payload(_ps1(b.proof(0, 100, false)), fd);
        }
        {
            IDeriveOptionPricer.Feeds memory fd = _expiredFeeds();
            IDeriveOptionPricer.VolFeed[] memory vs = new IDeriveOptionPricer.VolFeed[](33);
            for (uint256 i; i < 33; ++i) {
                vs[i] = _vol(OPT_HYPE, EXPIRED, NOW_T, DEADLINE);
            }
            fd.vols = vs;
            volsOver = b.payload(_ps1(b.proof(0, 100, false)), fd);
        }
        bytes memory err = abi.encodeWithSelector(IDeriveOptionPricer.TooManyFeedItems.selector, 33);
        _expectSubmitRevert(alice, fwdsOver, err);
        _expectSubmitRevert(alice, ratesOver, err);
        _expectSubmitRevert(alice, volsOver, err);
    }

    // ───────────────────────────────────────────────────────────── settlement window, feed contract uniqueness

    /// @dev Live feeds for `asset`'s `expiry`, all stamped now; the forward carries the given settlement aggregates.
    function _windowFeeds(address asset, uint256 spot, uint256 expiry, uint256 start, uint256 latest)
        internal
        view
        returns (IDeriveOptionPricer.Feeds memory fd)
    {
        fd = DeriveBlobBuilder.noFeeds();
        fd.spots = _spots1(_spot(asset, spot, NOW_T, DEADLINE));
        fd.forwards = _fwds1(_fwd(asset, expiry, start, latest, NOW_T, DEADLINE));
        fd.rates = _rates1(_rate(asset, expiry, NOW_T, DEADLINE));
        fd.vols = _vols1(_vol(asset, expiry, NOW_T, DEADLINE));
    }

    /// @dev alice holds one long call of `asset` at `strike8` expiring at `expiry`; bob frames the blob.
    function _windowBlob(address asset, uint256 strike8, uint256 expiry)
        internal
        returns (DeriveBlobBuilder.Blob memory)
    {
        DeriveBlobBuilder.Rec memory r = _rec(100, alice, DERIVE_SIX, 0);
        r.opts = _opts1(_opt(asset, strike8, true, 1e12, expiry));
        return _blob(r, _rec(101, bob, DERIVE_A, 1e12));
    }

    /// @dev A live option 1799 s from expiry is inside Derive's 30-minute settlement window, where its forward is no
    ///      longer spot + fwdDiff: refused.
    function test_liveOptionInsideSettlementWindowIsRefused() public {
        uint256 expiry = NOW_T + 1799;
        DeriveBlobBuilder.Blob memory b = _windowBlob(OPT_HYPE, 50e8, expiry);
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), _windowFeeds(OPT_HYPE, 60e18, expiry, 0, 0)),
            abi.encodeWithSelector(IDeriveOptionPricer.InSettlementWindow.selector, OPT_HYPE, expiry)
        );
    }

    /// @dev 1800 s from expiry the window has not opened: the option is priced from the live feeds.
    function test_liveOptionAtSettlementWindowEdgeIsPriced() public {
        uint256 expiry = NOW_T + 1800;
        DeriveBlobBuilder.Blob memory b = _windowBlob(OPT_HYPE, 50e8, expiry);
        _submit(alice, b.payload(_ps1(b.proof(0, 100, false)), _windowFeeds(OPT_HYPE, 60e18, expiry, 0, 0)));
        assertGt(_cashLeg(alice), 0, "the in-the-money call is worth something");
    }

    /// @dev The review's PoC: a long ETH 2000-call 300 s from expiry, spot 2100, and 25 of the window's 30 minutes
    ///      sampled at 1900. Derive's blended forward is (1500 * 1900 + 300 * 2100) / 1800 ≈ 1933, so the call is
    ///      worth ~0; F = spot + fwdDiff = 2100 would credit ~100. Refused instead.
    function test_settlementWindowPocIsRefused() public {
        uint256 expiry = NOW_T + 300;
        uint256 start = 1_000_000e18;
        DeriveBlobBuilder.Blob memory b = _windowBlob(OPT_ETH, 2000e8, expiry);
        IDeriveOptionPricer.Feeds memory fd = _windowFeeds(OPT_ETH, 2100e18, expiry, start, start + 1900e18 * 1500);
        _expectSubmitRevert(
            alice,
            b.payload(_ps1(b.proof(0, 100, false)), fd),
            abi.encodeWithSelector(IDeriveOptionPricer.InSettlementWindow.selector, OPT_ETH, expiry)
        );
    }

    /// @dev An item names its market only through its feed contract: two markets sharing a spot feed are refused,
    ///      or an ETH spot item could be relabelled as BTC's.
    function test_pricerConstructorRefusesFeedSharedAcrossMarkets() public {
        IDeriveOptionPricer.OptionMarket[] memory markets = _markets();
        markets[1].spotFeed = markets[0].spotFeed;
        _expectPricerRevert(markets, feedSigners);
    }

    /// @dev The uniqueness spans feed kinds too: one market's rate feed reused as another's vol feed is refused.
    function test_pricerConstructorRefusesFeedSharedAcrossKinds() public {
        IDeriveOptionPricer.OptionMarket[] memory markets = _markets();
        markets[2].volFeed = markets[0].rateFeed;
        _expectPricerRevert(markets, feedSigners);
    }
}
