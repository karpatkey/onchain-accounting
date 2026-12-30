#!/usr/bin/env python3
"""Build and rehearse a NAV upgrade that changes only the implementation (`BOUNDED_FEED_READS_ROLLOUT.md`), one chain at
a time. It sends nothing to a real chain. It adds no new batch format: `adr0029_batch.py` writes the batches,
`timelock_wrap.py` wraps and rehearses them, `council_fork_exec.py` runs the Robinhood one.

  build     the one-call `upgradeToAndCall` batch, then the schedule + execute files where a timelock holds the NAV. On
            Robinhood (4663) the batch itself is what the Safe signs. Refuses unless the live role holder is the expected one.
  rehearse  on a local anvil fork: send the two CREATE2 deploys from a `01_2` run file byte for byte, check the deployed
            code against `out/`, run the built files through the real Safe (and the real delay), then compare.

The comparison: every price, feed, adapter, role and account NAV is read with the old and with the new implementation IN
THE SAME BLOCK (`eth_call` with the proxy's implementation slot overridden), so any difference is the upgrade's. It is done
twice: right after the deploys, while the feeds are fresh, and after the execution, when a timelocked chain is 3 days ahead
of its frozen feeds. It also measures the gas each registered feed uses and the least gas that gives its full answer.

usage:
  rehearse_nav_upgrade.py build    --chain 1 --impl 0x… --name bounded-feed-reads --label "bounded price-feed reads, chain 1"
  rehearse_nav_upgrade.py rehearse --chain 1 --impl 0x… --lib 0x… --name bounded-feed-reads \\
                                   --deploys broadcast/01_2_DeployNAVImplementation.s.sol/1/dry-run/run-latest.json \\
                                   --report /tmp/report-1.json [--block N] [--port 8546] [--accounts 0x…,0x…]
Chain 4663 has no config here: put its endpoint in ROBINHOOD_URL. An endpoint is never printed.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

from eth_abi import decode, encode
from eth_utils import keccak, to_checksum_address

import adr0029_batch as b
import adr0029_census as ac
import chainlib as c
import council_fork_exec as fx
import timelock_wrap as tw

ROBINHOOD = 4663
ROBINHOOD_SAFE = "0x2F0d561B9a8CD981e6E73069592BDeA4e48A8bec"
CREATE2 = "0x4e59b44847b379578588920cA78FbF26c0B4956C"
NAV = to_checksum_address(ac.NAV_PROXY)
USD = "0x" + "00" * 20
PROBE = "0x000000000000000000000000000000000000fEeD"
# calldata = target (32) | gas (32) | payload; returns success (32) | gas used, call cost included (32) | returndata.
PROBE_CODE = "0x6040360360405f375a5f5f604036035f5f35602035fa5a91905f52036020523d5f60403e3d6040015ff3"
DIRECT_CAP, CUSTOM_CAP = 500_000, 3_000_000  # PriceFeedLib._DIRECT_FEED_READ_GAS / _CUSTOM_FEED_READ_GAS
MAX_CALL_GAS = 60_000_000


class RehearsalError(Exception):
    pass


def sel(sig: str) -> str:
    return "0x" + keccak(text=sig)[:4].hex()


def data(sig: str, types: list[str] = (), args: list = ()) -> str:
    return sel(sig) + encode(list(types), [a.lower() if t == "address" else a for t, a in zip(types, args)]).hex()


def files(chain: int, name: str) -> dict[str, str]:
    base = f"safe-transactions/{chain}-{name}"
    if chain == ROBINHOOD:
        return {"upgrade": f"{base}.json"}
    # `-upgrade` is the wrapper's input. The Council cannot execute it, only the timelock can.
    return {"upgrade": f"{base}-upgrade.json", "schedule": f"{base}-schedule.json", "execute": f"{base}-execute.json"}


def endpoint(chain: int) -> str:
    url = os.environ.get("ROBINHOOD_URL") if chain == ROBINHOOD else c.fork_rpc(chain)[0]
    if not url:
        raise RehearsalError(f"no endpoint for chain {chain}")
    return url


# --- build -------------------------------------------------------------------------------------------------

def cmd_build(a) -> int:
    reader = ac.LiveReader(endpoint(a.chain))
    why = ac.chain_mismatch(reader, a.chain)
    if why:
        raise RehearsalError(why)
    f = files(a.chain, a.name)
    holder = ROBINHOOD_SAFE if a.chain == ROBINHOOD else tw._timelock(a.chain)
    signer = ROBINHOOD_SAFE if a.chain == ROBINHOOD else b._council(a.chain)
    if not b._has_role(reader, NAV, b.ROLE_DEFAULT_ADMIN, holder):
        raise RehearsalError(f"{holder} does not hold DEFAULT_ADMIN_ROLE on the NAV")
    live = ac._addr(int(reader.storage(NAV, ac.IMPL_SLOT), 16))
    tx = {"to": NAV, "value": "0", "operation": 0, "data": b.enc_upgrade_to_and_call(a.impl)}
    who = "Robinhood Safe calls the NAV directly (no timelock on 4663)" if a.chain == ROBINHOOD else \
        "INPUT OF timelock_wrap.py, do not sign: only the timelock can call this"
    b.write_batch(f["upgrade"], a.chain, signer, f"NAV upgrade: {a.label}",
                  f"{who}: upgradeToAndCall({a.impl}, \"\"), from {to_checksum_address(live)}", [tx])
    print(f"chain {a.chain}: upgrade batch -> {f['upgrade']}")
    if a.chain == ROBINHOOD:
        return 0
    sched, exe, s = tw.wrap(a.chain, f["upgrade"], a.label, b.TIMELOCK_DELAY_S, tw.ZERO32, reader)
    b.write_batch(f["schedule"], a.chain, s["council"], "NAV timelock: schedule", sched["desc"], [sched["tx"]])
    b.write_batch(f["execute"], a.chain, s["council"], "NAV timelock: execute", exe["desc"], [exe["tx"]])
    print(f"chain {a.chain}: operation {s['operation']} -> {f['schedule']}, {f['execute']}")
    return 0


# --- fork reads --------------------------------------------------------------------------------------------

class Fork:
    def __init__(self, rpc: str):
        self.rpc = rpc

    def r(self, method: str, *params):
        for attempt in range(4):
            try:
                return fx._rpc(self.rpc, method, list(params))
            except fx.CouncilForkError as e:
                # A provider refusal is not an answer from the contract.
                if attempt == 3 or not any(x in str(e).lower() for x in ("429", "rate limit", "error sending request",
                                                                          "timed out", "failed to get")):
                    raise
                time.sleep(5 * (attempt + 1))

    def call(self, to: str, calldata: str, impl: str | None = None, code: dict[str, str] | None = None) -> str:
        """The reply, or `REVERT:<reason>`. `impl` reads as if the NAV ran that implementation, in the same block;
        `code` replaces the code of other contracts for this read only."""
        over = {NAV: {"stateDiff": {ac.IMPL_SLOT: "0x" + impl[2:].lower().rjust(64, "0")}}} if impl else {}
        over |= {k: {"code": v} for k, v in (code or {}).items()}
        tx = {"to": to, "data": calldata, "gas": hex(MAX_CALL_GAS)}
        try:
            return self.r("eth_call", tx, "latest", *([over] if over else []))
        except fx.CouncilForkError as e:
            if "revert" not in str(e).lower():
                raise
            return "REVERT:" + c.scrub(e)[:300]

    def impl(self) -> str:
        return "0x" + self.r("eth_getStorageAt", NAV, ac.IMPL_SLOT, "latest")[-40:]

    def code(self, a: str) -> bytes:
        return bytes.fromhex(self.r("eth_getCode", a, "latest")[2:])

    def receipt(self, txh: str) -> dict:
        for _ in range(240):  # a cold fork mines a deploy slowly
            r = self.r("eth_getTransactionReceipt", txh)
            if r:
                return r
            time.sleep(0.5)
        raise RehearsalError(f"transaction {txh} was not mined")

    def block(self) -> dict:
        return self.r("eth_getBlockByNumber", "latest", False)


def assets_of(f: Fork) -> list[tuple[str, str]]:
    raw = f.call(NAV, data("getRegisteredAssets()"))
    return [(to_checksum_address(x[0]), x[1]) for x in decode(["(address,string,uint8)[]"], bytes.fromhex(raw[2:]))[0]]


def read_plan(f: Fork, chain: int, accounts: list[str]) -> list[tuple[str, str]]:
    """(label, calldata) of every NAV read that is compared."""
    plan = [(s, data(s)) for s in ("version()", "usdDecimals()", "getRegisteredAssets()", "getAllAdapters()",
                                   "erc20DefaultBalanceAdapter()", "assetKindRegistry()", "healthCheck()",
                                   "chainlinkL2SequencerUptimeFeed()", "chainlinkL2SequencerGracePeriod()")]
    for a, _ in assets_of(f):
        plan += [(f"{s.split('(')[0]}({a})", data(s, ["address"], [a])) for s in (
            "getPriceData(address)", "latestPrice(address)", "getPriceDataNoDivergence(address)",
            "getPriceDivergence(address)", "getPriceFeeds(address)", "getMonitorFeeds(address)",
            "getAssetPricing(address)", "getAdaptersForAsset(address)")]
    for ad in decode(["address[]"], bytes.fromhex(f.call(NAV, data("getAllAdapters()"))[2:]))[0]:
        plan += [(f"{s.split('(')[0]}({ad})", data(s, ["address"], [ad]))
                 for s in ("getAdapterType(address)", "getMetaInstances(address)")]
    rec, cfg = c.deployment(chain), c.chain_config(chain).get("addresses") or {}
    holders = {rec.get("TimelockController"), rec.get("AssetKindRegistry"), ROBINHOOD_SAFE, *cfg.values()}
    for role in (b.ROLE_DEFAULT_ADMIN, b.ROLE_MANAGER):
        for h in sorted(x for x in holders if x and c.is_address(x)):
            plan.append((f"hasRole({role[:8]},{h})",
                         data("hasRole(bytes32,address)", ["bytes32", "address"], [bytes.fromhex(role), h])))
    for acct in accounts:
        for s in ("getAccountNav(address,address)", "getAccountNavVerbose(address,address)"):
            plan.append((f"{s.split('(')[0]}({acct})", data(s, ["address", "address"], [acct, USD])))
    return plan


def compare(f: Fork, plan, old: str, new: str, stage: str) -> dict:
    """Every read with `old` and with `new`, in one block."""
    block = f.block()["number"]
    if f.call(NAV, data("version()"), PROBE) == f.call(NAV, data("version()"), new):
        raise RehearsalError("the implementation override has no effect: nothing was compared")
    diffs, reverts, navs = [], [], {}
    for label, d in plan:
        x, y = f.call(NAV, d, old), f.call(NAV, d, new)
        if x != y:
            diffs.append({"read": label, "old": x[:400], "new": y[:400]})
        if y.startswith("REVERT") or x.startswith("REVERT"):
            reverts.append({"read": label, "old": x[:120], "new": y[:120]})
        if label.startswith("getAccountNav("):
            one = lambda r: None if r.startswith("REVERT") else str(decode(["int256"], bytes.fromhex(r[2:])[32:64])[0])  # noqa: E731
            navs[label[14:-1]] = {"old": one(x), "new": one(y)}
    if f.block()["number"] != block:
        raise RehearsalError("the block moved during a comparison")
    print(f"  {stage}: {len(plan)} reads, {len(diffs)} differ, {len(reverts)} revert", flush=True)
    return {"block": int(block, 16), "reads": len(plan), "diffs": diffs, "reverts": reverts, "navs": navs}


def broken_feed(f: Fork, old: str, new: str) -> dict | None:
    """The fix itself, on this chain's state: a feed that answers nothing stopped the old reads, not the new ones."""
    for a, sym in assets_of(f):
        raw = f.call(NAV, data("getPriceFeeds(address)", ["address"], [a]))
        for feed, *_ in decode(["(address,uint8,uint8,uint256)[]"], bytes.fromhex(raw[2:]))[0]:
            x, y = (f.call(NAV, data("getPriceData(address)", ["address"], [a]), i, {feed: "0x00"}) for i in (old, new))
            return {"asset": sym, "feed": to_checksum_address(feed), "oldReverts": x.startswith("REVERT"),
                    "newReverts": y.startswith("REVERT")}
    return None


# --- feed gas ----------------------------------------------------------------------------------------------

def feed_gas(f: Fork, impl: str) -> list[dict]:
    """Gas used by each registered feed read, and the least gas at which it still gives the same full answer."""
    f.r("anvil_setCode", PROBE, PROBE_CODE)

    def probe(feed: str, d: str, gas: int) -> tuple[bool, int, str]:
        r = bytes.fromhex(f.call(PROBE, "0x" + feed[2:].lower().rjust(64, "0") + f"{gas:064x}" + d[2:], impl)[2:])
        return r[31] == 1, int.from_bytes(r[32:64], "big"), r[64:].hex()

    seen: dict[tuple[str, int], set[str]] = {}
    for a, sym in assets_of(f):
        for kind, s in (("primary", "getPriceFeeds(address)"), ("monitor", "getMonitorFeeds(address)")):
            raw = f.call(NAV, data(s, ["address"], [a]))
            for feed, _, typ, _ in decode(["(address,uint8,uint8,uint256)[]"], bytes.fromhex(raw[2:]))[0]:
                seen.setdefault((to_checksum_address(feed), typ), set()).add(f"{sym} {kind}")
    seq = to_checksum_address("0x" + f.call(NAV, data("chainlinkL2SequencerUptimeFeed()"))[-40:])
    if int(seq, 16):
        seen[(seq, 0)] = {"sequencer"}
    out = []
    for (feed, typ), users in seen.items():
        cap = CUSTOM_CAP if typ == ac.CUSTOM else DIRECT_CAP
        for s in (("getLatestPrice()", "latestRoundData()") if typ == ac.CUSTOM else ("latestRoundData()",)):
            free = probe(feed, sel(s), 40_000_000)
            capped = probe(feed, sel(s), cap)
            lo, hi = 0, cap
            if capped[0] == free[0] and capped[2] == free[2]:
                while hi - lo > 500:
                    mid = (lo + hi) // 2
                    ok, _, ret = probe(feed, sel(s), mid)
                    lo, hi = (lo, mid) if ok == free[0] and ret == free[2] else (mid, hi)
            else:
                hi = -1  # the limit changes the answer
            out.append({"feed": feed, "type": typ, "read": s, "users": sorted(users), "ok": free[0], "used": free[1],
                        "least": hi, "cap": cap})
    return out


# --- rehearse ----------------------------------------------------------------------------------------------

def deploy_transactions(path: str) -> list[dict]:
    txs = [t["transaction"] for t in json.loads(Path(path).read_text())["transactions"]]
    if not txs or any(t["to"].lower() != CREATE2.lower() or int(t.get("value", "0x0"), 16) for t in txs):
        raise RehearsalError(f"{path}: expected only value-free calls to the CREATE2 deployer")
    return txs


def artifact_runtime(name: str) -> bytes:
    return bytes.fromhex(json.loads(Path(f"out/{name}.sol/{name}.json").read_text())["deployedBytecode"]["object"][2:])


def blank(code: bytes, *addrs: str) -> bytes:
    for a in addrs:
        code = code.replace(bytes.fromhex(a[2:]), b"\0" * 20)
    return code


def check_code(f: Fork, impl: str, lib: str, old: str) -> dict:
    new_code, lib_code = f.code(impl), f.code(lib)
    if not new_code or not lib_code:
        raise RehearsalError("a deployed address has no code")
    # The only addresses each runtime embeds that `out/` leaves at zero are its own.
    if blank(new_code, impl) != artifact_runtime("NAVCalculator") or blank(lib_code, lib) != artifact_runtime("PriceFeedLib"):
        raise RehearsalError("deployed code is not this tree's build")
    old_code = f.code(old)
    old_lib = c.deployment(1)["PriceFeedLib"]
    return {"implHash": "0x" + keccak(new_code).hex(), "libHash": "0x" + keccak(lib_code).hex(),
            "implSize": len(new_code), "libSize": len(lib_code),
            "sameAsLiveExceptLibrary": blank(new_code, impl, lib) == blank(old_code, old, old_lib)}


def proxy_writes(f: Fork, txh: str) -> list[str] | None:
    """Storage slots of the NAV proxy the transaction changed; None when the node cannot trace it."""
    try:
        d = f.r("debug_traceTransaction", txh, {"tracer": "prestateTracer", "tracerConfig": {"diffMode": True}})
    except fx.CouncilForkError:
        return None
    pick = lambda side: {k.lower(): v for k, v in d[side].items()}.get(NAV.lower(), {}).get("storage", {})  # noqa: E731
    return sorted(set(pick("pre")) | set(pick("post")))


def rehearse(a, f: Fork) -> dict:
    fl = files(a.chain, a.name)
    old = to_checksum_address(f.impl())
    start = f.block()
    rep: dict = {"chain": a.chain, "forkBlock": int(start["number"], 16), "forkTime": int(start["timestamp"], 16),
                 "oldImpl": old, "deployGas": []}
    f.r("anvil_setBlockTimestampInterval", 1)  # the feeds are frozen: do not let the wall clock age them
    for t in deploy_transactions(a.deploys):
        f.r("anvil_setBalance", t["from"], hex(10**22))
        f.r("anvil_impersonateAccount", t["from"])
        h = f.r("eth_sendTransaction", {"from": t["from"], "to": t["to"], "data": t["input"], "gas": hex(12_000_000)})
        rc = f.receipt(h)
        if rc["status"] != "0x1":
            raise RehearsalError("a CREATE2 deploy reverted")
        rep["deployGas"].append(int(rc["gasUsed"], 16))
    rep["code"] = check_code(f, a.impl, a.lib, old)
    accounts = [x["address"] for x in c_accounts(a.chain)] + [x for x in (a.accounts or "").split(",") if x]
    rep["accounts"] = accounts
    plan = read_plan(f, a.chain, accounts)
    rep["fresh"] = compare(f, plan, old, a.impl, "fresh feeds")
    rep["brokenFeed"] = broken_feed(f, old, a.impl)
    rep["feeds"] = feed_gas(f, a.impl)
    if a.chain == ROBINHOOD:
        r = fx.run(f.rpc, ROBINHOOD_SAFE, fl["upgrade"], ROBINHOOD_SAFE)
        rep["authority"] = {"safeGas": r["gasUsed"], "threshold": r["threshold"], "owners": r["owners"]}
        txh = r["tx"]
    else:
        r = tw.rehearse(a.chain, f.rpc, fl["schedule"], fl["execute"], None)
        rep["authority"] = r
        txh = f.r("eth_getBlockByNumber", "latest", False)["transactions"][0]
    rep["proxyWrites"] = proxy_writes(f, txh)
    if f.impl().lower() != a.impl.lower():
        raise RehearsalError("the proxy does not run the new implementation")
    rep["after"] = compare(f, plan, old, a.impl, "after the upgrade")
    # Read without any override: the live slot now gives the new implementation's answers.
    rep["liveEqualsNew"] = all(f.call(NAV, d) == f.call(NAV, d, a.impl) for lb, d in plan if "Verbose" not in lb)
    return rep


def c_accounts(chain: int) -> list[dict]:
    from snapshot_production import accounts_for_chain
    return accounts_for_chain(chain)


def cmd_rehearse(a) -> int:
    rpc = f"http://127.0.0.1:{a.port}"
    f = Fork(rpc)
    try:
        fx._rpc(rpc, "eth_chainId", [])
        raise RehearsalError(f"port {a.port} is in use")
    except fx.CouncilForkError:
        pass
    args = ["anvil", "--fork-url", endpoint(a.chain), "--port", str(a.port), "--silent", "--gas-limit", str(MAX_CALL_GAS),
            "--retries", "12", "--timeout", "45000", "--fork-retry-backoff", "2000", "--compute-units-per-second", "300"]
    if a.block:
        args += ["--fork-block-number", str(a.block)]
    p = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t0 = time.time()
    try:
        for _ in range(90):
            if p.poll() is not None:
                raise RehearsalError("anvil exited at start-up")
            try:
                if int(fx._rpc(rpc, "eth_chainId", []), 16) != a.chain:
                    raise RehearsalError("the fork serves another chain")
                break
            except fx.CouncilForkError:
                time.sleep(1)
        rep = rehearse(a, f)
    finally:
        p.kill()
        p.wait()
    rep["seconds"] = int(time.time() - t0)
    bad = bool(rep["fresh"]["diffs"] or rep["after"]["diffs"] or not rep["liveEqualsNew"]
               or not rep["code"]["sameAsLiveExceptLibrary"] or any(x["least"] < 0 for x in rep["feeds"]))
    bf = rep["brokenFeed"]
    bad = bad or bool(bf and (bf["newReverts"] or not bf["oldReverts"]))
    rep["result"] = "FAIL" if bad else "PASS"
    Path(a.report).write_text(json.dumps(rep, indent=1) + "\n")
    top = max(rep["feeds"], key=lambda x: x["least"] / x["cap"], default=None)
    print(f"chain {a.chain}: {rep['result']} at block {rep['forkBlock']} in {rep['seconds']} s; feed closest to its limit "
          + (f"{top['least']}/{top['cap']} ({top['users'][0]}, {top['read']})" if top else "none") + f"; report {a.report}")
    return 1 if bad else 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("build", cmd_build), ("rehearse", cmd_rehearse)):
        s = sub.add_parser(name)
        s.add_argument("--chain", type=int, required=True)
        s.add_argument("--impl", required=True, type=to_checksum_address)
        s.add_argument("--name", required=True, help="file name part: safe-transactions/<chain>-<name>-…json")
        s.set_defaults(fn=fn)
        if name == "build":
            s.add_argument("--label", required=True, help="names the timelock operation: fresh per change and chain")
        else:
            s.add_argument("--lib", required=True, type=to_checksum_address)
            s.add_argument("--deploys", required=True)
            s.add_argument("--report", required=True)
            s.add_argument("--block", type=int)
            s.add_argument("--port", type=int, default=8546)
            s.add_argument("--accounts", help="extra accounts, besides test/integration/accounts.json")
    a = ap.parse_args(argv)
    c.load_env()
    return a.fn(a)


if __name__ == "__main__":
    os.chdir(c.REPO)
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as e:  # noqa: BLE001 - a traceback could carry the endpoint
        print(f"FAIL: {type(e).__name__}: {c.scrub(e)[:500]}")
        sys.exit(1)
