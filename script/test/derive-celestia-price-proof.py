#!/usr/bin/env python3
"""Build the Celestia share proof of the HYPE spot inside a Derive batch blob, for
`DeriveCelestiaSpot_CustomPriceFeed.update`.

Every Derive batch blob carries, near its end, the engine's oracle-feed map: one entry per currency, sorted by a
16-byte name. The HYPE entry is the engine's own copy of its HYPE spot, stored in the layout of a signed spot item
(price, confidence, timestamp, deadline); nobody signed it and it equals none of the items the public API serves. This
script finds
that entry, decodes it exactly as the feed contract does, and proves the shares that hold it (plus the blob's share 0,
which fixes the share count) against the blob's Celestia commitment, the same one VAPP.celestiaLastCommitment() holds.

The layout is reverse engineered from 70 consecutive real batches (Derive publishes none); see
docs/decisions/0031-derive-celestia-attested-adapter.md ("A HYPE price from the same batch"). Entry head, from the
start `o` of the 16-byte name:
  o-18 .. o     constant 18-byte trailer that every table entry ends with (here: the previous entry's)
  o    .. o+16  "HYPE" + 12 zero bytes
  o+16          0x01 (Some)
  price         bincode varint (tag 0xfd u64 or 0xfe u128), USD scaled 1e18
  confidence    varint, exactly 1e18
  t1, t2, t3    each 0xfc + u32 LE: the entry's timestamp, its deadline (= t1 + 3600), t1 + 180

Usage:
  derive-celestia-price-proof.py --blob-file FILE.blob.gz --commitment 0x... [--height H] [--currency HYPE]
  derive-celestia-price-proof.py --block N        read VAPP.getCelestiaAnchor() at Ethereum block N and fetch the
                                                  blob from Celestia (default: newest block)
  options: --out FILE (default stdout), --eth-rpc URL, --celestia-rpc URL
  offline batch context (echoed under "batch"; online mode reads it from Ethereum at the anchor block):
    --eth-block N --eth-time T --last-op-timestamp T

ETH RPC (online mode): --eth-rpc, else $MAINNET_URL, else Alchemy with $ALCHEMY_API_KEY, else a public node.
Output JSON (hex strings): {celestiaHeight, commitment, batch: {ethBlock, ethTime, lastOpTimestamp}, firstShare,
price: {entryOffset, shares}, expected: {name, price18, timestamp, deadline}}; read by test/prices/protocols/ via DeriveSpotFixture. Offsets are relative to the
concatenated share payloads (share headers stripped), like prove_record in derive-celestia-proof.py.
"""
import argparse
import gzip
import importlib.util
import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("derive_celestia_proof", os.path.join(_HERE, "derive-celestia-proof.py"))
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)

TRAILER = bytes.fromhex("fd004a4d220f000000" "fd00a0db215d000000")
CONFIDENCE = bytes.fromhex("fd000064a7b3b6e00d")  # varint(1e18)
HEARTBEAT_DEADLINE = 3600
GET_LAST_OP = "0x6553d16a"  # lastOpTimestamp()


def entry_head(name):
    """The 16-byte currency name as it sits in the blob: ASCII, zero padded."""
    raw = name.encode()
    if not 0 < len(raw) <= 16:
        sys.exit("currency name must be 1..16 ASCII bytes")
    return raw + b"\x00" * (16 - len(raw))


def decode_entry(data, o, check_trailer=True):
    """Decode the entry whose name starts at `o` exactly as the contract does; None if any check fails.
    `check_trailer=False` is for building negative fixtures (another currency's entry, whose predecessor differs)."""
    # Name (16), Some (1) and the price tag (1) must be in the data before they are read.
    if o < len(TRAILER) or o + 18 > len(data) or data[o + 16] != 1:
        return None
    if check_trailer and data[o - len(TRAILER):o] != TRAILER:
        return None
    i = o + 17
    tag = data[i]
    if tag not in (0xFD, 0xFE):
        return None
    width = 8 if tag == 0xFD else 16
    # The whole entry: price tag and value, confidence, three tagged u32 timestamps. An entry cut by the end of the
    # data is not an entry (the contract's reads revert with BadOffset there).
    if i + 1 + width + len(CONFIDENCE) + 15 > len(data):
        return None
    price18 = int.from_bytes(data[i + 1:i + 1 + width], "little")
    i += 1 + width
    if data[i:i + len(CONFIDENCE)] != CONFIDENCE:
        return None
    i += len(CONFIDENCE)
    times = []
    for _ in range(3):
        if data[i] != 0xFC:
            return None
        times.append(int.from_bytes(data[i + 1:i + 5], "little"))
        i += 5
    t1, t2, _t3 = times
    if t2 != t1 + HEARTBEAT_DEADLINE:
        return None
    return {"price18": price18, "timestamp": t1, "deadline": t2, "end": i}


def find_entry(data, name, check_trailer=True):
    head = entry_head(name) + b"\x01"
    hits, i = [], data.find(head)
    while i != -1:
        entry = decode_entry(data, i, check_trailer)
        if entry:
            hits.append((i, entry))
        i = data.find(head, i + 1)
    if len(hits) != 1:
        sys.exit(f"expected exactly one {name} entry in the blob, found {len(hits)}")
    return hits[0]


def price_proof(tree, data, name, check_trailer=True):
    o, entry = find_entry(data, name, check_trailer)
    s0, s1 = base.share_of(o - len(TRAILER)), base.share_of(entry["end"] - 1)
    out = {"entryOffset": o - base.data_start(s0), "shares": [tree.prove(i) for i in range(s0, s1 + 1)]}
    return out, entry


def load_blob(a):
    if a.blob_file:
        if not a.commitment:
            sys.exit("--blob-file needs --commitment")
        with gzip.open(a.blob_file, "rb") as fh:
            data = fh.read()
        tree = base.Tree(data)
        commitment = a.commitment.lower()
        if "0x" + tree.commitment.hex() != commitment:
            sys.exit(f"{a.blob_file} recomputes to 0x{tree.commitment.hex()}, not {commitment}")
        batch = {"ethBlock": a.eth_block, "ethTime": a.eth_time, "lastOpTimestamp": a.last_op_timestamp}
        return data, tree, a.height or 0, commitment, batch
    eth_url = a.eth_rpc or os.environ.get("MAINNET_URL") or (
        f"https://eth-mainnet.g.alchemy.com/v2/{os.environ['ALCHEMY_API_KEY']}" if os.environ.get("ALCHEMY_API_KEY")
        else "https://ethereum-rpc.publicnode.com")
    block = a.block or int(base.eth(eth_url, "eth_blockNumber", []), 16)
    anchor = base.eth(eth_url, "eth_call", [{"to": base.VAPP, "data": base.GET_ANCHOR}, hex(block)])[2:]
    height, commitment = int(anchor[0:64], 16), "0x" + anchor[128:192]
    last_op = int(base.eth(eth_url, "eth_call", [{"to": base.VAPP, "data": GET_LAST_OP}, hex(block)]), 16)
    eth_time = int(base.eth(eth_url, "eth_getBlockByNumber", [hex(block), False])["timestamp"], 16)
    batch = {"ethBlock": block, "ethTime": eth_time, "lastOpTimestamp": last_op}
    for blob in base.derive_blobs(base.celestia_block(a.celestia_rpc, height)):
        tree = base.Tree(blob)
        if "0x" + tree.commitment.hex() == commitment:
            return blob, tree, height, commitment, batch
    sys.exit(f"no Derive blob at Celestia {height} recomputes to {commitment}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--blob-file", help="a recorded blob (gzip); offline mode")
    ap.add_argument("--commitment", help="the batch's commitment (0x...), with --blob-file")
    ap.add_argument("--height", type=int, help="Celestia height of the recorded blob (informational)")
    ap.add_argument("--block", type=int, help="online: Ethereum block to read VAPP.getCelestiaAnchor() at")
    ap.add_argument("--eth-block", type=int, help="offline: the Ethereum block the batch landed in")
    ap.add_argument("--eth-time", type=int, help="offline: that block's timestamp")
    ap.add_argument("--last-op-timestamp", type=int, help="offline: VAPP.lastOpTimestamp() after the batch")
    ap.add_argument("--currency", default="HYPE")
    ap.add_argument("--no-trailer-check", action="store_true",
                    help="negative fixtures only: prove another currency's entry, whatever precedes it")
    ap.add_argument("--out")
    ap.add_argument("--eth-rpc")
    ap.add_argument("--celestia-rpc", default="https://rpc.celestia.pops.one")
    a = ap.parse_args()

    data, tree, height, commitment, batch = load_blob(a)
    price, entry = price_proof(tree, data, a.currency, not a.no_trailer_check)
    out = {"celestiaHeight": height, "commitment": commitment, "batch": batch, "firstShare": tree.prove(0), "price": price,
           "expected": {"name": a.currency, "price18": entry["price18"], "timestamp": entry["timestamp"],
                        "deadline": entry["deadline"]}}
    text = json.dumps(out, indent=1)
    if a.out:
        with open(a.out, "w") as fh:
            fh.write(text + "\n")
    else:
        print(text)


if __name__ == "__main__":
    main()
