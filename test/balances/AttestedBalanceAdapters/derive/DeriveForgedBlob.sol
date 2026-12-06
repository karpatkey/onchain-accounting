// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8;

import {
    DeriveCelestiaAttestedBalanceAdapter
} from "src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol";
import {IDeriveOptionPricer} from "src/balances/AttestedBalanceAdapters/derive/IDeriveOptionPricer.sol";
import {CelestiaShareProof} from "src/balances/AttestedBalanceAdapters/derive/CelestiaShareProof.sol";

/// @notice (variant of DeriveBlobBuilder for forged inputs: namespace is a parameter, raw data blobs and free-form proofs)
///         Builds small synthetic Derive blobs and their Celestia share proofs, so unit tests can exercise every
///         acceptance rule with chosen owners, assets and balances.
/// @dev Test-only and deliberately small: under 64 shares the celestia-app subtree width is 1, so every share is
///      its own subtree, the NMT paths are empty, and the commitment is the RFC 6962 root over per-share leaves.
///      The NMT path itself is exercised by the real-batch fixtures (subtree width 16), which were checked against
///      commitments recorded on Ethereum, so this builder sharing code paths with the verifier cannot hide a bug in
///      the hashing.
library ForgedBlob {
    bytes29 internal constant NS = bytes29(hex"0000000000000000000000000000000000000046023b2bfb8ba6dc6fdc");

    struct Coll {
        address asset;
        int256 balance; // 12-decimal fixed point
    }

    struct Opt {
        address asset; // Derive option asset id
        uint256 strike8; // 8-decimal USD
        bool isCall;
        int256 amount; // 12-decimal fixed point; negative = short
        uint256 expiry; // Unix seconds, the series' expiry
    }

    struct Rec {
        uint256 id;
        address owner;
        Coll[] coll;
        uint256 perps;
        Opt[] opts;
    }

    struct Blob {
        bytes data;
        uint256[] starts; // record start offsets in `data`
        uint256[] ends;
        bytes32 commitment;
        bytes[] shares;
        bytes29 ns;
    }

    // ─────────────────────────────────────────────────────────────── encoding

    function varint(uint256 v) internal pure returns (bytes memory) {
        if (v < 251) return abi.encodePacked(uint8(v));
        if (v < 1 << 16) return abi.encodePacked(uint8(0xfb), _le(v, 2));
        if (v < 1 << 32) return abi.encodePacked(uint8(0xfc), _le(v, 4));
        if (v < 1 << 64) return abi.encodePacked(uint8(0xfd), _le(v, 8));
        return abi.encodePacked(uint8(0xfe), _le(v, 16));
    }

    function zigzag(int256 v) internal pure returns (uint256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return v >= 0 ? uint256(v) << 1 : (uint256(-v) << 1) - 1;
    }

    function record(Rec memory r) internal pure returns (bytes memory out) {
        out = abi.encodePacked(varint(r.id), uint8(1), varint(r.id), uint8(0), uint8(2), r.owner);
        out = abi.encodePacked(out, varint(r.perps));
        for (uint256 i; i < r.perps; ++i) {
            out = abi.encodePacked(out, address(0xBEEF), uint8(0), varint(zigzag(10e12)), uint8(0), uint8(0));
        }
        out = abi.encodePacked(out, varint(r.coll.length));
        for (uint256 i; i < r.coll.length; ++i) {
            out = abi.encodePacked(out, r.coll[i].asset, uint8(0), varint(zigzag(r.coll[i].balance)), varint(1e12));
        }
        out = abi.encodePacked(out, varint(r.opts.length));
        for (uint256 i; i < r.opts.length; ++i) {
            Opt memory o = r.opts[i];
            out = abi.encodePacked(out, o.asset, varint(optionSubId(o.expiry, o.strike8, o.isCall)));
            out = abi.encodePacked(out, varint(zigzag(o.amount)));
        }
        out = abi.encodePacked(out, uint8(0), uint8(0), uint8(0), uint8(0));
    }

    /// @notice Derive's option series id: expiry in bits 0-31, 8-decimal strike in bits 32-94, call flag in bit 95.
    function optionSubId(uint256 expiry, uint256 strike8, bool isCall) internal pure returns (uint256) {
        return expiry | strike8 << 32 | (isCall ? uint256(1) << 95 : 0);
    }

    /// @notice A blob: previous commitment, the record count, the sorted records, then the start of the next
    ///         section (a count and an address), as in real blobs.
    function build(Rec[] memory recs) internal pure returns (Blob memory b) {
        return buildNs(recs, NS);
    }

    function buildNs(Rec[] memory recs, bytes29 ns) internal pure returns (Blob memory b) {
        b.starts = new uint256[](recs.length);
        b.ends = new uint256[](recs.length);
        b.data = abi.encodePacked(bytes32(0), varint(recs.length));
        for (uint256 i; i < recs.length; ++i) {
            b.starts[i] = b.data.length;
            b.data = abi.encodePacked(b.data, record(recs[i]));
            b.ends[i] = b.data.length;
        }
        b.data = abi.encodePacked(b.data, uint8(0x35), uint8(2), address(0x1234));
        b.ns = ns;
        b.shares = _shares(b.data, ns);
        b.commitment = _rfcRoot(_leaves(b.shares, ns));
    }

    /// @notice A blob over arbitrary bytes (records chosen by the test, not by `record`).
    function fromData(bytes memory data, bytes29 ns) internal pure returns (Blob memory b) {
        b.data = data;
        b.ns = ns;
        b.shares = _shares(data, ns);
        b.commitment = _rfcRoot(_leaves(b.shares, ns));
    }

    /// @notice Shares carry `hdrNs`, the tree hashes its leaves under `leafNs`.
    function fromDataLeafNs(bytes memory data, bytes29 hdrNs, bytes29 leafNs) internal pure returns (Blob memory b) {
        b.data = data;
        b.ns = leafNs;
        b.shares = _shares(data, hdrNs);
        b.commitment = _rfcRoot(_leaves(b.shares, leafNs));
    }

    /// @notice Proof for the record that starts at `recStart` in `b.data` and ends at `recEnd`; the shares cover
    ///         `[from, to)` of the blob data. `recordOffset`/`prevOffset` are relative to the first share's payload.
    function proofAt(
        Blob memory b,
        uint256 id,
        uint256 from,
        uint256 to,
        uint256 recStart,
        bool usePrevious,
        uint256 prevStart
    ) internal pure returns (DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p) {
        uint256 s0 = _shareOf(from);
        uint256 s1 = _shareOf(to - 1);
        p.subaccountId = id;
        p.recordOffset = recStart - CelestiaShareProof.dataOffsetOf(s0);
        p.usePrevious = usePrevious;
        p.prevOffset = usePrevious ? prevStart - CelestiaShareProof.dataOffsetOf(s0) : 0;
        p.shares = new DeriveCelestiaAttestedBalanceAdapter.ShareProof[](s1 - s0 + 1);
        for (uint256 i = s0; i <= s1; ++i) {
            p.shares[i - s0] = shareProof(b, i);
        }
    }

    function dataStart(uint256 shareIdx) internal pure returns (uint256) {
        return CelestiaShareProof.dataOffsetOf(shareIdx);
    }

    function shareOf(uint256 pos) internal pure returns (uint256) {
        return _shareOf(pos);
    }

    // ─────────────────────────────────────────────────────────────── proofs

    /// @notice Proof for record `k`, framed by the next record's head, or by the previous record if `usePrevious`.
    function proof(Blob memory b, uint256 k, uint256 id, bool usePrevious)
        internal
        pure
        returns (DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p)
    {
        uint256 from = usePrevious ? b.starts[k - 1] : b.starts[k];
        uint256 to = usePrevious ? b.ends[k] : b.ends[k] + 12;
        if (to > b.data.length) to = b.data.length;
        uint256 s0 = _shareOf(from);
        uint256 s1 = _shareOf(to - 1);

        p.subaccountId = id;
        p.recordOffset = b.starts[k] - CelestiaShareProof.dataOffsetOf(s0);
        p.usePrevious = usePrevious;
        p.prevOffset = usePrevious ? b.starts[k - 1] - CelestiaShareProof.dataOffsetOf(s0) : 0;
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
        s.rfcSiblings = _rfcPath(_leaves(b.shares, b.ns), i);
    }

    /// @notice The submit payload with no feeds: the blob's share 0 (it fixes the share count) and the subaccount proofs.
    function payload(Blob memory b, DeriveCelestiaAttestedBalanceAdapter.SubaccountProof memory p)
        internal
        pure
        returns (bytes memory)
    {
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps =
            new DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[](1);
        ps[0] = p;
        return payload(b, ps, noFeeds());
    }

    function payload(Blob memory b, DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps)
        internal
        pure
        returns (bytes memory)
    {
        return payload(b, ps, noFeeds());
    }

    /// @notice The submit payload: the blob's share 0 (it fixes the share count), the subaccount proofs, and the
    ///         feeds as their own `bytes` (the adapter decodes them in a second step).
    function payload(
        Blob memory b,
        DeriveCelestiaAttestedBalanceAdapter.SubaccountProof[] memory ps,
        IDeriveOptionPricer.Feeds memory feeds
    ) internal pure returns (bytes memory) {
        return abi.encode(shareProof(b, 0), ps, abi.encode(feeds));
    }

    function noFeeds() internal pure returns (IDeriveOptionPricer.Feeds memory f) {
        f.spots = new IDeriveOptionPricer.SpotFeed[](0);
        f.forwards = new IDeriveOptionPricer.ForwardFeed[](0);
        f.rates = new IDeriveOptionPricer.RateFeed[](0);
        f.vols = new IDeriveOptionPricer.VolFeed[](0);
    }

    // ─────────────────────────────────────────────────────────────── internals

    function _shares(bytes memory data, bytes29 ns) private pure returns (bytes[] memory out) {
        uint256 n = data.length <= CelestiaShareProof.FIRST_DATA
            ? 1
            : 1 + (data.length - CelestiaShareProof.FIRST_DATA + CelestiaShareProof.CONT_DATA - 1)
                / CelestiaShareProof.CONT_DATA;
        out = new bytes[](n);
        uint256 off;
        for (uint256 i; i < n; ++i) {
            bytes memory head =
                i == 0 ? abi.encodePacked(ns, uint8(1), uint32(data.length)) : abi.encodePacked(ns, uint8(0));
            uint256 room = CelestiaShareProof.SHARE_SIZE - head.length;
            bytes memory chunk = new bytes(room);
            for (uint256 j; j < room && off < data.length; ++j) {
                chunk[j] = data[off++];
            }
            out[i] = abi.encodePacked(head, chunk);
        }
    }

    function _leaves(bytes[] memory shares, bytes29 ns) private pure returns (bytes32[] memory out) {
        out = new bytes32[](shares.length);
        for (uint256 i; i < shares.length; ++i) {
            bytes memory node = abi.encodePacked(ns, ns, sha256(abi.encodePacked(bytes1(0x00), ns, shares[i])));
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

    function _shareOf(uint256 p) private pure returns (uint256) {
        return
            p < CelestiaShareProof.FIRST_DATA
                ? 0
                : 1 + (p - CelestiaShareProof.FIRST_DATA) / CelestiaShareProof.CONT_DATA;
    }

    function _le(uint256 v, uint256 n) private pure returns (bytes memory out) {
        out = new bytes(n);
        for (uint256 i; i < n; ++i) {
            out[i] = bytes1(uint8(v >> (8 * i)));
        }
    }
}
