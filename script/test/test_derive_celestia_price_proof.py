#!/usr/bin/env python3
"""Pins derive-celestia-price-proof.py: the entry decoder and the proofs it builds, against the real-batch fixtures
the Solidity tests use (`test/integration/derive-celestia/spot_*.json`). No network.

Run from this directory with `python3 -m unittest test_derive_celestia_price_proof`.
"""
import importlib.util
import json
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
FIXTURES = HERE.parent.parent / "test" / "integration" / "derive-celestia"

_spec = importlib.util.spec_from_file_location("derive_celestia_price_proof", HERE / "derive-celestia-price-proof.py")
m = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(m)


def entry(name=b"HYPE", price=64 * 10**18, t1=1_800_000_000, conf=10**18, trailer=True, deadline=3600):
    le = lambda v, n: v.to_bytes(n, "little")
    return ((m.TRAILER if trailer else b"\x00" * 18) + name.ljust(16, b"\x00") + b"\x01" + b"\xfe" + le(price, 16)
            + b"\xfd" + le(conf, 8) + b"\xfc" + le(t1, 4) + b"\xfc" + le(t1 + deadline, 4) + b"\xfc" + le(t1 + 180, 4))


class DecodeEntry(unittest.TestCase):
    def test_decodes_the_layout(self):
        d = b"\x11" * 40 + entry()
        got = m.decode_entry(d, 40 + 18)
        self.assertEqual(got["price18"], 64 * 10**18)
        self.assertEqual(got["timestamp"], 1_800_000_000)
        self.assertEqual(got["deadline"], 1_800_003_600)
        self.assertEqual(got["end"], len(d))

    def test_every_check_refuses(self):
        for kw in ({"trailer": False}, {"conf": 10**18 + 1}, {"deadline": 3599}):
            d = b"\x11" * 40 + entry(**kw)
            self.assertIsNone(m.decode_entry(d, 58), kw)
        self.assertIsNone(m.decode_entry(b"\x11" * 40 + entry(), 57), "misaligned by one byte")

    def test_other_currency_needs_the_flag(self):
        d = b"\x11" * 40 + entry(name=b"KHYPE", trailer=False)
        self.assertIsNone(m.decode_entry(d, 58))
        self.assertIsNotNone(m.decode_entry(d, 58, check_trailer=False))

    def test_entry_cut_by_end_of_data_is_not_an_entry(self):
        """A candidate whose bytes run past the data is refused, not read short or raised on; one that ends exactly at
        the end of the data decodes (u128 and u64 price alike)."""
        u64 = entry()[:35] + b"\xfd" + (10 * 10**18).to_bytes(8, "little") + entry()[52:]  # u64 holds up to ~18.4e18
        for full in (b"\x11" * 40 + entry(), b"\x11" * 40 + u64):
            self.assertEqual(m.decode_entry(full, 58)["end"], len(full))
            for cut in range(58, len(full)):
                self.assertIsNone(m.decode_entry(full[:cut], 58), cut)


class Fixtures(unittest.TestCase):
    def test_fixtures_are_consistent(self):
        for f in sorted(FIXTURES.glob("spot_hype_*.json")):
            d = json.loads(f.read_text())
            e = d["expected"]
            self.assertEqual(e["name"], "HYPE")
            self.assertEqual(e["deadline"], e["timestamp"] + 3600, f.name)
            self.assertLessEqual(e["timestamp"], d["batch"]["lastOpTimestamp"], f.name)
            self.assertLessEqual(d["batch"]["lastOpTimestamp"] - e["timestamp"], 300, f.name)
            self.assertLess(d["batch"]["lastOpTimestamp"], d["batch"]["ethTime"], f.name)
            shares = d["price"]["shares"]
            self.assertIn(len(shares), (1, 2), f.name)
            self.assertEqual([s["index"] for s in shares], list(range(shares[0]["index"], shares[0]["index"] + len(shares))))
            # decode the proven bytes the way the contract joins them
            payload = b"".join(bytes.fromhex(s["share"][2:])[34 if s["index"] == 0 else 30:] for s in shares)
            got = m.decode_entry(payload, d["price"]["entryOffset"])
            self.assertEqual(got["price18"], e["price18"], f.name)
            self.assertEqual(got["timestamp"], e["timestamp"], f.name)


if __name__ == "__main__":
    unittest.main()
