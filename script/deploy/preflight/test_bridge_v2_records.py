#!/usr/bin/env python3
"""Verdict table for chainlib.enumerate_bridge_v2_deployed. Run with `python3 -m unittest`.

The tests need only the standard library; importing `chainlib` pulls in third-party `requests` (chainlib.py:21),
like every suite in this directory, so the preflight CI job installs it.

WHY THIS EXISTS. Bridge v2 records live under `deployments/bridge-v2/<fund>/<chainId>.json`, outside the flat
layout every other preflight tool reads. Until this suite landed, the function that teaches the daily bytecode
drift audit about them (`enumerate_bridge_v2_deployed`, review thread PRRT_kwDOQwgejc7FjEyE) had NO coverage:
a regression that silently skipped the records — a wrong glob, a renamed section key, a path that stops
matching — would drop the v2 escrow and adapters from the audit while every test stayed green, which is exactly
the "a guard whose absence is undetectable" defect test_reset_deployment_records.py documents for KEEP.

EXPECTATIONS COME FROM THE RUNBOOK'S INVARIANTS, NOT FROM THIS MODULE'S CODE:

  I1  COMPLETENESS. Every fund's record on the chain contributes escrow + both adapters, each carrying its
      artifact name (BridgeEscrowV2 / CcipBridgeAdapterV2 / StargateBridgeAdapterV2) so the audit can assert
      the name, not just the bytecode.
  I2  NAMESPACING. Keys are `bridgeV2.<fund>.<section>` — never equal to a flat-record key, so reports and the
      accepted-drift baseline cannot confuse a v2 entry with a flat one.
  I3  FAIL CLOSED. A record that cannot be parsed yields an UNREADABLE_RECORD entry, never an empty list: the
      audit must red-flag a record it cannot read, not pass as if the fund did not exist.
  I4  SILENT-STATE ISOLATION. A chain with no v2 records (and a missing directory on a fresh checkout) yields
      no entries and no error — that is the normal state of every chain deployed before bridge v2.
"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

PREFLIGHT = Path(__file__).resolve().parent
sys.path.insert(0, str(PREFLIGHT))

import chainlib as c  # noqa: E402

ADDR_A = "0x" + "aa" * 20
ADDR_B = "0x" + "bb" * 20
ADDR_C = "0x" + "cc" * 20
ZERO = "0x" + "00" * 20

RECORD = {
    "chainId": 1,
    "fund": "0x" + "11" * 20,
    "governance": "0x" + "22" * 20,
    "epochLength": 3600,
    "escrow": ADDR_A,
    "adapters": {"CCIP": ADDR_B, "Stargate": ADDR_C},
}


class BridgeV2Enumeration(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.saved = c.DEPLOY_DIR
        c.DEPLOY_DIR = Path(self.tmp.name) / "deployments"

    def tearDown(self):
        c.DEPLOY_DIR = self.saved
        self.tmp.cleanup()

    def _write(self, fund: str, chain_id: int, payload):
        d = c.DEPLOY_DIR / "bridge-v2" / fund
        d.mkdir(parents=True, exist_ok=True)
        (d / f"{chain_id}.json").write_text(json.dumps(payload))

    def test_all_sections_of_all_funds_with_names(self):
        """I1: both funds, three sections each, artifact names attached."""
        self._write("alpha", 1, RECORD)
        self._write("beta", 1, RECORD)
        out = c.enumerate_bridge_v2_deployed(1)
        self.assertEqual(
            sorted((e["key"], e["addr"], e["name"]) for e in out),
            sorted(
                [
                    (f"bridgeV2.alpha.escrow", ADDR_A, "BridgeEscrowV2"),
                    (f"bridgeV2.alpha.adapters.CCIP", ADDR_B, "CcipBridgeAdapterV2"),
                    (f"bridgeV2.alpha.adapters.Stargate", ADDR_C, "StargateBridgeAdapterV2"),
                    (f"bridgeV2.beta.escrow", ADDR_A, "BridgeEscrowV2"),
                    (f"bridgeV2.beta.adapters.CCIP", ADDR_B, "CcipBridgeAdapterV2"),
                    (f"bridgeV2.beta.adapters.Stargate", ADDR_C, "StargateBridgeAdapterV2"),
                ]
            ),
        )

    def test_other_chain_records_ignored(self):
        """I1 is per-chain: a fund's record for another chain must not leak into this chain's entries."""
        self._write("alpha", 1, RECORD)
        self._write("alpha", 42161, RECORD)
        out = c.enumerate_bridge_v2_deployed(42161)
        self.assertEqual(
            sorted(e["key"] for e in out),
            sorted([
                "bridgeV2.alpha.escrow",
                "bridgeV2.alpha.adapters.CCIP",
                "bridgeV2.alpha.adapters.Stargate",
            ]),
        )
        self.assertTrue(all(e["key"].startswith("bridgeV2.alpha.") for e in out))
        self.assertEqual(len(out), 3)

    def test_zero_address_sections_skipped(self):
        """A placeholder zero address is not a deployment; enumerating it would audit address 0x0."""
        rec = dict(RECORD)
        rec["escrow"] = ZERO
        self._write("alpha", 1, rec)
        out = c.enumerate_bridge_v2_deployed(1)
        self.assertEqual({e["key"] for e in out}, {
            "bridgeV2.alpha.adapters.CCIP", "bridgeV2.alpha.adapters.Stargate"})

    def test_unreadable_record_fails_closed(self):
        """I3: a corrupt record surfaces as UNREADABLE_RECORD (address None), it must not vanish."""
        d = c.DEPLOY_DIR / "bridge-v2" / "gamma"
        d.mkdir(parents=True)
        (d / "1.json").write_text("{not json at all")
        out = c.enumerate_bridge_v2_deployed(1)
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["status"], "UNREADABLE_RECORD")
        self.assertIsNone(out[0]["addr"])
        self.assertEqual(out[0]["key"], "bridgeV2.gamma")

    def test_missing_directory_is_empty(self):
        """I4: a fresh checkout (no bridge-v2 dir at all) yields no entries and no error."""
        self.assertEqual(c.enumerate_bridge_v2_deployed(1), [])


if __name__ == "__main__":
    unittest.main()
