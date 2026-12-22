#!/usr/bin/env bash
# Deploy the Derive NAV contracts of karpatkey/onchain-accounting pull request 372 to Ethereum: DeriveOptionPricer and
# DeriveCelestiaAttestedBalanceAdapter (the DeriveRecordReader library is already on chain at its pin and is skipped
# when its code equals this tree's compile).
#
#   script/deploy/deploy-derive-nav.sh plan      gates, simulation, every address, gas and cost against the balance
#   script/deploy/deploy-derive-nav.sh deploy    plan, then ONE typed confirmation, then broadcast from the keystore
#                                                account `kpk-deployer`, then read back, write the record, verify
#   script/deploy/deploy-derive-nav.sh check     read the contracts back from the connected chain
#   script/deploy/deploy-derive-nav.sh record    read back, then write script/config/deployments/1.json and the rows of
#                                                script/deploy/DEPLOYED_ADDRESSES.md, then run the published-addresses guard
#   script/deploy/deploy-derive-nav.sh verify    Etherscan (and Sourcify) verification of the contracts
#
# This script never reads, asks for or stores a password or key. `forge --account kpk-deployer` asks for the keystore
# password itself. A deploy puts code on chain and prices nothing: registering the adapter on the NAV Calculator and
# granting SUBMITTER_ROLE are the Security Council's steps (derive-nav-redeploy.md).
#
# The tree that may be deployed is pinned by CONTENT, not by branch name: the git tree object of every path that
# reaches the bytecode (src, lib, foundry.toml, foundry.lock, remappings.txt, script/utils) must be the one reviewed on
# pull request 372 at PR372_HEAD. So this branch, a checkout of 372's head, and main after 372 is merged all pass, and
# any other source refuses. While 372 is open its head must also still be PR372_HEAD; once merged, the content pins decide.
#
# Environment:
#   DERIVE_NAV_RPC        Ethereum RPC URL; else https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_API_KEY
#   ETHERSCAN_API_KEY     required by `deploy` (checked BEFORE the broadcast) and `verify` (read from .env if present)
#   DERIVE_NAV_REHEARSAL  1 = fork rehearsal: RPC must be on localhost; the deployer is impersonated (--unlocked), no key
set -euo pipefail

# ---- the reviewed tree -------------------------------------------------------------------------------------------
PR_REPO="karpatkey/onchain-accounting"
PR_NUMBER=372
PR372_HEAD="e5c1a3689a61a11b41f9456e826c7b4e78578122"
# git tree (directory) and blob (file) object ids at PR372_HEAD: `git rev-parse ${PR372_HEAD}:<path>`
PINNED_PATHS=(
  "src:03ffdf79a71ae0c24b6b1cb0be0e8e6d8f752116"
  "lib:50ff218ebfc3e6c94e95365fdd9feab958458b52"
  "foundry.toml:4a3520d4379d0ccf7d30adfbe7df503165c67058"
  "foundry.lock:97e29d4c8d2fc954a26255e3b0c283ef62e7db30"
  "remappings.txt:22fcb36baa65f0fbe692f718a770acdc348895a8"
  "script/utils:a3744ea598cd867e642339896fce7135746dd3e4"
)
FORGE_VERSION="1.7.1"
CHAIN_ID=1
DEPLOYER="0xAa5A7C7Ea51F276301f881F9CCB501a1dFeF4F72"
ACCOUNT="kpk-deployer"
SCRIPT_TARGET="script/deploy/12_DeployDeriveNav.s.sol:DeployDeriveNav"
PRIORITY_GWEI="${DERIVE_NAV_PRIORITY_GWEI:-1}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
if [[ -f .env ]]; then set -a; source .env; set +a; fi

MODE="${1:-plan}"
REHEARSAL="${DERIVE_NAV_REHEARSAL:-0}"

die() { echo "REFUSED: $*" >&2; exit 1; }
say() { echo "== $*"; }

rpc_url() {
  if [[ -n "${DERIVE_NAV_RPC:-}" ]]; then echo "$DERIVE_NAV_RPC"; return; fi
  [[ -n "${ALCHEMY_API_KEY:-}" ]] || die "set DERIVE_NAV_RPC or ALCHEMY_API_KEY"
  echo "https://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
}
RPC="$(rpc_url)"
# A rehearsal on a fork reports chain id 1, so its broadcast log would look like a mainnet deploy record in the tracked
# `broadcast/` directory. It goes to a scratch directory instead, and the deployment record is not written.
if [[ "$REHEARSAL" == "1" ]]; then export FOUNDRY_BROADCAST="${DERIVE_NAV_REHEARSAL_BROADCAST:-/tmp/derive-nav-rehearsal/broadcast}"; fi
BROADCAST_DIR="${FOUNDRY_BROADCAST:-broadcast}"

# ---- gates (all before any transaction) ----------------------------------------------------------------------------
gate_tools() {
  command -v forge >/dev/null || die "forge not found"
  forge --version | grep -q "forge Version: ${FORGE_VERSION}" \
    || die "forge ${FORGE_VERSION} required (the library pins are computed under it): $(forge --version | head -1)"
  command -v cast >/dev/null && command -v jq >/dev/null && command -v gh >/dev/null || die "cast, jq and gh are required"
}

gate_chain() {
  local id; id="$(cast chain-id --rpc-url "$RPC")" || die "cannot reach the RPC"
  [[ "$id" == "$CHAIN_ID" ]] || die "chain id is $id, this deploy is for $CHAIN_ID"
  if [[ "$REHEARSAL" == "1" ]]; then
    [[ "$RPC" =~ ^https?://(127\.0\.0\.1|localhost)(:[0-9]+)?(/|$) ]] || die "DERIVE_NAV_REHEARSAL=1 needs a localhost RPC (got a remote one): the impersonating flags are never used on a live node"
  fi
}

gate_tree() {
  [[ -z "$(git status --porcelain)" ]] || die "working tree is not clean; the deploy runs from a committed tree only"
  # What reaches the bytecode, byte for byte as reviewed on pull request ${PR_NUMBER} at ${PR372_HEAD}. Deploy scripts,
  # their config and the salts may differ (this branch adds them); the addresses they produce are pinned in `expected`.
  local entry path want have
  for entry in "${PINNED_PATHS[@]}"; do
    path="${entry%%:*}"; want="${entry#*:}"
    have="$(git rev-parse "HEAD:${path}")" || die "cannot read ${path} at HEAD"
    [[ "$have" == "$want" ]] || die "${path} is not the reviewed one (git object ${have}, reviewed ${want} at ${PR372_HEAD:0:8} of pull request ${PR_NUMBER})"
  done
  if git submodule status --recursive | grep -q '^[-+U]'; then die "a submodule is missing or not at its recorded commit"; fi
}

gate_pr_head() {
  local state head
  state="$(gh api "repos/${PR_REPO}/pulls/${PR_NUMBER}" --jq '.state + " " + (.merged|tostring) + " " + .head.sha')" \
    || die "cannot read pull request ${PR_NUMBER} from GitHub"
  read -r st merged head <<< "$state"
  if [[ "$st" == "open" ]]; then
    [[ "$head" == "$PR372_HEAD" ]] || die "pull request ${PR_NUMBER} is open and its head moved: ${head} (reviewed ${PR372_HEAD}); re-run the review and the rehearsal, then re-pin"
    PR_NOTE="372 open at the reviewed head ${PR372_HEAD:0:8}"
  elif [[ "$merged" == "true" ]]; then
    PR_NOTE="372 merged; the content pins decide"
  else
    die "pull request ${PR_NUMBER} is closed without a merge"
  fi
}

gates() {
  say "gates"
  gate_tools
  gate_chain
  gate_tree
  gate_pr_head
  if [[ "$MODE" == "deploy" && "$REHEARSAL" != "1" ]]; then
    [[ -n "${ETHERSCAN_API_KEY:-}" ]] || die "ETHERSCAN_API_KEY is not set: set it before the broadcast, not after"
  fi
  echo "tree ok: HEAD $(git rev-parse --short HEAD) carries the sources reviewed on pull request ${PR_NUMBER} (${PR_NOTE}); chain ${CHAIN_ID}; forge ${FORGE_VERSION}"
}

# ---- forge invocations ----------------------------------------------------------------------------------------------
forge_sender_flags() {
  if [[ "$REHEARSAL" == "1" ]]; then echo "--unlocked --sender ${DEPLOYER}"; else echo "--account ${ACCOUNT}"; fi
}

simulate() {
  say "simulation (no transaction is sent)"
  forge script "$SCRIPT_TARGET" --sig 'run()' --rpc-url "$RPC" --sender "$DEPLOYER" 2>&1 | tee /tmp/derive-nav-plan.log
}

cost() {
  local run_json="${BROADCAST_DIR}/12_DeployDeriveNav.s.sol/${CHAIN_ID}/dry-run/run-latest.json"
  local base prio gas bal
  base="$(cast base-fee --rpc-url "$RPC")"
  prio="$(cast to-wei "$PRIORITY_GWEI" gwei)"
  bal="$(cast balance "$DEPLOYER" --rpc-url "$RPC")"
  if [[ -f "$run_json" ]] && [[ "$(jq '.transactions | length' "$run_json")" -gt 0 ]]; then
    # a dry run has no receipts: the sum of forge's per-transaction gas limits (its estimate with a 30% margin)
    gas="$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print(sum(int(t['transaction']['gas'],16) for t in d['transactions']))" "$run_json")"
  else
    gas=0
  fi
  python3 - "$gas" "$base" "$prio" "$bal" "$DEPLOYER" <<'PY'
import sys
gas, base, prio, bal = (int(x) for x in sys.argv[1:5]); dep = sys.argv[5]
eth = lambda w: f"{w/1e18:.6f} ETH"
gw = lambda w: f"{w/1e9:.3f} gwei"
print(f"gas limits of the simulated transactions : {gas:,}" if gas else "no transaction would be sent (every contract already on chain)")
if gas:
    for label, mult in (("at the current base fee", 1), ("with the base fee doubled", 2)):
        fee = gas * (base * mult + prio)
        print(f"cost {label:27s}: {eth(fee)}  (base {gw(base*mult)} + priority {gw(prio)})")
print(f"deployer {dep} balance   : {eth(bal)}")
if gas and bal < gas * (base * 2 + prio):
    print("WARNING: the balance does not cover the doubled base fee")
PY
}

# Adds the three recorded contracts to the Ethereum table of script/deploy/DEPLOYED_ADDRESSES.md, in the table's
# alphabetical place, so that published_addresses_guard.py (a CI job) agrees with the record. The adapter is marked
# with the dagger the file uses for "deployed, not registered on the NAV Calculator yet".
publish_rows() {
  python3 - "$ROOT" <<'PY'
import json, sys, pathlib
root = pathlib.Path(sys.argv[1])
rec = json.loads((root / "script/config/deployments/1.json").read_text())
doc = root / "script/deploy/DEPLOYED_ADDRESSES.md"
rows = {
    "DeriveCelestiaAttestedBalanceAdapter \u2020": rec["balanceAdapters"]["DeriveCelestiaAttestedBalanceAdapter"],
    "DeriveOptionPricer": rec["DeriveOptionPricer"],
    "DeriveRecordReader": rec["DeriveRecordReader"],
}
lines = doc.read_text().split("\n")
start = next(i for i, l in enumerate(lines) if l.startswith("## Balance adapters"))
head = next(i for i in range(start, len(lines)) if lines[i].startswith("### Ethereum (1)"))
first = next(i for i in range(head, len(lines)) if lines[i].startswith("| ---")) + 1
last = first
while last < len(lines) and lines[last].startswith("|"):
    last += 1
table = lines[first:last]
for name, addr in rows.items():
    key = name.split(" ")[0]
    if any(l.startswith(f"| {key} ") and addr.lower() in l.lower() for l in table):
        continue
    table = [l for l in table if not l.startswith(f"| {key} ")]
    at = next((i for i, l in enumerate(table) if l.split("|")[1].strip().split(" ")[0].lower() > key.lower()), len(table))
    table.insert(at, f"| {name} | `{addr}` |")
lines[first:last] = table
doc.write_text("\n".join(lines))
print("DEPLOYED_ADDRESSES.md: Ethereum rows written")
PY
}

# ---- modes ------------------------------------------------------------------------------------------------------------
case "$MODE" in
  plan)
    gates
    simulate
    cost
    echo
    echo "Next: script/deploy/deploy-derive-nav.sh deploy   (asks once, then forge asks for the ${ACCOUNT} keystore password)"
    ;;

  deploy)
    gates
    simulate
    cost
    echo
    if [[ "$REHEARSAL" == "1" ]]; then
      say "rehearsal: broadcasting to the local fork as the impersonated deployer ${DEPLOYER}"
    else
      read -r -p "Type DEPLOY to broadcast these transactions to Ethereum mainnet from ${ACCOUNT}: " answer
      [[ "$answer" == "DEPLOY" ]] || die "not confirmed; nothing was sent"
    fi
    say "broadcast"
    # --slow: one transaction at a time, each mined before the next (the adapter's constructor reads the pricer's code).
    # shellcheck disable=SC2046
    forge script "$SCRIPT_TARGET" --sig 'run()' --rpc-url "$RPC" --broadcast --slow $(forge_sender_flags)
    "$0" check
    if [[ "$REHEARSAL" == "1" ]]; then
      "$0" record
      say "rehearsal done: no tracked file was written"
      exit 0
    fi
    # The record is written BEFORE verification: a failed or slow explorer cannot lose it.
    PERSIST_DEPLOYMENTS=1 "$0" record
    say "record written. Commit script/config/deployments/${CHAIN_ID}.json, script/deploy/DEPLOYED_ADDRESSES.md and broadcast/12_DeployDeriveNav.s.sol/${CHAIN_ID}/run-latest.json"
    "$0" verify
    say "done"
    ;;

  check)
    gate_chain
    forge script "$SCRIPT_TARGET" --sig 'check()' --rpc-url "$RPC" --sender "$DEPLOYER"
    ;;

  record)
    gate_chain
    forge script "$SCRIPT_TARGET" --sig 'record()' --rpc-url "$RPC" --sender "$DEPLOYER"
    if [[ "${PERSIST_DEPLOYMENTS:-0}" == "1" ]]; then
      publish_rows
      say "published-addresses guard"
      python3 script/deploy/preflight/published_addresses_guard.py
    fi
    ;;

  verify)
    gate_chain
    [[ "$REHEARSAL" != "1" ]] || die "verification talks to the explorers; a fork has nothing to verify"
    [[ -n "${ETHERSCAN_API_KEY:-}" ]] || die "ETHERSCAN_API_KEY is not set"
    lines="$(forge script "$SCRIPT_TARGET" --sig 'verifyInputs()' --rpc-url "$RPC" --sender "$DEPLOYER" 2>&1 | grep '^  VERIFY|\|^VERIFY|' | sed 's/^ *//')"
    [[ -n "$lines" ]] || die "the script printed no VERIFY lines"
    fail=0
    while IFS='|' read -r _ name addr source args; do
      say "Etherscan: ${name} ${addr}"
      cargs=()
      [[ "$args" != "0x" ]] && cargs=(--constructor-args "$args")
      forge verify-contract "$addr" "$source" --chain "$CHAIN_ID" --rpc-url "$RPC" --watch "${cargs[@]}" || { echo "Etherscan verification of ${name} did not complete" >&2; fail=1; }
      say "Sourcify: ${name} ${addr}"
      ( unset ETHERSCAN_API_KEY; forge verify-contract "$addr" "$source" --chain "$CHAIN_ID" --verifier sourcify "${cargs[@]}" ) || { echo "Sourcify verification of ${name} did not complete" >&2; fail=1; }
    done <<< "$lines"
    [[ "$fail" == "0" ]] || die "at least one verification did not complete; re-run '$0 verify'"
    ;;

  *)
    echo "usage: $0 plan|deploy|check|verify|record" >&2
    exit 2
    ;;
esac
