#!/usr/bin/env python3
"""Pins derive-celestia-proof.py's offline half: the record decoder, the signed-feed selection and its float
reference of DeriveOptionPricer, against the real-batch fixtures the Solidity tests use; and the settlement
preflight's verdicts against a stubbed chain.

Run from this directory with `python3 -m unittest test_derive_celestia_proof` (also under `python3 -O`). No network
beyond a loopback HTTP server.
The reference values asserted here are the ones DeriveCelestiaAttestedBalanceAdapter.t.sol pins for the adapter,
so the two implementations are held to each other; test_scriptFixture_optionsMatchReference closes the loop on
a fixture the script wrote itself.
"""
import contextlib
import copy
import http.server
import importlib.util
import io
import json
import os
import socket
import sys
import threading
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
FIXTURES = HERE.parent.parent / "test" / "integration" / "derive-celestia"

_spec = importlib.util.spec_from_file_location("derive_celestia_proof", HERE / "derive-celestia-proof.py")
p = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(p)

ETH = "0x4bb4c3cdc7562f08e9910a0c7d8bb7e108861eb4"
BTC = "0xd0711b9ebe84b778483709cde62bacfdbae13623"
HYPE = "0x7344bf2afff9afcd6d024865fc0ca53bf03464d9"
USDC_TOKEN = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
HYPE_TOKEN = "0x0762365e088Fb8D285b295d782BB7b23690713e2"
DERIVE_HYPE = "0x2dd469db6ee0dbf0277f0f3021fd8a6486a751ce"
DERIVE_USDC = "0x57b03e14d409adc7fab6cfc44b5886cad2d5f02b"
DERIVE_USDT = "0x5e72430ec945ccc183c34e2860ffc2b5bac712c2"
USDT_TOKEN = "0xdAC17F958D2ee523a2206206994597C13D831ec7"


def load(name):
    return json.loads((FIXTURES / name).read_text())


def record_of(fixture):
    """Decode the proven record from a fixture's shares, as the adapter does (no prior knowledge of its fields)."""
    proof = fixture["proofs"][0]
    data = b"".join(bytes.fromhex(s["share"][2:])[34 if s["index"] == 0 else 30:] for s in proof["shares"])
    return p.parse_record(data, proof["recordOffset"])


def sub_id(expiry, strike8, is_call):
    return expiry | strike8 << 32 | int(is_call) << 95


class RecordDecodeTest(unittest.TestCase):
    def test_hype_puts_of_119408(self):
        fx = load("mark_119408.json")
        r = record_of(fx)
        self.assertEqual(r["id"], 119408)
        self.assertEqual(r["owner"], fx["account"])
        self.assertEqual(r["perps"], 0)
        self.assertEqual([(o["asset"], p.series(o["subId"]), o["amount"]) for o in r["options"]], [
            (HYPE, (1798185600, 70 * 10**8, False), -3000 * 10**12),
            (HYPE, (1798185600, 82 * 10**8, False), 3000 * 10**12),
        ])

    def test_option_series_of_117522_match_its_signed_feeds(self):
        r = record_of(load("mark_117522.json"))
        feeds = load("mark_feeds.json")["subaccounts"]["117522"]
        self.assertEqual(len(r["options"]), 8)
        got = {(p.OPTION_MARKETS[o["asset"]], p.series(o["subId"])[0]) for o in r["options"]}
        want = {(e["currency"], e["forward"]["expiry"]) for e in feeds["expiries"]}
        self.assertEqual(got, want)
        self.assertEqual({o["amount"] > 0 for o in r["options"]}, {True, False})


class ReferenceValueTest(unittest.TestCase):
    """The float reference lands on the adapter's pinned outputs (DeriveCelestiaAttestedBalanceAdapter.t.sol)."""

    def setUp(self):
        self.mf = load("mark_feeds.json")

    def expected(self, sid):
        r = record_of(load(f"mark_{sid}.json"))
        return p.expected_amounts([r], self.mf["subaccounts"][sid], self.mf["valuationTime"])

    def test_117522_eth_and_btc_calls(self):
        self.assertEqual(self.expected("117522"), {USDC_TOKEN: 26_015_997_422})

    def test_119408_hype_put_spread(self):
        self.assertEqual(self.expected("119408"), {USDC_TOKEN: 88_801_606_434})

    def test_expired_option_at_derives_settlement(self):
        s = self.mf["expiredSettlement"]
        feeds = {"spots": [], "expiries": [s]}
        expiry = s["forward"]["expiry"]
        long_ = {"asset": ETH, "subId": sub_id(expiry, 1800 * 10**8, True), "amount": 10**12}
        short = dict(long_, amount=-10**12)
        # 1819.511710943306838888 − 1800, at 12 decimals: a long rounds down, a short rounds up.
        self.assertEqual(p.option_value12(long_, feeds, expiry + 1), 19_511_710_943_306)
        self.assertEqual(p.option_value12(short, feeds, expiry + 1), -19_511_710_943_307)

    def test_short_exceeding_own_cash_refused(self):
        r = record_of(load("mark_119408.json"))
        r["collateral"] = []
        r["options"] = [o for o in r["options"] if o["amount"] < 0]
        with self.assertRaises(p.FeedError):
            p.expected_amounts([r], self.mf["subaccounts"]["119408"], self.mf["valuationTime"])

    def test_122119_usdc_borrow_comes_out_of_hype(self):
        # test_realBatch_hypeSplitCdp_matchesMarginWatch: the adapter books 91,641,218,458 (12 decimals) HYPE, 0 USDC.
        fx = load("hype_split_122119_cdp.json")
        got = p.expected_amounts([record_of(fx)], fx["subaccounts"]["122119"], fx["valuationTime"])
        self.assertEqual(got, {HYPE_TOKEN: 91_641_218_458 * 10**6})  # USDC comes to 0: omitted

    def test_borrow_beyond_collateral_refused(self):
        fx = load("hype_split_122119_cdp.json")
        r = record_of(fx)
        r["collateral"] = [(DERIVE_HYPE, 10**10, 0), (DERIVE_USDC, -3890496741630, 0)]
        with self.assertRaises(p.FeedError):
            p.expected_amounts([r], fx["subaccounts"]["122119"], fx["valuationTime"])

    def test_spot_needed_only_for_equity_records(self):
        held = {"id": 1, "collateral": [(DERIVE_HYPE, 10**12, 0)], "options": []}
        borrowing = dict(held, collateral=[(DERIVE_HYPE, 10**12, 0), (DERIVE_USDC, -10**12, 0)])
        self.assertEqual(p.spot_currencies([held]), set())
        self.assertEqual(p.spot_currencies([held, borrowing]), {"HYPE"})

    def cdp(self, extra=(), drop_hype=False):
        """hype_split 122119 (HYPE, a USDC borrow and an option) with `extra` collateral entries appended."""
        fx = load("hype_split_122119_cdp.json")
        r = record_of(fx)
        r["collateral"] = [c for c in r["collateral"] if not (drop_hype and c[0] == DERIVE_HYPE)] + list(extra)
        return r, fx["subaccounts"]["122119"], fx["valuationTime"]

    def test_spotless_collateral_booked_in_full_and_never_shrunk(self):
        r, feeds, now = self.cdp([(DERIVE_USDT, 5 * 10**12, 0)])
        self.assertEqual(p.spot_currencies([r]), {"HYPE"})  # USDT is not requested from the pricer
        # Same HYPE as without USDT (test_122119_usdc_borrow_comes_out_of_hype): the borrow comes out of HYPE only.
        self.assertEqual(p.expected_amounts([r], feeds, now),
                         {HYPE_TOKEN: 91_641_218_458 * 10**6, USDT_TOKEN: 5 * 10**6})

    def test_shortfall_covered_only_by_spotless_collateral_refused(self):
        r, feeds, now = self.cdp([(DERIVE_USDT, 10**18, 0)], drop_hype=True)
        with self.assertRaisesRegex(p.FeedError, "equity below 0"):
            p.expected_amounts([r], feeds, now)

    def test_spotless_debt_refused(self):
        r, feeds, now = self.cdp([(DERIVE_USDT, -10**12, 0)])
        with self.assertRaisesRegex(p.FeedError, "USDT debt has no spot feed"):
            p.spot_currencies([r])
        with self.assertRaisesRegex(p.FeedError, "USDT debt has no spot feed"):
            p.expected_amounts([r], feeds, now)

    def test_collateral_at_a_non_zero_sub_id_is_unmapped(self):
        held = {"id": 1, "options": [], "collateral": [(DERIVE_HYPE, 0, 5), (DERIVE_USDC, 10**12, 0)]}
        self.assertEqual(p.expected_amounts([held]), {USDC_TOKEN: 10**6})  # zero at subId 5: skipped, not listed
        held["collateral"][0] = (DERIVE_HYPE, 10**12, 5)
        with self.assertRaisesRegex(p.FeedError, r"unmapped asset .*\(subId 5\)"):
            p.expected_amounts([held])
        self.assertFalse(p.is_option_candidate({"perps": 0, "options": [{"asset": HYPE, "amount": 1}],
                                                "collateral": [(DERIVE_USDC, 10**12, 1)]}))

    def test_settlement_window_refuses_a_live_option_valuation(self):
        r = record_of(load("mark_119408.json"))
        feeds = self.mf["subaccounts"]["119408"]
        expiry = p.series(r["options"][0]["subId"])[0]
        edge = expiry - p.SETTLEMENT_WINDOW - p.MAX_FEED_AGE
        self.assertIsInstance(p.option_value12(r["options"][0], feeds, edge), int)
        with self.assertRaisesRegex(p.FeedError, "settlement window"):
            p.option_value12(r["options"][0], feeds, edge + 1)


def encode_varint(v):
    return bytes([v]) if v < 251 else b"\xfc" + v.to_bytes(4, "little")


class ParseRecordTest(unittest.TestCase):
    def test_collateral_sub_id_kept(self):
        sid = 77
        rec = (encode_varint(sid) + b"\x01" + encode_varint(sid) + b"\x00" + encode_varint(3) + b"\xaa" * 20
               + b"\x00"  # no perps
               + b"\x01" + bytes.fromhex(DERIVE_HYPE[2:]) + encode_varint(7) + encode_varint(10) + encode_varint(0)
               + b"\x00" + b"\x00" * 4)
        r = p.parse_record(rec, 0)
        self.assertEqual(r["collateral"], [(DERIVE_HYPE, 5, 7)])
        self.assertEqual(r["span"], [0, len(rec)])


class StubTree:
    def prove(self, i):
        return i


class ProofCapTest(unittest.TestCase):
    """prove_record against DeriveRecordReader.readRecord's caps, on record spans alone."""

    def prove(self, spans, k):
        recs = [{"id": i + 1, "span": s} for i, s in enumerate(spans)]
        return p.prove_record(StubTree(), recs, k)

    def test_next_head_framing_may_take_one_share_past_the_record(self):
        # The next head's 11 bytes end on the last byte of share 31: 32 shares.
        b1 = p.FIRST_DATA + 31 * p.CONT_DATA - 11
        self.assertEqual(self.prove([[0, b1], [b1, b1 + 40]], 0)["shares"], list(range(32)))
        # A record first in its section, filling 32 shares to the boundary: its head framing takes share 32.
        end = p.FIRST_DATA + 31 * p.CONT_DATA
        self.assertEqual(self.prove([[0, end], [end, end + 40]], 0)["shares"], list(range(33)))
        with self.assertRaisesRegex(p.ProofError, "subaccount 1: its record spans 33 shares, .* at most 32"):
            self.prove([[0, end + 1], [end + 1, end + 41]], 0)

    def test_own_record_cap_when_framed_by_the_previous(self):
        end = p.FIRST_DATA + 31 * p.CONT_DATA
        self.assertEqual(len(self.prove([[0, 100], [100, end]], 1)["shares"]), 32)
        with self.assertRaisesRegex(p.ProofError, "subaccount 2: its record spans 33 shares, .* at most 32"):
            self.prove([[0, 100], [100, end + 1]], 1)

    def test_proof_length_caps(self):
        # A record in share 0 only: at most one share after it.
        p.check_share_caps(1, 2, 0, 0, 100, False)
        with self.assertRaisesRegex(p.ProofError, "its proof has 3 shares, more than one past its record's last"):
            p.check_share_caps(1, 3, 0, 0, 100, False)
        # Past the shares before the record plus 33, refused before decoding, whatever the record's span.
        start = p.FIRST_DATA + p.CONT_DATA  # the record starts in share 2: 2 shares before it
        with self.assertRaisesRegex(p.ProofError, "its proof has 36 shares, the reader takes at most 35"):
            p.check_share_caps(1, 36, 0, start, start + 100, True)

    def test_previous_record_cap(self):
        for first in (0, 1):  # share 0 has the longer header
            start = p.data_start(first)
            ok = start + (p.FIRST_DATA if first == 0 else p.CONT_DATA) + 95 * p.CONT_DATA
            with self.subTest(first=first):
                proof = self.prove([[start, ok], [ok, ok + 30]], 1)
                self.assertEqual(proof["shares"][0], first)
                with self.assertRaisesRegex(p.ProofError, "subaccount 2: its previous record spans 97 shares"):
                    self.prove([[start, ok + 1], [ok + 1, ok + 31]], 1)

    def test_subaccount_ids(self):
        p.check_subaccount_ids(list(range(p.MAX_SUBACCOUNTS)))
        with self.assertRaisesRegex(p.ProofError, "9 subaccounts"):
            p.check_subaccount_ids(list(range(p.MAX_SUBACCOUNTS + 1)))
        with self.assertRaisesRegex(p.ProofError, r"\[5\] given more than once"):
            p.check_subaccount_ids([4, 5, 5])


class MathVectorTest(unittest.TestCase):
    """Against the 50-digit mpmath references that DeriveOptionMath.t.sol also uses."""

    def setUp(self):
        self.v = load("option_math_vectors.json")

    def test_norm_cdf(self):
        for x, want in self.v["cdf"]:
            self.assertAlmostEqual(p.norm_cdf(int(x) / 1e18), int(want) / 1e18, delta=1e-12, msg=x)

    def test_black76(self):
        for fwd, strike, vol, tau, rate, is_call, want in self.v["b76"]:
            got = p.black76(int(fwd) / 1e18, int(strike) / 1e18, int(vol) / 1e18, int(tau) / 1e18,
                            int(rate) / 1e18, is_call)
            self.assertAlmostEqual(got, int(want) / 1e18, delta=max(1e-12, 1e-12 * int(want) / 1e18),
                                   msg=(fwd, strike, vol, tau, rate, is_call))


class BuildFeedsTest(unittest.TestCase):
    """Selection and encoding of Derive's real signed-feed response (signed_feeds_hype.json, trimmed)."""

    LIVE, LIVE2, SETTLED, STALE = 1795248000, 1795334400, 1795161600, 1798704000

    def setUp(self):
        fx = load("signed_feeds_hype.json")
        self.signed, self.now = {"HYPE": fx["result"]}, fx["fetchedAt"]

    def opt(self, expiry, amount=10**12):
        return {"asset": HYPE, "subId": sub_id(expiry, 60 * 10**8, True), "amount": amount}

    def test_live_and_settled_options_take_exactly_their_items(self):
        f = p.build_feeds(self.signed, [self.opt(self.LIVE), self.opt(self.SETTLED)], self.now)
        self.assertEqual([s["currency"] for s in f["spots"]], ["HYPE"])
        self.assertEqual([e["forward"]["expiry"] for e in f["expiries"]], [self.SETTLED, self.LIVE])
        settled, live = f["expiries"]
        self.assertNotIn("rate", settled)
        self.assertNotIn("vol", settled)
        self.assertIn("rate", live)
        self.assertIn("vol", live)

    def test_numbers_are_exact_1e18_and_signatures_kept(self):
        f = p.build_feeds(self.signed, [self.opt(self.LIVE)], self.now)
        src = self.signed["HYPE"]
        spot = f["spots"][0]
        self.assertEqual(spot["price"], "60990852460271100000")  # "60.9908524602711"
        self.assertEqual(spot["signatures"], src["spot_data"]["HYPE"]["signatures"]["signatures"])
        fw, raw = f["expiries"][0]["forward"], src["fwd_data"]["HYPE"][str(self.LIVE)]
        self.assertEqual((fw["start"], fw["latest"]), (raw["spot_aggregate_start"], raw["spot_aggregate_latest"]))
        vol = f["expiries"][0]["vol"]
        self.assertEqual(vol["refTau"], str(int(p.Decimal(src["vol_data"]["HYPE"][str(self.LIVE)]["vol_data"]
                                                        ["SVI_refTau"]) * 10**18)))

    def test_no_spot_when_every_expiry_has_settled(self):
        f = p.build_feeds(self.signed, [self.opt(self.SETTLED)], self.now)
        self.assertEqual(f["spots"], [])

    def test_zero_amount_takes_no_items(self):
        f = p.build_feeds(self.signed, [self.opt(self.LIVE), self.opt(self.LIVE2, 0)], self.now)
        self.assertEqual([e["forward"]["expiry"] for e in f["expiries"]], [self.LIVE])

    def test_collateral_spot_without_options(self):
        f = p.build_feeds(self.signed, [], self.now, {"HYPE"})
        self.assertEqual([s["currency"] for s in f["spots"]], ["HYPE"])
        self.assertEqual(f["expiries"], [])

    def test_refusals(self):
        unsettled = {"HYPE": self.built_at(self.now - 1, False)}
        resigned = copy.deepcopy(self.signed)
        resigned["HYPE"]["spot_data"]["HYPE"]["signatures"]["signers"][0] = "0x" + "11" * 20
        incoherent = copy.deepcopy(self.signed)
        incoherent["HYPE"]["vol_data"]["HYPE"][str(self.LIVE)]["timestamp"] = (
            incoherent["HYPE"]["spot_data"]["HYPE"]["timestamp"] - p.MAX_FEED_SPREAD - 1)
        cases = {
            "expired without settlement item": (unsettled, [self.opt(self.SETTLED)], self.now),
            "Derive's stale forward for this expiry": (self.signed, [self.opt(self.STALE)], self.now),
            "items older than 5 minutes": (self.signed, [self.opt(self.LIVE)], self.now + p.MAX_FEED_AGE + 10),
            "unknown signer": (resigned, [self.opt(self.LIVE)], self.now),
            "live items more than 60 s apart": (incoherent, [self.opt(self.LIVE)], self.now),
            "unmapped option asset": (self.signed, [dict(self.opt(self.LIVE), asset="0x" + "22" * 20)], self.now),
        }
        for name, (signed, opts, now) in cases.items():
            with self.subTest(name), self.assertRaises(p.FeedError):
                p.build_feeds(signed, opts, now)

    def at_expiry(self, expiry):
        """The fixture with its LIVE items re-keyed to `expiry`."""
        signed = copy.deepcopy(self.signed)
        for kind in ("fwd_data", "rate_data", "vol_data"):
            items = signed["HYPE"][kind]["HYPE"]
            items[str(expiry)] = items[str(self.LIVE)]
        return signed

    def test_settlement_window(self):
        # The window plus MAX_FEED_AGE: the pricer judges it at the inclusion block, up to that much after the fetch.
        edge = self.now + p.SETTLEMENT_WINDOW + p.MAX_FEED_AGE
        f = p.build_feeds(self.at_expiry(edge), [self.opt(edge)], self.now)
        self.assertEqual([e["forward"]["expiry"] for e in f["expiries"]], [edge])
        with self.assertRaisesRegex(p.FeedError, "settlement window"):
            p.build_feeds(self.at_expiry(edge - 1), [self.opt(edge - 1)], self.now)

    def negative_rate(self):
        negative = copy.deepcopy(self.signed)
        negative["HYPE"]["rate_data"]["HYPE"][str(self.LIVE)]["rate"] = "-0.01"
        return negative

    def test_negative_rate_raises_a_shorts_liability(self):
        # A short takes the signed rate: the discount e^{|r|τ} > 1 raises its liability above the rate-0 one.
        short = self.opt(self.LIVE, -10**12)
        f = p.build_feeds(self.negative_rate(), [short], self.now)
        at_zero = copy.deepcopy(f)
        at_zero["expiries"][0]["rate"]["rate"] = "0"
        self.assertLess(p.option_value12(short, f, self.now), p.option_value12(short, at_zero, self.now))

    def test_negative_rate_on_a_long_only_expiry_priced_at_0(self):
        long_ = self.opt(self.LIVE)
        f = p.build_feeds(self.negative_rate(), [long_], self.now)
        self.assertEqual(f["expiries"][0]["rate"]["rate"], str(-10**16))
        at_zero = copy.deepcopy(f)
        at_zero["expiries"][0]["rate"]["rate"] = "0"
        self.assertEqual(p.option_value12(long_, f, self.now), p.option_value12(long_, at_zero, self.now))

    def stale(self, cur="HYPE"):
        return self.as_currency(cur, -(p.FEED_STALE_AGE + 1))

    def cache(self, signed):
        """(signed, arrived): the responses as cached 60 s before self.now. stale()'s items were then fresh on arrival
        against FEED_STALE_AGE, so they aged in the cache."""
        return signed, dict.fromkeys(signed, self.now - 60)

    def stuck(self, ts, arrived):
        """The error for HYPE's response that arrived at `arrived` with its item from `ts`."""
        return f"HYPE: Derive's feed is stuck: its item from {ts} was {arrived - ts} s old on arrival"

    def test_stale_cached_currency_fetched_again_once(self):
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.LIVE)]}
        for refetched in (self.signed["HYPE"], self.stale()):
            fetched, sleeps = [], []

            def run(refetched=refetched, fetched=fetched, sleeps=sleeps):
                def fetch(cur):
                    fetched.append(cur)
                    return refetched
                return p.value_fresh([rec], fetch, *self.cache({"HYPE": self.stale()}), clock=lambda: self.now,
                                     sleep=sleeps.append)
            with self.subTest(fresh=refetched is self.signed["HYPE"]):
                if refetched is self.signed["HYPE"]:
                    feeds, _, _ = run()
                    self.assertEqual(feeds["spots"][0]["timestamp"], refetched["spot_data"]["HYPE"]["timestamp"])
                else:
                    ts = self.now - self.oldest() - p.FEED_STALE_AGE - 1
                    with self.assertRaisesRegex(p.FeedError, self.stuck(ts, self.now)):
                        run()
                self.assertEqual(fetched, ["HYPE"])
                self.assertEqual(sleeps, [])

    def as_currency(self, cur, dt):
        """The fixture's response relabelled as `cur`'s, every item `dt` s later."""
        out = json.loads(json.dumps(self.signed["HYPE"]).replace('"HYPE"', f'"{cur}"'))
        for kind in ("spot_data", "fwd_data", "rate_data", "vol_data"):
            items = out[kind][cur]
            for item in [items] if kind == "spot_data" else items.values():
                item["timestamp"] += dt
                item["deadline"] += dt
        return out

    def oldest(self):
        """The age at self.now of the fixture's oldest LIVE item."""
        return self.now - min(self.signed["HYPE"][kind]["HYPE"][str(self.LIVE)]["timestamp"]
                              for kind in ("fwd_data", "rate_data", "vol_data"))

    def test_item_aged_by_a_slow_fetch_fetched_again_once(self):
        # ETH arrives fresh; HYPE's every fetch then outlasts MAX_FEED_AGE, so ETH's items are stale once both are in:
        # only ETH is fetched again, as fetching HYPE again would age it again. From an empty cache, and from a stale
        # one, where ETH aged during its refetch round and so is not reported as stuck.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [self.opt(self.LIVE), dict(self.opt(self.LIVE), asset=ETH)]}
        slow = p.MAX_FEED_AGE + 1
        stale = self.cache({"ETH": self.stale("ETH"), "HYPE": self.stale()})
        for name, cache in (("empty", ({}, {})), ("stale", stale)):
            t, fetched, sleeps = [self.now], [], []

            def fetch(cur, t=t, fetched=fetched):
                fetched.append(cur)
                if cur == "HYPE":
                    t[0] += slow
                return self.as_currency(cur, t[0] - self.now)
            with self.subTest(name):
                feeds, _, now = p.value_fresh([rec], fetch, *cache, clock=lambda t=t: t[0], sleep=sleeps.append)
                self.assertEqual(fetched, ["ETH", "HYPE", "ETH"])
                self.assertEqual(now, self.now + slow)
                self.assertEqual([s["timestamp"] for s in feeds["spots"]],
                                 [self.signed["HYPE"]["spot_data"]["HYPE"]["timestamp"] + slow] * 2)
                self.assertEqual(sleeps, [])

    def test_only_the_stale_currencies_fetched_again(self):
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.LIVE), asset=a) for a in (BTC, ETH, HYPE)]}
        cached = {"BTC": self.as_currency("BTC", 0), "ETH": self.stale("ETH"), "HYPE": self.stale()}
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return self.as_currency(cur, 0)
        feeds, _, _ = p.value_fresh([rec], fetch, *self.cache(cached), clock=lambda: self.now, sleep=sleeps.append)
        self.assertEqual(fetched, ["ETH", "HYPE"])
        self.assertEqual([s["currency"] for s in feeds["spots"]], ["BTC", "ETH", "HYPE"])
        self.assertEqual(sleeps, [])

    def test_near_stale_currency_fetched_again_after_the_stale_one(self):
        # HYPE's cached items are 1 s inside the stale threshold; fetching the stale ETH takes 2 s, so HYPE is stale
        # in the next round.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [self.opt(self.LIVE), dict(self.opt(self.LIVE), asset=ETH)]}
        cached = {"ETH": self.stale("ETH"),
                  "HYPE": self.as_currency("HYPE", self.oldest() - (p.FEED_STALE_AGE - 1))}
        t, fetched, sleeps = [self.now], [], []

        def fetch(cur):
            fetched.append(cur)
            t[0] += 2
            return self.as_currency(cur, t[0] - self.now)
        feeds, _, now = p.value_fresh([rec], fetch, *self.cache(cached), clock=lambda: t[0], sleep=sleeps.append)
        self.assertEqual(fetched, ["ETH", "HYPE"])
        self.assertEqual(now, self.now + 4)
        self.assertEqual([s["currency"] for s in feeds["spots"]], ["ETH", "HYPE"])
        self.assertEqual(sleeps, [])

    def test_cached_response_lacking_a_passed_expirys_settlement_item_fetched_again(self):
        # Valued 30 s after SETTLED from a response with fresh items, cached before, at or after the expiry but before
        # Derive published its settlement item: valued first, then fetched again after a pause.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [self.opt(self.LIVE), self.opt(self.SETTLED)]}
        now = self.SETTLED + 30
        fresh = self.as_currency("HYPE", now - self.now)
        fresh["fwd_data"]["HYPE"][str(self.SETTLED)]["timestamp"] = self.SETTLED
        for arrived in (self.SETTLED - 10, self.SETTLED, self.SETTLED + 5):
            fetched, sleeps = [], []

            def fetch(cur, fetched=fetched):
                fetched.append(cur)
                return fresh
            cached = self.as_currency("HYPE", arrived - self.now)
            with self.subTest(arrived=arrived - self.SETTLED):
                self.assertNotEqual(cached["fwd_data"]["HYPE"][str(self.SETTLED)]["timestamp"], self.SETTLED)
                feeds, _, _ = p.value_fresh([rec], fetch, {"HYPE": cached}, {"HYPE": arrived}, clock=lambda: now,
                                            sleep=sleeps.append)
                self.assertEqual(fetched, ["HYPE"])
                self.assertEqual(sleeps, [p.FEED_RETRY_PAUSE])
                self.assertEqual(feeds["expiries"][0]["forward"]["timestamp"], self.SETTLED)

    def test_expiry_passing_during_a_round_fetched_again(self):
        # ETH's option expires at SETTLED; valuing starts just outside its settlement window. ETH arrives before the
        # expiry, then HYPE's fetch outlasts the window: ETH's response lacks the settlement item, so ETH is fetched
        # again after a pause, and Derive has published the item by then.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.SETTLED), asset=ETH), self.opt(self.LIVE)]}
        slow = p.SETTLEMENT_WINDOW + p.MAX_FEED_AGE + 50
        t, fetched, sleeps = [self.SETTLED - p.SETTLEMENT_WINDOW - p.MAX_FEED_AGE], [], []

        def fetch(cur):
            fetched.append(cur)
            if cur == "HYPE":
                t[0] += slow
            out = self.as_currency(cur, t[0] - self.now)
            if t[0] >= self.SETTLED:
                out["fwd_data"][cur][str(self.SETTLED)]["timestamp"] = self.SETTLED
            return out
        feeds, _, now = p.value_fresh([rec], fetch, {}, {}, clock=lambda: t[0], sleep=sleeps.append)
        self.assertEqual(fetched, ["ETH", "HYPE", "ETH"])
        self.assertEqual(sleeps, [p.FEED_RETRY_PAUSE])
        self.assertEqual(now, self.SETTLED + 50)
        self.assertEqual((feeds["expiries"][0]["currency"], feeds["expiries"][0]["forward"]["timestamp"]),
                         ("ETH", self.SETTLED))

    def built_at(self, feed_time, settled, cur="HYPE"):
        """`cur`'s response with every item shifted so its live forward items are at `feed_time`; its SETTLED forward
        then set to the settlement item when `settled`, else to min(feed_time, SETTLED - 1)."""
        out = self.as_currency(cur, feed_time - self.signed["HYPE"]["fwd_data"]["HYPE"][str(self.LIVE)]["timestamp"])
        out["fwd_data"][cur][str(self.SETTLED)]["timestamp"] = (
            self.SETTLED if settled else min(feed_time, self.SETTLED - 1))
        return out

    def test_pre_expiry_feed_time_lacking_the_settlement_item_fetched_again(self):
        # Derive built the first response 2 s before SETTLED + `late`; it arrives then (latency, or a clock running
        # ahead), and the expiry second itself counts as passed. Its SETTLED forward is not the settlement item, or is
        # missing: the refetch brings it.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        for late in (0, 1):
            for missing in (False, True):
                t, fetched, sleeps = [self.SETTLED + late], [], []

                def fetch(cur, t=t, fetched=fetched, missing=missing):
                    fetched.append(cur)
                    out = self.built_at(t[0] - 2, len(fetched) > 1)
                    if missing and len(fetched) == 1:
                        del out["fwd_data"]["HYPE"][str(self.SETTLED)]
                    return out

                def sleep(s, t=t, sleeps=sleeps):
                    sleeps.append(s)
                    t[0] += s
                with self.subTest(late=late, missing=missing):
                    feeds, _, now = p.value_fresh([rec], fetch, {}, {}, clock=lambda t=t: t[0], sleep=sleep)
                    self.assertEqual(fetched, ["HYPE", "HYPE"])
                    self.assertEqual(sleeps, [p.FEED_RETRY_PAUSE])
                    self.assertEqual((now, feeds["expiries"][0]["forward"]["timestamp"]),
                                     (self.SETTLED + late + p.FEED_RETRY_PAUSE, self.SETTLED))

    def test_feed_time_within_the_grace_fetched_again(self):
        # Derive built every response 8 s or more after SETTLED, within SETTLEMENT_GRACE, before publishing the
        # settlement item: fetched again until it is published, or for FEED_ATTEMPTS fetches.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        for published in (True, False):
            t, fetched, sleeps = [self.SETTLED + 10], [], []

            def fetch(cur, t=t, fetched=fetched, published=published):
                fetched.append(cur)
                return self.built_at(t[0] - 2, published and len(fetched) > 1)

            def sleep(s, t=t, sleeps=sleeps):
                sleeps.append(s)
                t[0] += s

            def run(t=t, sleep=sleep, fetch=fetch):
                return p.value_fresh([rec], fetch, {}, {}, clock=lambda: t[0], sleep=sleep)
            with self.subTest(published=published):
                if published:
                    feeds, _, _ = run()
                    self.assertEqual(feeds["expiries"][0]["forward"]["timestamp"], self.SETTLED)
                else:
                    with self.assertRaisesRegex(p.FeedError, "has not published its settlement item"):
                        run()
                attempts = 2 if published else p.FEED_ATTEMPTS
                self.assertEqual(fetched, ["HYPE"] * attempts)
                self.assertEqual(sleeps, [p.FEED_RETRY_PAUSE] * (attempts - 1))

    def test_feed_time_past_the_grace_reported_at_once(self):
        # Derive built the response SETTLEMENT_GRACE s after SETTLED, without the settlement item. From an empty
        # cache: one fetch; from a cached response: none.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        built = self.built_at(self.SETTLED + p.SETTLEMENT_GRACE, False)
        for name, cache in (("empty", {}), ("cached", {"HYPE": built})):
            fetched, sleeps = [], []

            def fetch(cur, fetched=fetched):
                fetched.append(cur)
                return built
            with self.subTest(name):
                with self.assertRaisesRegex(p.FeedError, "has not published its settlement item"):
                    p.value_fresh([rec], fetch, dict(cache), dict.fromkeys(cache, self.SETTLED + p.SETTLEMENT_GRACE),
                                  clock=lambda: self.SETTLED + p.SETTLEMENT_GRACE + 2,
                                  sleep=sleeps.append)
                self.assertEqual(fetched, [] if cache else ["HYPE"])
                self.assertEqual(sleeps, [])

    def test_missing_forward_item_of_a_passed_expiry_raised_at_once(self):
        missing = copy.deepcopy(self.signed["HYPE"])
        del missing["fwd_data"]["HYPE"][str(self.SETTLED)]
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return missing
        with self.assertRaisesRegex(p.FeedError, "no signed forward item"):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: self.now, sleep=sleeps.append)
        self.assertEqual(fetched, ["HYPE"])
        self.assertEqual(sleeps, [])

    def test_response_lacking_a_currency_in_a_kind_refused(self):
        # A FeedError, which main and picking report; a KeyError would end the run.
        cases = [("fwd_data", self.LIVE, "no signed forward item"),
                 ("fwd_data", self.SETTLED, "no signed forward item"),
                 ("spot_data", self.LIVE, "no signed spot item"),
                 ("rate_data", self.LIVE, "no signed rate or vol item")]
        for kind, expiry, message in cases:
            response = copy.deepcopy(self.signed["HYPE"])
            del response[kind]["HYPE"]
            rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(expiry)]}
            with self.subTest(kind=kind, live=expiry == self.LIVE), self.assertRaisesRegex(p.FeedError, message):
                p.value_fresh([rec], lambda cur, response=response: response, {}, {}, clock=lambda: self.now,
                              sleep=lambda s: None)

    def test_stuck_feed_reported_at_once(self):
        # Derive's feed froze before SETTLED, or 10 s after it, without the settlement item: every response is more
        # than FEED_STALE_AGE old on arrival, so no refetch cures it.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        for feed_time, now in ((self.SETTLED - 1000, self.SETTLED + 10),
                               (self.SETTLED + 10, self.SETTLED + 10 + p.FEED_STALE_AGE + 1)):
            fetched, sleeps = [], []

            def fetch(cur, feed_time=feed_time, fetched=fetched):
                fetched.append(cur)
                return self.built_at(feed_time, False)
            with self.subTest(now=now - self.SETTLED):
                with self.assertRaisesRegex(p.FeedError, self.stuck(feed_time, now)):
                    p.value_fresh([rec], fetch, {}, {}, clock=lambda now=now: now, sleep=sleeps.append)
                self.assertEqual(fetched, ["HYPE"])
                self.assertEqual(sleeps, [])

    def test_stuck_response_holding_the_settlement_item_valued(self):
        # Settlement items are not live: a response that holds every one it needs is valued however old it was.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return self.built_at(self.SETTLED + 10, True)
        feeds, _, _ = p.value_fresh([rec], fetch, {}, {}, clock=lambda: self.SETTLED + 10 + p.FEED_STALE_AGE + 1,
                                    sleep=sleeps.append)
        self.assertEqual(feeds["expiries"][0]["forward"]["timestamp"], self.SETTLED)
        self.assertEqual(fetched, ["HYPE"])
        self.assertEqual(sleeps, [])

    def test_response_at_the_stale_age_on_arrival_fetched_again(self):
        # Derive built the response 10 s after SETTLED, without the settlement item. FEED_STALE_AGE s old on arrival,
        # it is not stuck: it is fetched again and the refetch brings the item.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        t, fetched, sleeps = [self.SETTLED + 10 + p.FEED_STALE_AGE], [], []

        def fetch(cur):
            fetched.append(cur)
            return self.built_at(self.SETTLED + 10, len(fetched) > 1)

        def sleep(s):
            sleeps.append(s)
            t[0] += s
        feeds, _, _ = p.value_fresh([rec], fetch, {}, {}, clock=lambda: t[0], sleep=sleep)
        self.assertEqual(feeds["expiries"][0]["forward"]["timestamp"], self.SETTLED)
        self.assertEqual((fetched, sleeps), (["HYPE"] * 2, [p.FEED_RETRY_PAUSE]))

    def test_fresh_spot_does_not_hide_a_frozen_forward_feed(self):
        # The spot keeps updating while the forward feed, which publishes the settlement item, froze MAX_FEED_AGE s
        # before SETTLED + 30. The record holds only SETTLED, so no live item is checked: the live forwards date the
        # feed, and Derive's feed is stuck, which no refetch cures.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        now = self.SETTLED + 30
        frozen = self.built_at(now - p.MAX_FEED_AGE, False)
        frozen["spot_data"]["HYPE"]["timestamp"] = now - 2
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return frozen
        with self.assertRaisesRegex(p.FeedError, self.stuck(now - p.MAX_FEED_AGE, now)):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: now, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["HYPE"], []))

    def test_feed_frozen_past_the_grace_reported_as_stuck(self):
        # Derive's feed froze SETTLEMENT_GRACE s or more after SETTLED, without the settlement item, and its response
        # is 740 s old on arrival: the feed is stuck, not slow to publish.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        for frozen in (self.SETTLED + p.SETTLEMENT_GRACE, self.SETTLED + 3600):
            fetched, sleeps = [], []

            def fetch(cur, frozen=frozen, fetched=fetched):
                fetched.append(cur)
                return self.built_at(frozen, False)
            with self.subTest(frozen=frozen - self.SETTLED):
                with self.assertRaisesRegex(p.FeedError, self.stuck(frozen, frozen + 740)):
                    p.value_fresh([rec], fetch, {}, {}, clock=lambda frozen=frozen: frozen + 740, sleep=sleeps.append)
                self.assertEqual((fetched, sleeps), (["HYPE"], []))

    def test_expired_only_record_takes_no_spot_item(self):
        # A record with only expired options takes no spot, so a response may lack it: settled, it values; unpublished
        # long after SETTLED, it is reported.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        for settled in (True, False):
            spotless = self.built_at(self.now - 1, settled)
            del spotless["spot_data"]["HYPE"]
            fetched = []

            def run(spotless=spotless, fetched=fetched):
                def fetch(cur):
                    fetched.append(cur)
                    return spotless
                return p.value_fresh([rec], fetch, {}, {}, clock=lambda: self.now, sleep=lambda s: None)
            with self.subTest(settled=settled):
                if settled:
                    feeds, _, _ = run()
                    self.assertEqual((feeds["spots"], feeds["expiries"][0]["forward"]["timestamp"]),
                                     ([], self.SETTLED))
                else:
                    with self.assertRaisesRegex(p.FeedError, "has not published its settlement item"):
                        run()
                self.assertEqual(fetched, ["HYPE"])

    def test_response_without_forward_items_dated_by_its_spot(self):
        # Derive's first response, built 2 s before SETTLED + 10, holds no forward item for HYPE: its spot dates it,
        # within the grace, so it is fetched again and the refetch brings the settlement item.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        t, fetched, sleeps = [self.SETTLED + 10], [], []

        def fetch(cur):
            fetched.append(cur)
            out = self.built_at(t[0] - 2, len(fetched) > 1)
            if len(fetched) == 1:
                del out["fwd_data"]["HYPE"]
            return out

        def sleep(s):
            sleeps.append(s)
            t[0] += s
        feeds, _, _ = p.value_fresh([rec], fetch, {}, {}, clock=lambda: t[0], sleep=sleep)
        self.assertEqual(feeds["expiries"][0]["forward"]["timestamp"], self.SETTLED)
        self.assertEqual((fetched, sleeps), (["HYPE"] * 2, [p.FEED_RETRY_PAUSE]))

    def test_passed_and_unsigned_forwards_do_not_date_the_feed(self):
        # The response's forward items are SETTLED's own, unpublished (SETTLED - 1), and a far expiry's that Derive
        # stopped signing days ago, as in the real fixture; its spot is fresh. Neither forward dates the feed, the spot
        # does, past the grace: the item is reported at once, and 300 s after SETTLED not as stuck.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        for now in (self.SETTLED + 100, self.SETTLED + 300):
            response = self.built_at(now - 2, False)
            fwd = response["fwd_data"]["HYPE"]
            del fwd[str(self.LIVE)], fwd[str(self.LIVE2)]
            fwd[str(self.STALE)] = self.signed["HYPE"]["fwd_data"]["HYPE"][str(self.STALE)]
            fetched, sleeps = [], []

            def fetch(cur, response=response, fetched=fetched):
                fetched.append(cur)
                return response
            with self.subTest(now=now - self.SETTLED):
                self.assertLess(fwd[str(self.STALE)]["deadline"], self.SETTLED - 86400)
                with self.assertRaisesRegex(p.FeedError, "has not published its settlement item"):
                    p.value_fresh([rec], fetch, {}, {}, clock=lambda now=now: now, sleep=sleeps.append)
                self.assertEqual((fetched, sleeps), (["HYPE"], []))

    def test_lagging_spot_does_not_date_the_feed(self):
        # The spot lags at SETTLED + 30, inside the grace, while the newest live forward is at SETTLED + 120, past it:
        # Derive built the response after the grace, so the unpublished item is reported at once.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.SETTLED)]}
        now = self.SETTLED + 121
        lagging = self.built_at(self.SETTLED + 120, False)
        lagging["spot_data"]["HYPE"]["timestamp"] = self.SETTLED + 30
        self.assertEqual(p._feed_time(lagging, "HYPE", now), self.SETTLED + 120)
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return lagging
        with self.assertRaisesRegex(p.FeedError, "has not published its settlement item"):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: now, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["HYPE"], []))

    def test_stuck_spot_reported_before_a_pending_settlement(self):
        # SETTLED's settlement item is not yet published, within the grace, and the spot was 400 s old on arrival:
        # the stuck spot, which no refetch cures, is reported at once.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [self.opt(self.LIVE), self.opt(self.SETTLED)]}
        now = self.SETTLED + 10
        response = self.built_at(now - 2, False)
        response["spot_data"]["HYPE"]["timestamp"] = now - 400
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return response
        with self.assertRaisesRegex(p.FeedError, self.stuck(now - 400, now)):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: now, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["HYPE"], []))

    def test_uncurable_error_not_delayed_by_a_pending_settlement(self):
        # ETH's SETTLED settlement item is not yet published, within the grace; HYPE's response lacks the spot its
        # live option needs, which no refetch cures: that is reported at once, with no pause.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.SETTLED), asset=ETH), self.opt(self.LIVE)]}
        now = self.SETTLED + 10
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            out = self.built_at(now - 2, False, cur)
            if cur == "HYPE":
                del out["spot_data"]["HYPE"]
            return out
        with self.assertRaisesRegex(p.FeedError, "HYPE: no signed spot item"):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: now, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["ETH", "HYPE"], []))

    def test_currency_past_the_grace_named_beside_one_within_it(self):
        # Both responses lack SETTLED's settlement item. ETH's, built 8 s after SETTLED, may still bring it; HYPE's,
        # built SETTLEMENT_GRACE s after, cannot: HYPE's item is reported at once, named as HYPE's.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.SETTLED), asset=ETH), self.opt(self.SETTLED)]}
        now = self.SETTLED + p.SETTLEMENT_GRACE + 2
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return self.built_at(self.SETTLED + (8 if cur == "ETH" else p.SETTLEMENT_GRACE), False, cur)
        with self.assertRaisesRegex(p.FeedError, f"^HYPE {self.SETTLED}: expired, and Derive has not published"):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: now, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["ETH", "HYPE"], []))

    def test_stuck_currency_reported_beside_one_past_the_grace(self):
        # Both responses lack SETTLED's settlement item. ETH's was built SETTLEMENT_GRACE s after SETTLED; HYPE's
        # 1000 s before, so it is stuck: every currency is checked for a stuck feed before an item is reported.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.SETTLED), asset=ETH), self.opt(self.SETTLED)]}
        now = self.SETTLED + p.SETTLEMENT_GRACE + 2
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return self.built_at(self.SETTLED + p.SETTLEMENT_GRACE if cur == "ETH" else self.SETTLED - 1000, False, cur)
        with self.assertRaisesRegex(p.FeedError, self.stuck(self.SETTLED - 1000, now)):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: now, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["ETH", "HYPE"], []))

    def test_unpublished_item_past_the_grace_reported_before_a_stale_refetch(self):
        # ETH's cached items aged past FEED_STALE_AGE, which a refetch cures; HYPE's cached response, built long after
        # SETTLED, lacks its settlement item, which no refetch brings: that is reported with no fetch.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.LIVE), asset=ETH), self.opt(self.SETTLED)]}
        signed = {"ETH": self.stale("ETH"), "HYPE": self.built_at(self.now - 3, False)}
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return self.as_currency(cur, 0)
        with self.assertRaisesRegex(p.FeedError, f"^HYPE {self.SETTLED}: expired, and Derive has not published"):
            p.value_fresh([rec], fetch, signed, {"ETH": self.now - 60, "HYPE": self.now - 2}, clock=lambda: self.now,
                          sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), ([], []))

    def test_stale_and_unpublished_currencies_fetched_again_in_one_round(self):
        # Valued 10 s after SETTLED from a cache: ETH's items aged past FEED_STALE_AGE, and HYPE's response, built 8 s
        # after SETTLED, lacks the settlement item. Both are fetched again in one round, after one pause.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.LIVE), asset=ETH), self.opt(self.SETTLED)]}
        signed = {"ETH": self.built_at(self.SETTLED - 240, True, "ETH"), "HYPE": self.built_at(self.SETTLED + 8, False)}
        arrived = {"ETH": self.SETTLED - 50, "HYPE": self.SETTLED + 9}
        t, log = [self.SETTLED + 10], []

        def fetch(cur):
            log.append(cur)
            return self.built_at(t[0] - 2, True, cur)

        def sleep(s):
            log.append(s)
            t[0] += s
        feeds, _, now = p.value_fresh([rec], fetch, signed, arrived, clock=lambda: t[0], sleep=sleep)
        self.assertEqual(log, [p.FEED_RETRY_PAUSE, "ETH", "HYPE"])
        self.assertEqual(now, self.SETTLED + 10 + p.FEED_RETRY_PAUSE)
        self.assertEqual([(e["currency"], e["forward"]["timestamp"]) for e in feeds["expiries"]],
                         [("ETH", now - 2), ("HYPE", self.SETTLED)])

    def test_unpublished_and_spread_currencies_fetched_again_in_one_round(self):
        # Valued 10 s after SETTLED: ETH's first response lacks its settlement item, within the grace, and HYPE's live
        # items are more than MAX_FEED_SPREAD apart. One round, after one pause, fetches both again.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.SETTLED), asset=ETH), self.opt(self.LIVE)]}
        t, fetched, sleeps = [self.SETTLED + 10], [], []

        def fetch(cur):
            first = cur not in fetched
            fetched.append(cur)
            out = self.built_at(t[0] - 2, not first, cur)
            if cur == "HYPE" and first:
                out["vol_data"]["HYPE"][str(self.LIVE)]["timestamp"] = (
                    out["spot_data"]["HYPE"]["timestamp"] - p.MAX_FEED_SPREAD - 1)
            return out

        def sleep(s):
            sleeps.append(s)
            t[0] += s
        feeds, _, _ = p.value_fresh([rec], fetch, {}, {}, clock=lambda: t[0], sleep=sleep)
        self.assertEqual((fetched, sleeps), (["ETH", "HYPE"] * 2, [p.FEED_RETRY_PAUSE]))
        self.assertEqual(feeds["expiries"][0]["forward"]["timestamp"], self.SETTLED)

    def test_expiry_past_the_grace_reported_beside_one_within_it(self):
        # HYPE's response, built 8 s after SETTLED, may still bring SETTLED's settlement item, but OLD expired a day
        # earlier and its forward item is gone: OLD is reported at once.
        old = self.SETTLED - 86400
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(old), self.opt(self.SETTLED)]}
        fetched, sleeps = [], []

        def fetch(cur):
            fetched.append(cur)
            return self.built_at(self.SETTLED + 8, False)
        with self.assertRaisesRegex(p.FeedError, f"^HYPE {old}: no signed forward item"):
            p.value_fresh([rec], fetch, {}, {}, clock=lambda: self.SETTLED + 10, sleep=sleeps.append)
        self.assertEqual((fetched, sleeps), (["HYPE"], []))

    def test_fresh_fetch_past_the_headroom_raised_at_once(self):
        # The pricer takes items up to MAX_FEED_AGE old at the inclusion block, up to FEED_HEADROOM s after valuing.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.LIVE)]}
        limit = p.FEED_STALE_AGE
        for age in (limit, limit + 1):
            fetched, sleeps = [], []

            def run(age=age, fetched=fetched, sleeps=sleeps):
                def fetch(cur):
                    fetched.append(cur)
                    return self.as_currency(cur, self.oldest() - age)
                return p.value_fresh([rec], fetch, {}, {}, clock=lambda: self.now, sleep=sleeps.append)
            with self.subTest(age=age):
                if age == limit:
                    run()
                else:
                    with self.assertRaisesRegex(p.FeedError, self.stuck(self.now - age, self.now)):
                        run()
                self.assertEqual(fetched, ["HYPE"])
                self.assertEqual(sleeps, [])

    def test_settlement_window_reported_without_a_fetch(self):
        # HYPE's option is inside the settlement window, which no fetch can cure: from a cache with ETH's items
        # stale, and from an empty one.
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)],
               "options": [dict(self.opt(self.LIVE), asset=ETH), self.opt(self.now + p.SETTLEMENT_WINDOW)]}
        for name, cache in (("stale", self.cache({"ETH": self.stale("ETH"), "HYPE": self.signed["HYPE"]})),
                            ("empty", ({}, {}))):
            fetched = []

            def fetch(cur, fetched=fetched):
                fetched.append(cur)
                return self.as_currency(cur, 0)
            with self.subTest(name):
                with self.assertRaisesRegex(p.FeedError, "value it after expiry"):
                    p.value_fresh([rec], fetch, *cache, clock=lambda: self.now)
                self.assertEqual(fetched, [])

    def test_incoherent_response_fetched_again(self):
        incoherent = copy.deepcopy(self.signed)
        incoherent["HYPE"]["vol_data"]["HYPE"][str(self.LIVE)]["timestamp"] = (
            incoherent["HYPE"]["spot_data"]["HYPE"]["timestamp"] - p.MAX_FEED_SPREAD - 1)
        rec = {"id": 1, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.LIVE)]}
        for responses, ok in (([incoherent, self.signed], True), ([incoherent] * p.FEED_ATTEMPTS, False)):
            fetched, sleeps = [], []

            def run(responses=responses, fetched=fetched, sleeps=sleeps):
                def fetch(cur):
                    fetched.append(cur)
                    return responses[len(fetched) - 1]["HYPE"]
                return p.value_fresh([rec], fetch, {}, {}, clock=lambda: self.now, sleep=sleeps.append)
            with self.subTest(ok=ok):
                if ok:
                    feeds, expected, now = run()
                    self.assertEqual(now, self.now)
                    self.assertEqual([e["forward"]["expiry"] for e in feeds["expiries"]], [self.LIVE])
                    self.assertIn(USDC_TOKEN, expected)
                else:
                    with self.assertRaises(p.FeedRetryError) as cm:
                        run()
                    self.assertEqual((cm.exception.stale, cm.exception.unpublished), ({}, {}))
                    self.assertTrue(cm.exception.spread.startswith(f"HYPE {self.LIVE}: items span"))
                self.assertEqual(len(fetched), len(responses))
                self.assertEqual(sleeps, [p.FEED_RETRY_PAUSE] * (len(responses) - 1))

    def test_pick_options_stops_at_its_deadline(self):
        recs = [{"id": i, "perps": 0, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(self.LIVE)]}
                for i in (1, 2)]
        t = [self.now]
        tried = []

        def feeds_for(rs):
            tried.append(rs[0]["id"])
            t[0] += p.MAX_FEED_AGE + 1  # the first candidate's fetches outlast the deadline
            raise p.FeedRetryError({}, {}, "incoherent", t[0])
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertIsNone(p.pick_option_record(recs, lambda k: True, feeds_for, clock=lambda: t[0]))
        self.assertEqual(tried, [1])

    def test_pick_options_reports_unpublished_candidates_from_the_cache(self):
        # Three candidates hold the expired SETTLED series, whose settlement item Derive had not published long after
        # the expiry; the fourth holds a live one. Picking shares one cache, as main does: one fetch serves them all.
        def rec(i, expiry):
            return {"id": i, "perps": 0, "collateral": [(DERIVE_USDC, 10**15, 0)], "options": [self.opt(expiry)]}
        recs = [rec(i, self.SETTLED) for i in (1, 2, 3)] + [rec(4, self.LIVE)]
        signed, arrived, fetched, sleeps = {}, {}, [], []

        def fetch(cur):
            fetched.append(cur)
            return self.built_at(self.now - 3, False)

        def feeds_for(rs):
            return p.value_fresh(rs, fetch, signed, arrived, clock=lambda: self.now, sleep=sleeps.append)
        with contextlib.redirect_stderr(io.StringIO()):
            picked = p.pick_option_record(recs, lambda k: True, feeds_for, clock=lambda: self.now)
        self.assertEqual(picked[0], 3)
        self.assertEqual(fetched, ["HYPE"])
        self.assertEqual(sleeps, [])


HANG = object()


class CurlTest(unittest.TestCase):
    """_curl against a loopback server, backoff pauses stubbed out."""

    def setUp(self):
        self.enterContext(mock.patch.dict(os.environ, {"no_proxy": "127.0.0.1", "NO_PROXY": "127.0.0.1"}))
        self.enterContext(mock.patch.object(p.time, "sleep"))

    def serve(self, answers, path="/"):
        """URL of a server answering each request with the next of `answers`: (status, JSON or raw bytes body[,
        headers]), or HANG (no answer until the test ends, then the connection closes)."""
        released = threading.Event()

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers["content-length"]))
                self.do_GET()

            def do_GET(self):
                answer = answers.pop(0)
                if answer is HANG:
                    released.wait(10)
                    return
                code, body, *headers = answer
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(code)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(data)))
                for name, value in (headers[0] if headers else {}).items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.addCleanup(released.set)
        return f"http://127.0.0.1:{server.server_port}{path}"

    OK = (200, {"jsonrpc": "2.0", "id": 1, "result": "0x10"})
    BUSY = (503, {"jsonrpc": "2.0", "id": 1, "error": {"code": -32000, "message": "busy"}})

    def test_retried_failure_leaves_only_the_successful_body(self):
        answers = [self.BUSY, self.OK]
        self.assertEqual(p.eth(self.serve(answers), "eth_blockNumber", []), "0x10")
        self.assertEqual(answers, [])

    def test_timeout_retried(self):
        answers = [HANG, self.OK]
        with mock.patch.object(p, "CURL_TIMEOUT", 1):
            self.assertEqual(p.eth(self.serve(answers), "eth_blockNumber", []), "0x10")
        self.assertEqual(answers, [])

    def test_request_timeout_retried(self):
        answers = [(408, {"jsonrpc": "2.0", "id": 1, "error": {"code": -32000, "message": "request timeout"}}),
                   self.OK]
        self.assertEqual(p.eth(self.serve(answers), "eth_blockNumber", []), "0x10")
        self.assertEqual(answers, [])

    def test_retry_after_seconds_honoured_up_to_the_cap(self):
        for retry_after in ("10", str(p.CURL_RETRY_AFTER_CAP)):
            with self.subTest(retry_after):
                answers = [(429, {"error": "rate limited"}, {"Retry-After": retry_after}), self.OK]
                p.time.sleep.reset_mock()
                self.assertEqual(p.eth(self.serve(answers), "eth_blockNumber", []), "0x10")
                p.time.sleep.assert_called_once_with(int(retry_after))

    def test_retry_after_above_the_cap_raised_at_once(self):
        wait = p.CURL_RETRY_AFTER_CAP + 1
        answers = [(429, {"error": "rate limited"}, {"Retry-After": str(wait)}), self.OK]
        with self.assertRaisesRegex(p.TransportError, f"^HTTP 429: retry after {wait} s$"):
            p.eth(self.serve(answers), "eth_blockNumber", [])
        self.assertEqual(answers, [self.OK])
        p.time.sleep.assert_not_called()

    # A Celestia node answers HTTP 500 for a height past its head, as for height 0 or a pruned or malformed one.
    NODE_BEHIND = (500, {"jsonrpc": "2.0", "id": -1, "error": {
        "code": -32603, "message": "Internal error",
        "data": "height 999999999 must be less than or equal to the current blockchain height 16584976"}})

    def test_celestia_block_retried_with_backoff(self):
        answers = [self.NODE_BEHIND, (200, {"jsonrpc": "2.0", "id": -1, "result": {"block": {"data": {}}}})]
        self.assertEqual(p.celestia_block(self.serve(answers, ""), 5), {"block": {"data": {}}})
        p.time.sleep.assert_called_once_with(p.CURL_BACKOFF)

    def test_backoff_doubles_between_tries(self):
        with self.assertRaisesRegex(p.TransportError, f"^HTTP 503: .* \\({p.CURL_ATTEMPTS} attempts\\)$"):
            p.eth(self.serve([self.BUSY] * p.CURL_ATTEMPTS), "eth_blockNumber", [])
        self.assertEqual([c.args for c in p.time.sleep.call_args_list],
                         [(p.CURL_BACKOFF << i,) for i in range(p.CURL_ATTEMPTS - 1)])

    def test_celestia_block_reports_the_node_error_without_the_url(self):
        answers = [self.NODE_BEHIND] * p.CURL_ATTEMPTS
        url = self.serve(answers, "")
        with self.assertRaisesRegex(p.TransportError, "^HTTP 500: .*current blockchain height 16584976") as cm:
            p.celestia_block(url, 999999999)
        self.assertNotIn(url, str(cm.exception))
        self.assertEqual(answers, [])

    def test_celestia_block_client_error_reported_at_once(self):
        error = {"code": -32602, "message": "invalid height"}
        answers = [(400, {"jsonrpc": "2.0", "id": -1, "error": error}), self.OK]
        with self.assertRaisesRegex(RuntimeError, "^celestia block 5: .*invalid height"):
            p.celestia_block(self.serve(answers, ""), 5)
        self.assertEqual(answers, [self.OK])
        p.time.sleep.assert_not_called()

    def test_answer_with_an_error_refused_even_with_a_result(self):
        # A non-conforming node: taking its empty log list would see nothing in flight.
        both = (200, {"jsonrpc": "2.0", "id": 1, "error": {"code": -32005, "message": "too many logs"}, "result": []})
        url, chain = self.serve([both] * 8), FakeChain()
        code, report = p.preflight_verdict(
            lambda m, prm: p.eth(url, m, prm) if m == "eth_getLogs" else chain(m, prm), SAFE, PreflightTest.BLOCK)
        self.assertEqual(code, 2)
        self.assertIn("too many logs", report["error"])
        null = (200, {"jsonrpc": "2.0", "id": 1, "error": None, "result": "0x10"})
        self.assertEqual(p.eth(self.serve([null]), "eth_blockNumber", []), "0x10")

    def test_client_error_not_retried_and_reports_provider_message(self):
        answers = [(400, {"jsonrpc": "2.0", "id": 1, "error": {"code": -32602, "message": "invalid block range"}}),
                   self.OK]
        with self.assertRaisesRegex(RuntimeError, "eth_getLogs: .*invalid block range"):
            p.eth(self.serve(answers), "eth_getLogs", [])
        self.assertEqual(answers, [self.OK])

    def test_failure_reported_without_the_url(self):
        key = "FAKEKEY0123456789"
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            closed = f"http://127.0.0.1:{s.getsockname()[1]}/v2/{key}"
        cases = {
            "HTTP 401": self.serve([(401, b"<html>Unauthorized</html>")], f"/v2/{key}"),
            "HTTP 503: {'code': -32000, 'message': 'busy'}": self.serve([self.BUSY] * p.CURL_ATTEMPTS, f"/v2/{key}"),
            "curl exit 7": closed,
        }
        for want, url in cases.items():
            with self.subTest(want):
                code, report = p.preflight_verdict(lambda m, prm, url=url: p.eth(url, m, prm), SAFE)
                self.assertEqual(code, 2)
                self.assertIn(want, report["error"])
                self.assertNotIn(key, report["error"])


SAFE = "0x8c79753aad88183f5747c91684d6c0cbfcb27476"
OTHER = "0x00000000000000000000000000000000000000bb"
ZERO = "0x" + "00" * 20
CONSUMED = 100


def word(x):
    return f"{x:064x}"


def aword(a):
    return a[2:].lower().rjust(64, "0")


class FakeChain:
    """eth_call and eth_getLogs as a node answers them: logs filtered by address, topics and block range."""

    def __init__(self):
        self.logs, self.calls, self.ranges = [], {}, []
        self.calls[(p.VAPP.lower(), p.SEL_CONSUMED_PUBLIC)] = word(CONSUMED)
        for sel, t in zip(p.SEL_ACTION_TYPES, (1, 2, 3)):
            self.calls[(p.ACTION_MANAGER.lower(), sel)] = word(t)

    def __call__(self, method, params):
        if method == "eth_call":
            to, data = params[0]["to"].lower(), params[0]["data"]
            return "0x" + self.calls.get((to, data), word(0) * 5)
        if method != "eth_getLogs":
            raise AssertionError(method)
        f = params[0]
        lo, hi = int(f["fromBlock"], 16), int(f["toBlock"], 16)
        self.ranges.append((f["address"].lower(), lo, hi))
        return [lg for lg in self.logs
                if lg["address"] == f["address"].lower() and lo <= lg["block"] <= hi
                and all(want is None or want == got for want, got in zip(f["topics"], lg["topics"]))]

    def log(self, address, topics, data, block):
        self.logs.append({"address": address.lower(), "topics": topics, "data": "0x" + data, "block": block,
                          "transactionHash": "0x" + word(len(self.logs))})

    def action(self, action_id, sender, action_type, block=p.ACTION_MANAGER_FROM_BLOCK + 5):
        self.log(p.ACTION_MANAGER, [p.TOPIC_PUBLIC_ACTION, "0x" + word(action_id), "0x" + aword(sender),
                                    "0x" + word(action_type)], "", block)

    def enqueued(self, wid, recipient, bucket, index, remaining):
        """A WithdrawalEnqueued log; the entry stays in `bucket` with `remaining` left (0: paid and deleted)."""
        self.log(p.OUTBOX, [p.TOPIC_ENQUEUED, "0x" + word(wid), "0x" + aword(DERIVE_USDC), "0x" + aword(recipient)],
                 word(remaining) + aword(bucket[0]) + aword(bucket[1]) + word(index), p.OUTBOX_FROM_BLOCK + 9)
        if remaining:
            entry = word(wid) + aword(DERIVE_USDC) + word(7) + aword(recipient) + word(remaining)
            key = p.SEL_QUEUE_ENTRY + aword(bucket[0]) + aword(bucket[1]) + word(index)
            self.calls[(p.OUTBOX.lower(), key)] = entry

    def deferred(self, did, recipient, unpaid):
        self.log(p.OUTBOX, [p.TOPIC_DEFERRED, "0x" + word(did), "0x" + word(0xabc + did), "0x" + aword(DERIVE_USDC)],
                 word(7) + aword(recipient) + word(5 * 10**6), p.OUTBOX_FROM_BLOCK + 11)
        if unpaid:
            self.calls[(p.OUTBOX.lower(), p.SEL_DEFERRED + word(did))] = word(0xc0ffee)


class PreflightTest(unittest.TestCase):
    BLOCK = p.OUTBOX_FROM_BLOCK + 25_000

    def setUp(self):
        self.chain = FakeChain()

    def verdict(self, chunk=p.LOG_CHUNK):
        return p.preflight_verdict(self.chain, SAFE, self.BLOCK, chunk)

    def test_nothing_in_flight(self):
        self.chain.action(CONSUMED - 1, SAFE, 1)          # its deposit, already applied by a batch
        self.chain.enqueued(1, SAFE, (ZERO, ZERO), 3, 0)  # queued once, since paid
        self.chain.deferred(0, SAFE, unpaid=False)        # deferred once, since paid
        code, report = self.verdict()
        self.assertEqual((code, report["reasons"]), (0, []))

    def test_action_at_the_consumed_index_is_pending(self):
        self.chain.action(CONSUMED, SAFE, 1)
        code, report = self.verdict()
        self.assertEqual(code, 1)
        self.assertEqual([a["actionId"] for a in report["pendingActions"]], [CONSUMED])

    def test_every_tracked_action_type_is_pending_and_others_are_not(self):
        for i, t in enumerate((1, 2, 3, 7)):  # deposit, deposit to new subaccount, withdrawal request; 7 untracked
            self.chain.action(CONSUMED + i, SAFE, t)
        self.chain.action(CONSUMED + 9, OTHER, 1)  # someone else's deposit
        _, report = self.verdict()
        self.assertEqual([a["actionType"] for a in report["pendingActions"]], [1, 2, 3])

    def test_queued_withdrawal_read_in_the_bucket_it_was_enqueued_in(self):
        # Enqueued in the global bucket; the Safe's current bucketKey may point elsewhere, so it is never consulted.
        self.chain.enqueued(2, SAFE, (ZERO, ZERO), 41, 1_000_000)
        self.chain.enqueued(3, OTHER, (ZERO, ZERO), 42, 9_000_000)
        code, report = self.verdict()
        self.assertEqual(code, 1)
        self.assertEqual([(q["queueIndex"], q["remaining"]) for q in report["queued"]], [(41, 1_000_000)])

    def test_unpaid_deferred_withdrawal_of_the_safe_only(self):
        self.chain.deferred(0, SAFE, unpaid=True)
        self.chain.deferred(1, OTHER, unpaid=True)
        self.chain.deferred(2, SAFE, unpaid=False)
        code, report = self.verdict()
        self.assertEqual(code, 1)
        self.assertEqual([d["deferredId"] for d in report["deferred"]], [0])

    def test_logs_scanned_once_from_deployment_to_the_pinned_block(self):
        self.chain.deferred(0, SAFE, unpaid=True)
        self.chain.logs[-1]["block"] = self.BLOCK  # on the last block of the last chunk
        self.chain.action(CONSUMED, SAFE, 1, block=p.ACTION_MANAGER_FROM_BLOCK)  # on the first block
        _, report = self.verdict(chunk=7_000)
        self.assertEqual((len(report["pendingActions"]), len(report["deferred"])), (1, 1))
        for address, start in ((p.ACTION_MANAGER.lower(), p.ACTION_MANAGER_FROM_BLOCK),
                               (p.OUTBOX.lower(), p.OUTBOX_FROM_BLOCK)):
            spans = sorted({(lo, hi) for a, lo, hi in self.chain.ranges if a == address})
            self.assertEqual(spans[0][0], start)
            self.assertEqual(spans[-1][1], self.BLOCK)
            self.assertTrue(all(b[0] == a[1] + 1 for a, b in zip(spans, spans[1:])), spans)  # no gap, no overlap

    def test_since_starts_the_scans_after_the_previous_settlement(self):
        since = p.OUTBOX_FROM_BLOCK + 10
        self.chain.action(CONSUMED, SAFE, 1, block=since)       # at the pin: consumed by the precondition
        self.chain.action(CONSUMED + 1, SAFE, 1, block=since + 1)
        self.chain.enqueued(2, SAFE, (ZERO, ZERO), 41, 1_000)    # block since - 1
        self.chain.deferred(0, SAFE, unpaid=True)                # block since + 1
        code, report = p.preflight_verdict(self.chain, SAFE, self.BLOCK, p.LOG_CHUNK, since_eth=since)
        self.assertEqual(code, 1)
        self.assertEqual(([a["actionId"] for a in report["pendingActions"]], report["queued"],
                          [d["deferredId"] for d in report["deferred"]]), ([CONSUMED + 1], [], [0]))
        self.assertEqual({lo for _, lo, _ in self.chain.ranges}, {since + 1})
        self.assertEqual(p.preflight_verdict(self.chain, SAFE, self.BLOCK, since_eth=self.BLOCK + 1)[0], 2)

    def test_read_failure_is_exit_2(self):
        def failing(method, params):
            if method == "eth_getLogs":
                raise RuntimeError("eth_getLogs: archive requests require a personal token")
            return self.chain(method, params)
        code, report = p.preflight_verdict(failing, SAFE, self.BLOCK)
        self.assertEqual(code, 2)
        self.assertFalse(report["ok"])


E18 = 10**18


class SimChain:
    """One chain's state over its blocks, answering the RPC calls the preflight makes, at any pinned block."""

    def __init__(self, head):
        self.head, self.logs, self.deltas, self.consumed, self.entries = head, [], {}, [(0, 0)], {}

    def mine(self):
        self.head += 1
        return self.head

    def credit(self, token, delta, block):  # token None: native coin
        self.deltas.setdefault(token, []).append((block, delta))

    def balance(self, token, pin):
        return sum(d for b, d in self.deltas.get(token, []) if b <= pin)

    def log(self, address, topics, data, block):
        self.logs.append({"address": address.lower(), "topics": topics, "data": "0x" + data, "block": block,
                          "blockNumber": hex(block), "transactionHash": "0x" + word(len(self.logs))})

    def __call__(self, method, params):
        if method == "eth_blockNumber":
            return hex(self.head)
        if method == "eth_getBalance":
            return hex(self.balance(None, int(params[1], 16)))
        if method == "eth_getLogs":
            f = params[0]
            lo, hi = int(f["fromBlock"], 16), int(f["toBlock"], 16)
            return [lg for lg in self.logs if lg["address"] == f["address"].lower() and lo <= lg["block"] <= hi
                    and all(w is None or w == got for w, got in zip(f["topics"], lg["topics"]))]
        if method != "eth_call":
            raise AssertionError(method)
        to, data, pin = params[0]["to"].lower(), params[0]["data"], int(params[1], 16)
        if (to, data) == (p.VAPP.lower(), p.SEL_CONSUMED_PUBLIC):
            return "0x" + word(max((b, v) for b, v in self.consumed if b <= pin)[1])
        if to == p.ACTION_MANAGER.lower() and data in p.SEL_ACTION_TYPES:
            return "0x" + word(p.SEL_ACTION_TYPES.index(data) + 1)
        if data.startswith(p.SEL_BALANCE_OF):
            return "0x" + word(self.balance(to, pin))
        if data.startswith(p.SEL_QUEUE_ENTRY):
            opened, closed, entry = self.entries.get(data[10:], (None, None, None))
            live = opened is not None and opened <= pin and (closed is None or pin < closed)
            return "0x" + (entry if live else word(0) * 5)
        return "0x" + word(0)  # deferredWithdrawals: none in these flows


class World:
    """The fund across HyperEVM, Ethereum and Derive. `total` is the truth: it moves only on subscribe and redeem
    (and on a payout); every other step moves value between places, some of them invisible to a balance read."""

    EID = {p.ETHEREUM: 30101, p.HYPEREVM: 30367}

    def __init__(self):
        self.chain = {p.ETHEREUM: SimChain(p.OUTBOX_FROM_BLOCK + 1_000), p.HYPEREVM: SimChain(51_000_000)}
        self.since = {c: ch.head for c, ch in self.chain.items()}
        self.total, self.derive, self.next_action, self.guids = 0, [(0, 0)], 0, 0
        self.flight, self.deposits, self.withdrawals, self.queue = {}, [], [], []

    @property
    def eth(self):
        return self.chain[p.ETHEREUM]

    @property
    def hyp(self):
        return self.chain[p.HYPEREVM]

    def _token(self, c):
        return None if c == p.HYPEREVM else p.OFT[p.ETHEREUM].lower()

    def _action(self, action_type):
        b = self.eth.mine()
        self.eth.log(p.ACTION_MANAGER, [p.TOPIC_PUBLIC_ACTION, "0x" + word(self.next_action), "0x" + aword(SAFE),
                                        "0x" + word(action_type)], "", b)
        self.next_action += 1
        return b

    def subscribe(self, amount):
        self.hyp.credit(None, amount, self.hyp.mine())
        self.total += amount

    def redeem(self, amount):
        self.hyp.credit(None, -amount, self.hyp.mine())
        self.total -= amount

    def wrap(self, amount):
        """Native HYPE -> WHYPE on HyperEVM: the fund holds both."""
        b = self.hyp.mine()
        self.hyp.credit(None, -amount, b)
        self.hyp.credit(p.WHYPE.lower(), amount, b)

    def send(self, src, amount, recipient=SAFE, dst_eid=None):
        """LayerZero send from the Safe on `src` to the other chain (or to `dst_eid`); tokens leave at once."""
        b = self.chain[src].mine()
        self.chain[src].credit(self._token(src), -amount, b)
        self.guids += 1
        guid = "0x" + word(0xbeef00 + self.guids)
        dst = p.ETHEREUM if src == p.HYPEREVM else p.HYPEREVM
        self.chain[src].log(p.OFT[src], [p.TOPIC_OFT_SENT, guid, "0x" + aword(SAFE)],
                            word(dst_eid or self.EID[dst]) + word(amount) + word(amount), b)
        self.flight[guid] = (src, dst, amount, recipient)
        if recipient != SAFE:
            self.total -= amount  # a redemption paid out cross-chain leaves the fund when sent
        return guid

    def deliver(self, guid, upper=False):
        src, dst, amount, recipient = self.flight.pop(guid)
        b = self.chain[dst].mine()
        if recipient == SAFE:
            self.chain[dst].credit(self._token(dst), amount, b)
        topic = "0x" + guid[2:].upper() if upper else guid  # nodes return hex in either case
        self.chain[dst].log(p.OFT[dst], [p.TOPIC_OFT_RECEIVED, topic, "0x" + aword(recipient)],
                            word(self.EID[src]) + word(amount), b)

    def inflow(self, dst, amount):
        """Someone else bridges HYPE to the Safe: counted on arrival only."""
        b = self.chain[dst].mine()
        self.chain[dst].credit(self._token(dst), amount, b)
        self.chain[dst].log(p.OFT[dst], [p.TOPIC_OFT_RECEIVED, "0x" + word(0xd00d00 + b), "0x" + aword(SAFE)],
                            word(30184) + word(amount), b)
        self.total += amount

    def noise(self):
        """Other users' transfers on the same OFTs, in both directions: never the Safe's."""
        for c in self.chain:
            b = self.chain[c].mine()
            self.chain[c].log(p.OFT[c], [p.TOPIC_OFT_SENT, "0x" + word(0xaaa000 + b), "0x" + aword(OTHER)],
                              word(30101) + word(9 * E18) + word(9 * E18), b)
            self.chain[c].log(p.OFT[c], [p.TOPIC_OFT_RECEIVED, "0x" + word(0xbbb000 + b), "0x" + aword(OTHER)],
                              word(30367) + word(9 * E18), b)

    def settled(self):
        """Record a settlement at the current heads: the next check scans from here."""
        self.since = {c: ch.head for c, ch in self.chain.items()}

    def deposit(self, amount):
        self.eth.credit(self._token(p.ETHEREUM), -amount, self._action(1))
        self.deposits.append(amount)

    def request_withdrawal(self, amount, throttled=False):
        self._action(3)
        self.withdrawals.append((amount, throttled))

    def batch(self):
        """Applies every queued action; pays withdrawals in the same transaction unless the outbox throttles them."""
        b = self.eth.mine()
        self.eth.consumed.append((b, self.next_action))
        balance = self.derive[-1][1] + sum(self.deposits) - sum(a for a, _ in self.withdrawals)
        self.derive.append((b, balance))
        for amount, throttled in self.withdrawals:
            if not throttled:
                self.eth.credit(self._token(p.ETHEREUM), amount, b)
                continue
            index = len(self.queue)
            wid = word(0xfeed00 + index)
            key = ZERO[2:].rjust(64, "0") * 2 + word(index)
            self.eth.entries[key] = (b, None, wid + aword(DERIVE_USDC) + word(7) + aword(SAFE) + word(amount))
            self.eth.log(p.OUTBOX, [p.TOPIC_ENQUEUED, "0x" + wid, "0x" + aword(DERIVE_USDC), "0x" + aword(SAFE)],
                         word(amount) + aword(ZERO) + aword(ZERO) + word(index), b)
            self.queue.append((key, amount))
        self.deposits, self.withdrawals = [], []

    def process_queue(self):
        b = self.eth.mine()
        for key, amount in self.queue:
            opened, _, entry = self.eth.entries[key]
            self.eth.entries[key] = (opened, b, entry)
            self.eth.credit(self._token(p.ETHEREUM), amount, b)
        self.queue = []

    def settle(self, pin_eth=None, pin_hyp=None):
        """(exit code, report, counted): `counted` is what the operator would add up at these pins, the chains'
        holdings plus the Derive leg the attested adapter reports from the newest batch at the Ethereum pin."""
        pe, ph = pin_eth or self.eth.head, pin_hyp or self.hyp.head
        code, report = p.preflight_verdict(self.eth, SAFE, pe, p.LOG_CHUNK, {
            "rpc": self.hyp, "pin": ph, "since": self.since[p.HYPEREVM], "chunk": p.HYPEREVM_LOG_CHUNK},
            self.since[p.ETHEREUM])
        if code == 2:
            return code, report, None
        derive_leg = max((b, v) for b, v in self.derive if b <= pe)[1]
        return code, report, report["bridge"]["holdings"]["outsideDerive"] + derive_leg


class LifecycleSimulationTest(unittest.TestCase):
    """One subscription's round trip: HyperEVM -> LayerZero -> Ethereum -> Derive and back. Whenever the check
    settles, what the operator counts equals the fund's true total; whenever value is invisible, it skips."""

    def assertSettles(self, w):
        code, report, counted = w.settle()
        self.assertEqual(code, 0, report.get("reasons") or report.get("error"))
        self.assertEqual(counted, w.total)

    def assertSkips(self, w, reason):
        code, report, _ = w.settle()
        self.assertEqual(code, 1, report.get("error"))
        self.assertTrue(any(reason in r for r in report["reasons"]), report["reasons"])

    def test_round_trip(self):
        w = World()
        self.assertSettles(w)
        w.subscribe(10 * E18)
        self.assertSettles(w)

        g = w.send(p.HYPEREVM, 6 * E18)                  # subscription capital to Ethereum
        self.assertSkips(w, "in flight")
        w.deliver(g)
        self.assertSettles(w)

        w.deposit(6 * E18)                               # into Derive
        self.assertSkips(w, "not yet applied by a batch")
        w.batch()
        self.assertSettles(w)

        w.request_withdrawal(2 * E18)                    # paid inside the batch
        self.assertSkips(w, "not yet applied by a batch")
        w.batch()
        self.assertSettles(w)

        w.request_withdrawal(1 * E18, throttled=True)    # parked in the outbox queue
        w.batch()
        self.assertSkips(w, "queued in the outbox")
        w.process_queue()
        self.assertSettles(w)

        g = w.send(p.ETHEREUM, 3 * E18)                  # back to HyperEVM for redemptions
        self.assertSkips(w, "in flight")
        w.deliver(g)
        self.assertSettles(w)
        w.redeem(3 * E18)
        self.assertSettles(w)
        self.assertEqual(w.total, 7 * E18)

    def test_pins_straddling_a_transfer_count_it_twice_and_are_refused(self):
        w = World()
        w.subscribe(5 * E18)
        stale_hyp = w.hyp.head                          # HyperEVM read before the send
        w.deliver(w.send(p.HYPEREVM, 5 * E18))          # Ethereum read after the arrival
        code, report, counted = w.settle(pin_hyp=stale_hyp)
        self.assertEqual(counted, 10 * E18)             # the danger: twice the fund
        self.assertEqual(code, 1)
        self.assertEqual([t["verdict"] for t in report["bridge"]["transfers"]], ["double count"])

    def test_pins_straddling_the_other_way_miss_it_and_are_refused(self):
        w = World()
        w.subscribe(5 * E18)
        stale_eth = w.eth.head                          # Ethereum read before the arrival
        w.deliver(w.send(p.HYPEREVM, 5 * E18))          # HyperEVM read after the send
        code, report, counted = w.settle(pin_eth=stale_eth)
        self.assertEqual(counted, 0)
        self.assertEqual(code, 1)
        self.assertEqual([t["verdict"] for t in report["bridge"]["transfers"]], ["in flight"])

    def test_cross_chain_payout_leaves_the_fund_on_send(self):
        w = World()
        w.subscribe(5 * E18)
        w.deliver(w.send(p.HYPEREVM, 2 * E18))
        before_payout = w.eth.head
        g = w.send(p.ETHEREUM, 2 * E18, recipient=OTHER)  # a redeemer paid on HyperEVM straight from Ethereum
        self.assertSkips(w, "in flight")                  # recipient unknown until delivered: conservative
        w.deliver(g)
        self.assertSettles(w)
        self.assertEqual(w.total, 3 * E18)
        # Ethereum read before the payout left, HyperEVM after it landed with the redeemer: still the fund's at the
        # Ethereum pin and never the fund's on HyperEVM, so counted once, not a double count.
        code, report, counted = w.settle(pin_eth=before_payout)
        self.assertEqual((code, counted), (0, 5 * E18), report["reasons"])
        self.assertEqual(sorted(t["verdict"] for t in report["bridge"]["transfers"]), ["ok", "payout"])


class BridgeEdgeTest(unittest.TestCase):
    """The cases a round trip does not reach: other users' traffic, inflows, WHYPE, the scan bound, guid case,
    unsupported destinations, broken reads and the CLI flags."""

    def transfers(self, report):
        return [(t["verdict"], t["amount"]) for t in report["bridge"]["transfers"]]

    def test_other_users_traffic_is_ignored_and_amounts_are_read(self):
        w = World()
        w.subscribe(5 * E18)
        w.noise()
        g = w.send(p.HYPEREVM, 2 * E18)
        w.noise()  # other users' receipts on Ethereum must not pass for this transfer's
        code, report, _ = w.settle()
        self.assertEqual((code, self.transfers(report)), (1, [("in flight", 2 * E18)]))
        w.deliver(g, upper=True)  # the receipt's guid in upper case
        w.noise()
        code, report, counted = w.settle()
        self.assertEqual((code, counted), (0, 5 * E18), report["reasons"])
        self.assertEqual(self.transfers(report), [("ok", 2 * E18)])

    def test_inflow_counted_on_arrival(self):
        w = World()
        w.inflow(p.ETHEREUM, 3 * E18)
        code, report, counted = w.settle()
        self.assertEqual((code, counted), (0, 3 * E18), report["reasons"])
        self.assertEqual(self.transfers(report), [("inflow", 3 * E18)])

    def test_whype_counts_as_hype_at_the_pin(self):
        w = World()
        w.subscribe(5 * E18)
        w.wrap(2 * E18)
        pin = w.hyp.head
        w.wrap(1 * E18)
        code, report, counted = w.settle(pin_hyp=pin)
        self.assertEqual((code, counted), (0, 5 * E18), report["reasons"])
        self.assertEqual(report["bridge"]["holdings"]["hyperevmWhype"], 2 * E18)

    def test_scan_starts_after_the_previous_settlement(self):
        w = World()
        w.subscribe(5 * E18)
        w.deliver(w.send(p.HYPEREVM, 2 * E18))
        w.settled()
        w.deliver(w.send(p.ETHEREUM, 1 * E18))
        code, report, counted = w.settle()
        self.assertEqual((code, counted), (0, 5 * E18), report["reasons"])
        self.assertEqual(self.transfers(report), [("ok", 1 * E18)])  # the settled 2 HYPE is not re-read

    def test_send_to_an_unsupported_chain_is_refused(self):
        w = World()
        w.subscribe(5 * E18)
        w.send(p.HYPEREVM, 1 * E18, dst_eid=30184)  # Base: not a chain the fund reads
        code, report, _ = w.settle()
        self.assertEqual(code, 1)
        self.assertEqual(self.transfers(report), [("unknown destination", 1 * E18)])

    def test_hyperevm_pin_read_before_the_ethereum_scans(self):
        w = World()
        w.eth.mine()  # a block after the previous settlement for the Ethereum scans to read
        calls = []

        def recording(name, rpc):
            def call(method, params):
                calls.append((name, method))
                return rpc(method, params)
            return call
        code, report = p.preflight_verdict(recording("eth", w.eth), SAFE, None, p.LOG_CHUNK, {
            "rpc": recording("hyp", w.hyp), "pin": None, "since": w.since[p.HYPEREVM], "chunk": 1_000},
            w.since[p.ETHEREUM])
        self.assertEqual(code, 0, report)
        self.assertLess(calls.index(("hyp", "eth_blockNumber")), calls.index(("eth", "eth_getLogs")))

    def test_bad_bounds_and_broken_reads_are_exit_2(self):
        w = World()
        w.subscribe(5 * E18)
        w.since = {p.ETHEREUM: w.hyp.head, p.HYPEREVM: w.eth.head}  # swapped: Ethereum's bound above its head
        self.assertEqual(w.settle()[0], 2)
        w.since = {c: ch.head for c, ch in w.chain.items()}
        self.assertEqual(w.settle(pin_hyp=w.hyp.head - 1)[0], 2)  # pin before since
        for broken in ("raise", "null"):
            w2 = World()
            hyp = w2.hyp

            def flaky(method, params, hyp=hyp, broken=broken):
                if method == "eth_getLogs":
                    if broken == "raise":
                        raise RuntimeError("eth_getLogs: query timeout")
                    return None
                return hyp(method, params)
            code, report = p.preflight_verdict(w2.eth, SAFE, w2.eth.head, p.LOG_CHUNK, {
                "rpc": flaky, "pin": hyp.head, "since": hyp.head - 5, "chunk": 1_000}, w2.eth.head)
            self.assertEqual(code, 2, (broken, report))

    def test_cli_maps_the_flags_and_refuses_partial_ones(self):
        w = World()
        w.subscribe(5 * E18)
        g = w.send(p.HYPEREVM, 2 * E18)  # in flight: only a correctly wired run sees it
        chains = {"sim://eth": w.eth, "sim://hyp": w.hyp}
        real_eth, argv = p.eth, sys.argv
        p.eth = lambda url, method, params: chains[url](method, params)
        try:
            def run(*args):
                sys.argv = ["derive-celestia-proof.py", "--preflight", SAFE, "--eth-rpc", "sim://eth", *args]
                with self.assertRaises(SystemExit) as cm, contextlib.redirect_stdout(io.StringIO()) as out, \
                        contextlib.redirect_stderr(io.StringIO()):
                    p.main()
                return cm.exception.code, out.getvalue()
            since = ["--since-eth", str(w.since[p.ETHEREUM]), "--since-hyperevm", str(w.since[p.HYPEREVM])]
            code, out = run("--hyperevm-rpc", "sim://hyp", *since)
            self.assertEqual(code, 1)
            self.assertIn("in flight", out)
            self.assertEqual(run(*since)[0], 2)                           # bridge flags without --hyperevm-rpc
            self.assertEqual(run("--hyperevm-rpc", "sim://hyp")[0], 2)  # --hyperevm-rpc without the bounds
            w.deliver(g)
            self.assertEqual(run("--hyperevm-rpc", "sim://hyp", *since)[0], 0)
        finally:
            p.eth, sys.argv = real_eth, argv


@unittest.skipUnless(os.environ.get("DERIVE_LIVE") == "1" and os.environ.get("ALCHEMY_API_KEY"),
                     "network replay: set DERIVE_LIVE=1 and ALCHEMY_API_KEY (archive RPCs for Ethereum and HyperEVM)")
class LiveReplayTest(unittest.TestCase):
    """hype-split's real first deposit, replayed at pinned blocks on both chains: 0.12 HYPE sent from the HyperEVM
    Safe at 51,693,622 (`0x0c6e…297c`), received on Ethereum at 26,450,116 (`0xd095…cb5a`), deposited into Derive
    as action 8651 at 26,450,176, applied by the batch at 26,450,225."""

    SEND_H, RECV_E, DEPOSIT_E, BATCH_E = 51_693_622, 26_450_116, 26_450_176, 26_450_225
    # The Safe's whole bridge history (scanned from block 0 on both chains, 2026-11-27): HyperEVM sends at 51,693,622
    # and 52,030,071, Ethereum receipts at 26,450,116 and 26,477,611, nothing else. These bounds precede all of it.
    SINCE = {"eth": 26_449_000, "hyp": 51_693_000}

    def verdict(self, pin_eth, pin_hyp):
        key = os.environ["ALCHEMY_API_KEY"]
        eth_url = f"https://eth-mainnet.g.alchemy.com/v2/{key}"
        hyp_url = f"https://hyperliquid-mainnet.g.alchemy.com/v2/{key}"
        return p.preflight_verdict(lambda m, a: p.eth(eth_url, m, a), SAFE, pin_eth, p.LOG_CHUNK, {
            "rpc": lambda m, a: p.eth(hyp_url, m, a), "pin": pin_hyp, "since": self.SINCE["hyp"],
            "chunk": p.HYPEREVM_LOG_CHUNK}, self.SINCE["eth"])

    def transfer(self, report):
        return next(t for t in report["bridge"]["transfers"] if t["sentBlock"] == self.SEND_H)

    def test_before_the_send(self):
        code, report = self.verdict(self.RECV_E - 1, self.SEND_H - 1)
        self.assertEqual(code, 0, report.get("reasons") or report.get("error"))
        self.assertEqual(self.transfer(report)["verdict"], "ok")

    def test_mid_bridge(self):
        code, report = self.verdict(self.RECV_E - 1, self.SEND_H)
        self.assertEqual(code, 1, report.get("error"))
        self.assertEqual(self.transfer(report)["verdict"], "in flight")

    def test_arrived_on_ethereum(self):
        code, report = self.verdict(self.RECV_E, self.SEND_H + 100)
        self.assertEqual(code, 0, report.get("reasons") or report.get("error"))
        self.assertEqual(report["bridge"]["holdings"]["ethereumHype"], 12 * 10**16)

    def test_deposit_queued_in_derive(self):
        code, report = self.verdict(self.DEPOSIT_E, self.SEND_H + 100)
        self.assertEqual(code, 1, report.get("error"))
        self.assertEqual([a["actionId"] for a in report["pendingActions"]], [8651])
        self.assertEqual(report["bridge"]["holdings"]["ethereumHype"], 0)

    def test_applied_by_the_batch(self):
        code, report = self.verdict(self.BATCH_E, self.SEND_H + 100)
        self.assertEqual(code, 0, report.get("reasons") or report.get("error"))

    def test_pins_straddling_the_transfer(self):
        code, report = self.verdict(self.RECV_E, self.SEND_H - 1)
        self.assertEqual(code, 1, report.get("error"))
        self.assertEqual(self.transfer(report)["verdict"], "double count")


if __name__ == "__main__":
    unittest.main()
