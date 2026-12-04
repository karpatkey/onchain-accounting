// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {Test} from "forge-std/Test.sol";
import {DeriveBlobBuilder} from "test/balances/AttestedBalanceAdapters/derive/DeriveBlobBuilder.sol";
import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";
import {DeriveRecord} from "src/balances/AttestedBalanceAdapters/derive/DeriveRecord.sol";
import {DeriveOptionMath} from "src/balances/AttestedBalanceAdapters/derive/DeriveOptionMath.sol";

/// @dev External wrappers: a library's internal functions revert inside the test frame, which `expectRevert` cannot
///      catch, so each goes through one call.
contract DeriveLibrariesGapsHarness {
    function locate(uint256 index, uint256 numShares) external pure returns (uint256, uint256, uint256, uint256) {
        return CelestiaShareProof.locate(index, numShares);
    }

    function numSharesOf(bytes memory share) external pure returns (uint256) {
        return CelestiaShareProof.numSharesOf(share);
    }

    function commitmentOf(
        bytes memory share,
        bytes29 ns,
        uint256 index,
        uint256 numShares,
        bytes[] memory nmt,
        bytes32[] memory rfc
    ) external pure returns (bytes32) {
        return CelestiaShareProof.commitmentOf(share, ns, index, numShares, nmt, rfc);
    }

    function decode(bytes memory d, uint256 i) external pure returns (DeriveRecord.Record memory) {
        return DeriveRecord.decode(d, i);
    }

    function varint(bytes memory d, uint256 i) external pure returns (uint256, uint256) {
        return DeriveRecord.varint(d, i);
    }

    function isHeadAfter(bytes memory d, uint256 i, uint256 prevId) external pure returns (bool) {
        return DeriveRecord.isHeadAfter(d, i, prevId);
    }

    function sviVol(DeriveOptionMath.Svi memory s, uint256 strike) external pure returns (uint256) {
        return DeriveOptionMath.sviVol(s, strike);
    }

    function black76(uint256 fwd, uint256 strike, uint256 vol, uint256 tau, int256 rate, bool isCall)
        external
        pure
        returns (uint256)
    {
        return DeriveOptionMath.black76(fwd, strike, vol, tau, rate, isCall);
    }
}

/// @notice Library-level guards for the share proof, the record decoder and the option maths. The adapter's tests
///         reach these libraries only through whole submits on small synthetic blobs (at most a few shares, no NMT
///         path) and two or three real batches, so tree shapes beyond those and malformed record bytes are untested.
///         Each test names the break (M0xx) of one source line that it catches.
///         Reference for `locate`: celestia-app `pkg/inclusion` (`SubTreeWidth`, `MerkleMountainRangeSizes`).
contract DeriveLibrariesGapsTest is Test {
    DeriveLibrariesGapsHarness internal h = new DeriveLibrariesGapsHarness();

    bytes29 internal constant NS = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdc");

    // ───────────────────────────────────────────────────────────── locate

    function _ceilPow2(uint256 x) internal pure returns (uint256 r) {
        r = 1;
        while (r < x) r <<= 1;
    }

    function _floorPow2(uint256 x) internal pure returns (uint256 r) {
        r = 1;
        while (r << 1 <= x) r <<= 1;
    }

    function _ceilSqrt(uint256 x) internal pure returns (uint256 r) {
        while (r * r < x) ++r;
    }

    function _log2(uint256 x) internal pure returns (uint256 d) {
        while (x > 1) {
            x >>= 1;
            ++d;
        }
    }

    /// @dev celestia-app: `SubTreeWidth = min(ceilPow2(ceil(n / 64)), ceilPow2(ceil(sqrt n)))`; the subtree sizes are
    ///      the greedy mountain range of `n` with `width` as the largest tree. For every index of every blob size up
    ///      to 300 shares: the subtree, the position in it, its depth and the number of subtrees.
    function test_missing_locateMatchesCelestiaMountainRange() public {
        vm.pauseGasMetering();
        uint256[8] memory big = [uint256(191), 255, 256, 257, 300, 513, 4097, 5000];
        for (uint256 q; q < 140 + big.length; ++q) {
            uint256 n = q < 140 ? q + 1 : big[q - 140];
            uint256 sub = _ceilPow2((n + 63) / 64);
            uint256 sq = _ceilPow2(_ceilSqrt(n));
            uint256 width = sub < sq ? sub : sq;
            // greedy sizes
            uint256[] memory sizes = new uint256[](n);
            uint256 count;
            for (uint256 left = n; left != 0;) {
                uint256 s = left >= width ? width : _floorPow2(left);
                sizes[count++] = s;
                left -= s;
            }
            uint256 index;
            for (uint256 t; t < count; ++t) {
                for (uint256 p; p < sizes[t]; ++p) {
                    (uint256 st, uint256 pos, uint256 depth, uint256 numSubtrees) = h.locate(index, n);
                    require(st == t && pos == p && depth == _log2(sizes[t]) && numSubtrees == count, "locate mismatch");
                    ++index;
                }
            }
        }
        vm.resumeGasMetering();
    }

    function test_missing_locateRefusesIndexAtOrAfterShareCount() public {
        vm.expectRevert(abi.encodeWithSelector(CelestiaShareProof.IndexOutOfRange.selector, 5, 5));
        h.locate(5, 5);
        vm.expectRevert(abi.encodeWithSelector(CelestiaShareProof.IndexOutOfRange.selector, 9, 5));
        h.locate(9, 5);
    }

    // ───────────────────────────────────────────────────────────── blob shapes through the whole proof

    /// @dev One record of `rows` zero-balance rows: about 31 bytes each, so the blob has about rows / 15.5 shares.
    function _blobOfRows(uint256 rows) internal pure returns (DeriveBlobBuilder.Blob memory b) {
        DeriveBlobBuilder.Coll[] memory coll = new DeriveBlobBuilder.Coll[](rows);
        for (uint256 i; i < rows; ++i) {
            coll[i] = DeriveBlobBuilder.Coll(address(uint160(0xE000 + i)), 0);
        }
        DeriveBlobBuilder.Rec[] memory recs = new DeriveBlobBuilder.Rec[](1);
        recs[0].id = 100;
        recs[0].owner = address(0xA11CE);
        recs[0].coll = coll;
        b = DeriveBlobBuilder.build(recs);
    }

    /// @dev Every share of blobs of 2 to 40 shares (odd and even, powers of two and not) verifies to the commitment
    ///      at its own index, including the last share of an odd-sized tree (the right edge of the RFC 6962 path).
    function test_missing_everyShareOfEveryBlobShapeVerifies() public {
        vm.pauseGasMetering();
        uint256[14] memory rowsFor = [uint256(20), 40, 55, 70, 85, 100, 110, 125, 140, 155, 170, 185, 300, 600];
        for (uint256 r; r < rowsFor.length; ++r) {
            DeriveBlobBuilder.Blob memory b = _blobOfRows(rowsFor[r]);
            uint256 n = b.shares.length;
            assertGe(n, 2);
            for (uint256 i; i < n; ++i) {
                DeriveBlobBuilder.Blob memory bb = b;
                bytes32 root = h.commitmentOf(
                    bb.shares[i], NS, i, n, new bytes[](0), DeriveBlobBuilder.shareProof(bb, i).rfcSiblings
                );
                assertEq(root, b.commitment, "share does not verify at its own index");
            }
        }
        vm.resumeGasMetering();
    }

    // ───────────────────────────────────────────────────────────── record decoding

    function _rec(uint256 id) internal pure returns (bytes memory) {
        DeriveBlobBuilder.Rec memory r;
        r.id = id;
        r.owner = address(0xA11CE);
        r.coll = new DeriveBlobBuilder.Coll[](1);
        r.coll[0] = DeriveBlobBuilder.Coll(address(0xD1), 7e12);
        return DeriveBlobBuilder.record(r);
    }

    function test_missing_decodeRefusesBadSeparator() public {
        bytes memory d = _rec(100); // 100 | 1 | 100 | 0 | manager ...
        d[1] = 0x02;
        vm.expectRevert(DeriveRecord.NotARecord.selector);
        h.decode(d, 0);
    }

    function test_missing_decodeRefusesRepeatedIdMismatch() public {
        bytes memory d = _rec(100);
        d[2] = bytes1(uint8(101));
        vm.expectRevert(DeriveRecord.NotARecord.selector);
        h.decode(d, 0);
    }

    function test_missing_decodeRefusesNonZeroFlag() public {
        bytes memory d = _rec(100);
        d[3] = 0x01;
        vm.expectRevert(DeriveRecord.NotARecord.selector);
        h.decode(d, 0);
    }

    function test_missing_decodeReadsOwnerBalanceAndEnd() public view {
        bytes memory d = _rec(100);
        DeriveRecord.Record memory r = h.decode(d, 0);
        assertEq(r.subaccountId, 100);
        assertEq(r.owner, address(0xA11CE));
        assertEq(r.collateral.length, 1);
        assertEq(r.collateral[0].asset, address(0xD1));
        assertEq(r.collateral[0].balance, 7e12);
        assertEq(r.end, d.length);
    }

    // ───────────────────────────────────────────────────────────── next-record head

    function _head(uint256 a, uint8 sep, uint256 b) internal pure returns (bytes memory) {
        return abi.encodePacked(DeriveBlobBuilder.varint(a), sep, DeriveBlobBuilder.varint(b), uint8(0));
    }

    function test_missing_isHeadAfterAcceptsOnlyAHigherRepeatedIdWithSeparator() public view {
        assertTrue(h.isHeadAfter(_head(101, 1, 101), 0, 100), "valid");
        assertFalse(h.isHeadAfter(_head(100, 1, 100), 0, 100), "equal id");
        assertFalse(h.isHeadAfter(_head(99, 1, 99), 0, 100), "lower id");
        assertFalse(h.isHeadAfter(_head(101, 1, 102), 0, 100), "ids differ");
        assertFalse(h.isHeadAfter(_head(101, 2, 101), 0, 100), "separator");
    }

    // ───────────────────────────────────────────────────────────── varints

    function test_missing_varintRoundTripsEveryWidthAndTruncates() public {
        uint256[12] memory vs = [
            uint256(0),
            250,
            251,
            255,
            65_535,
            65_536,
            type(uint32).max,
            uint256(type(uint32).max) + 1,
            type(uint64).max,
            uint256(type(uint64).max) + 1,
            1e30,
            type(uint128).max
        ];
        for (uint256 i; i < vs.length; ++i) {
            bytes memory e = DeriveBlobBuilder.varint(vs[i]);
            (uint256 v, uint256 next) = h.varint(e, 0);
            assertEq(v, vs[i], "value");
            assertEq(next, e.length, "next");
            if (e.length > 1) {
                bytes memory cut = new bytes(e.length - 1);
                for (uint256 k; k < cut.length; ++k) {
                    cut[k] = e[k];
                }
                vm.expectRevert(DeriveRecord.Truncated.selector);
                h.varint(cut, 0);
            }
        }
    }

    function test_missing_zigzagDecodesNegativeBalances() public view {
        for (uint256 i; i < 6; ++i) {
            int256[6] memory vs = [int256(0), 1, -1, 5e12, -5e12, -(int256(1) << 70)];
            bytes memory d = abi.encodePacked(DeriveBlobBuilder.varint(DeriveBlobBuilder.zigzag(vs[i])));
            (uint256 raw,) = h.varint(d, 0);
            assertEq(DeriveRecord.zigzag(raw), vs[i]);
        }
    }

    // ───────────────────────────────────────────────────────────── first share

    function test_missing_numSharesOfBoundaries() public view {
        // sequence length L: 1 share up to 478 bytes, then one more per 482
        uint32[6] memory lens = [uint32(1), 478, 479, 478 + 482, 478 + 483, 478 + 482 * 30 + 1];
        uint256[6] memory want = [uint256(1), 1, 2, 2, 3, 32];
        for (uint256 i; i < lens.length; ++i) {
            bytes memory share = new bytes(512);
            bytes memory head = abi.encodePacked(NS, uint8(1), lens[i]);
            for (uint256 k; k < head.length; ++k) {
                share[k] = head[k];
            }
            assertEq(h.numSharesOf(share), want[i]);
        }
    }

    function test_missing_numSharesOfRefusesContinuationShare() public {
        bytes memory share = new bytes(512);
        bytes memory head = abi.encodePacked(NS, uint8(0), uint32(100));
        for (uint256 k; k < head.length; ++k) {
            share[k] = head[k];
        }
        vm.expectRevert(CelestiaShareProof.NotFirstShare.selector);
        h.numSharesOf(share);
    }

    // ───────────────────────────────────────────────────────────── SVI and Black-76 guards

    function _svi(int256 a, uint256 b, int256 rho, uint256 sigma) internal pure returns (DeriveOptionMath.Svi memory) {
        return DeriveOptionMath.Svi({a: a, b: b, rho: rho, m: 0, sigma: sigma, sviFwd: 100e18, refTau: 1e18});
    }

    /// @dev The total variance is capped at 144: a surface asking for 150 prices at sqrt(144) = 12.
    function test_missing_sviTotalVarianceIsCappedAt144() public view {
        assertEq(h.sviVol(_svi(150e18, 0, 0, 1e18), 100e18), 12e18);
    }

    /// @dev Strikes beyond four standard deviations of the surface are clamped to the same log-moneyness, so two
    ///      strikes far apart price at one vol, on both sides.
    function test_missing_sviLogMoneynessIsClampedBothSides() public view {
        DeriveOptionMath.Svi memory s = _svi(0, 1e18, 0, 0.25e18); // kBound = 4 sqrt(0.25) = 2
        assertEq(h.sviVol(s, 1e18), h.sviVol(s, 0.1e18), "far below");
        assertEq(h.sviVol(s, 10_000e18), h.sviVol(s, 100_000e18), "far above");
    }

    /// @dev A surface whose variance dips below 0 (a = -0.7, minimum at k = -2.06) is refused, not read as a huge
    ///      unsigned number and capped at the maximum vol.
    function test_missing_sviNegativeVarianceIsRefused() public {
        DeriveOptionMath.Svi memory s = _svi(-0.7e18, 1e18, 0.9e18, 1e18);
        vm.expectRevert(DeriveOptionMath.NegativeVariance.selector);
        h.sviVol(s, 12.75e18);
    }

    function test_missing_black76RefusesZeroStrike() public {
        vm.expectRevert(DeriveOptionMath.NonPositiveStrike.selector);
        h.black76(100e18, 0, 30e18, 1e18, 0, true); // total vol 30 is above the cap, so nothing else trips first
    }
}
