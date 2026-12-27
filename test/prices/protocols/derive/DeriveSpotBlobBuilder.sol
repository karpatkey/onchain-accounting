// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {DeriveCelestiaSpot_CustomPriceFeed} from "src/prices/protocols/DeriveCelestiaSpot_CustomPriceFeed.sol";

/// @notice Builds small synthetic Derive blobs holding one oracle-feed entry (the HYPE spot head), with their
///         Celestia share commitment and proofs, so unit tests can break each decode rule with chosen bytes.
/// @dev Test-only. Under 64 shares the celestia-app subtree width is 1: every share is its own subtree, NMT paths are
///      empty, and the commitment is the RFC 6962 root over per-share leaves. The helpers below are copied from
///      `DeriveBlobBuilder` (which only builds subaccount blobs). The NMT path is exercised by the real-batch
///      fixtures (subtree width 16), checked against commitments recorded on Ethereum.
library DeriveSpotBlobBuilder {
    bytes29 internal constant NS = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdc");
    uint256 internal constant FIRST_DATA = 512 - 34;
    uint256 internal constant CONT_DATA = 512 - 30;
    bytes18 internal constant TRAILER = hex"fd004a4d220f000000fd00a0db215d000000";

    struct Entry {
        bytes16 name;
        bool trailer; // write the previous entry's 18-byte trailer before the name
        bool wide; // price as 0xfe u128 (else 0xfd u64)
        uint256 price18;
        uint256 confidence; // written as 0xfd u64
        uint32 t1;
        uint32 t2;
        uint32 t3;
    }

    struct Blob {
        bytes data;
        uint256 entryStart; // offset of the name in `data`
        uint256 entryEnd; // end of t3
        bytes32 commitment;
        bytes[] shares;
    }

    /// @notice The entry as real batches carry it: trailer, u128 price, confidence 1e18, t2 = t1 + 3600, t3 = t1 + 180.
    function entry(bytes16 name, uint256 price18, uint32 t1) internal pure returns (Entry memory e) {
        e = Entry({
            name: name,
            trailer: true,
            wide: true,
            price18: price18,
            confidence: 1e18,
            t1: t1,
            t2: t1 + 3600,
            t3: t1 + 180
        });
    }

    function encode(Entry memory e) internal pure returns (bytes memory out) {
        out = abi.encodePacked(e.trailer ? TRAILER : bytes18(0), e.name, uint8(1));
        out = abi.encodePacked(
            out,
            e.wide
                ? abi.encodePacked(uint8(0xfe), _le(e.price18, 16))
                : abi.encodePacked(uint8(0xfd), _le(e.price18, 8))
        );
        out = abi.encodePacked(out, uint8(0xfd), _le(e.confidence, 8));
        out = abi.encodePacked(out, uint8(0xfc), _le(e.t1, 4), uint8(0xfc), _le(e.t2, 4), uint8(0xfc), _le(e.t3, 4));
    }

    /// @notice A blob: `padBefore` filler bytes, the entry (its 18 trailer bytes included), then 200 filler bytes.
    ///         `padBefore` positions the entry across share boundaries.
    function build(Entry memory e, uint256 padBefore) internal pure returns (Blob memory b) {
        bytes memory pre = new bytes(padBefore);
        for (uint256 i; i < padBefore; ++i) {
            pre[i] = bytes1(uint8(0x11 + (i % 7)));
        }
        bytes memory post = new bytes(200);
        for (uint256 i; i < 200; ++i) {
            post[i] = bytes1(uint8(0x80 + (i % 5)));
        }
        bytes memory enc = encode(e);
        b.data = abi.encodePacked(pre, enc, post);
        b.entryStart = padBefore + 18;
        b.entryEnd = padBefore + enc.length;
        b.shares = _shares(b.data);
        b.commitment = _rfcRoot(_leaves(b.shares));
    }

    // ─────────────────────────────────────────────────────────────── proofs

    function firstShare(Blob memory b) internal pure returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory) {
        return shareProof(b, 0);
    }

    /// @notice The shares covering the 18 bytes before the name up to the end of t3, with the name's offset in them.
    function priceProof(Blob memory b) internal pure returns (DeriveCelestiaSpot_CustomPriceFeed.PriceProof memory p) {
        uint256 s0 = _shareOf(b.entryStart - 18);
        uint256 s1 = _shareOf(b.entryEnd - 1);
        p.entryOffset = b.entryStart - _dataStart(s0);
        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](s1 - s0 + 1);
        for (uint256 i = s0; i <= s1; ++i) {
            p.shares[i - s0] = shareProof(b, i);
        }
    }

    /// @notice Share `i` and its path. Under 64 shares every share is its own subtree, so the NMT path is empty.
    function shareProof(Blob memory b, uint256 i)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.ShareProof memory s)
    {
        s.index = i;
        s.share = bytes.concat(b.shares[i]); // a copy: tests that alter a proof's share must not alter the blob
        s.nmtSiblings = new bytes[](0);
        s.rfcSiblings = _rfcPath(_leaves(b.shares), i);
    }

    // ─────────────────────────────────────────────────────────────── internals

    function _shares(bytes memory data) private pure returns (bytes[] memory out) {
        uint256 n = data.length <= FIRST_DATA ? 1 : 1 + (data.length - FIRST_DATA + CONT_DATA - 1) / CONT_DATA;
        out = new bytes[](n);
        uint256 off;
        for (uint256 i; i < n; ++i) {
            bytes memory head =
                i == 0 ? abi.encodePacked(NS, uint8(1), uint32(data.length)) : abi.encodePacked(NS, uint8(0));
            uint256 room = 512 - head.length;
            bytes memory chunk = new bytes(room);
            for (uint256 j; j < room && off < data.length; ++j) {
                chunk[j] = data[off++];
            }
            out[i] = abi.encodePacked(head, chunk);
        }
    }

    function _leaves(bytes[] memory shares) private pure returns (bytes32[] memory out) {
        out = new bytes32[](shares.length);
        for (uint256 i; i < shares.length; ++i) {
            bytes memory node = abi.encodePacked(NS, NS, sha256(abi.encodePacked(bytes1(0x00), NS, shares[i])));
            out[i] = sha256(abi.encodePacked(bytes1(0x00), node));
        }
    }

    function _split(uint256 n) private pure returns (uint256 k) {
        k = 1;
        while (k << 1 < n) k <<= 1;
    }

    function _rfcRoot(bytes32[] memory leaves) private pure returns (bytes32) {
        return _root(leaves, 0, leaves.length);
    }

    function _root(bytes32[] memory l, uint256 from, uint256 n) private pure returns (bytes32) {
        if (n == 1) return l[from];
        uint256 k = _split(n);
        return sha256(abi.encodePacked(bytes1(0x01), _root(l, from, k), _root(l, from + k, n - k)));
    }

    function _rfcPath(bytes32[] memory l, uint256 m) private pure returns (bytes32[] memory) {
        bytes32[] memory tmp = new bytes32[](64);
        uint256 len = _path(l, 0, l.length, m, tmp, 0);
        bytes32[] memory out = new bytes32[](len);
        for (uint256 i; i < len; ++i) {
            out[i] = tmp[i];
        }
        return out;
    }

    /// @dev Writes the audit path bottom-up into `out` starting at `at`; returns the new length.
    function _path(bytes32[] memory l, uint256 from, uint256 n, uint256 m, bytes32[] memory out, uint256 at)
        private
        pure
        returns (uint256)
    {
        if (n == 1) return at;
        uint256 k = _split(n);
        if (m < k) {
            at = _path(l, from, k, m, out, at);
            out[at] = _root(l, from + k, n - k);
        } else {
            at = _path(l, from + k, n - k, m - k, out, at);
            out[at] = _root(l, from, k);
        }
        return at + 1;
    }

    function _dataStart(uint256 i) private pure returns (uint256) {
        return i == 0 ? 0 : FIRST_DATA + (i - 1) * CONT_DATA;
    }

    function _shareOf(uint256 p) private pure returns (uint256) {
        return p < FIRST_DATA ? 0 : 1 + (p - FIRST_DATA) / CONT_DATA;
    }

    function _le(uint256 v, uint256 n) private pure returns (bytes memory out) {
        out = new bytes(n);
        for (uint256 i; i < n; ++i) {
            out[i] = bytes1(uint8(v >> (8 * i)));
        }
    }
}
