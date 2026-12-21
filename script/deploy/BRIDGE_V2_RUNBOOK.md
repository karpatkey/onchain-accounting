# Bridge v2 — deploy and wiring runbook (one fund, per chain)

Operator flow for putting one fund's bridge v2 escrow and adapters on a chain and wiring its routes in the
spec §9 rollout order (step 2). Read `script/config/bridge-v2/README.md` for the config files and the sources of
every protocol constant. Every command below runs from the repo root with the fund selected via
`BRIDGE_V2_FUND=<name>` (the file `script/config/bridge-v2/funds/<name>.json`).

Who does what, in one line: **the deployer EOA deploys** (permissionless, `--broadcast`); **the fund's governance
Safe signs and executes every wiring batch** (the escrow and adapters are constructor-immutable, so there is no
handover step). Governance must be the FINAL governance (the fund's Safe or timelock) in the fund config.
`WireBridgeV2` output is Safe-only — it refuses to generate batches for any governance that does not answer a
Safe's `getThreshold()`: a timelock cannot sign a Safe batch, and its executor's direct calls would be refused by
`onlyGovernance` (which checks the timelock itself, not the Safe). A timelock governance must schedule the wiring
calls through its own proposal flow instead.

## Step 1 — Deploy per chain

```sh
BRIDGE_V2_FUND=<fund> forge script script/deploy/12_DeployBridgeV2.s.sol \
  --rpc-url <chain rpc> --broadcast --account <deployer account>
PERSIST_DEPLOYMENTS=1 BRIDGE_V2_FUND=<fund> forge script script/deploy/12_DeployBridgeV2.s.sol \
  --rpc-url <chain rpc> --broadcast --account <deployer account>   # the run that WRITES the deployment record
```

- Deploys, through the canonical CREATE2 deployer (0x4e59b44847b379578588920cA78FbF26c0B4956C), one escrow
  (`BridgeEscrowV2`), one CCIP adapter (`CcipBridgeAdapterV2`) and one Stargate adapter
  (`StargateBridgeAdapterV2`), each with salt `keccak256(abi.encode(name, version, fund, block.chainid))` (see
  `DeploySalts`).
- Asserts, for every contract, that the deployed address equals the prediction and that the live bindings match
  the config: `escrow.fund()/governance()/epochLength()`, and each adapter's `adapterId()/escrow()/fund()/
  governance()`.
- **Idempotent**: re-running with the same config deploys nothing and re-asserts. A config change feeds the
  initcode, so the affected predicted addresses MOVE and the run deploys a NEW set — which set moves depends on
  what changed: a `fund`/`governance`/`epochLength` change also moves the ESCROW (its constructor arguments), while
  a router, selector, delay, pool or adapter-code change moves ONLY the adapters. The adapters always bind to the
  escrow from the same run, and the escrow's `registerAdapter` is write-once per id — so adapters deployed after an
  adapter-config change could never be registered on the still-standing escrow. The deploy script refuses that
  state before spending the gas (it checks each adapter id's write-once slot against the freshly predicted
  address); to actually change an adapter's configuration, bump `DeploySalts.BRIDGE_V2_ESCROW` and re-run the
  deploy on EVERY chain, so the fund gets a fresh escrow set whose registrations start empty (the old set is
  orphaned).
- Writes `script/config/deployments/bridge-v2/<fund>/<chainId>.json` only with `PERSIST_DEPLOYMENTS=1` (repo
  convention, one record per fund so several funds can share a chain; the directory is created, so a fresh
  checkout needs no setup); the wiring script reads that record.

Run this on **every** chain of the fund before wiring.

## Step 2 — Wire: destination batches first (phase `destination`)

```sh
BRIDGE_V2_FUND=<fund> BRIDGE_V2_PHASE=destination \
  forge script script/manage/WireBridgeV2.s.sol --rpc-url <chain rpc>
```

Run per chain (every chain of the fund — a chain is usually both a destination and a source). Remote chains are
read through forks; their RPCs resolve from `script/config/chains/<chainId>.json` (the `$ALCHEMY` entries need
`ALCHEMY_API_KEY` in the environment). **Home chain Base (or another OP-stack chain): add `--network ethereum`**
— Foundry refuses cross-family forks from a `base` EVM, while an `ethereum` EVM forks Base fine, and every Base
route reads an Ethereum or Arbitrum end. Emits
`safe-transactions/<chainId>-<fund>-bridge-v2-destination.json`, a Safe batch signed by the fund's governance
Safe, containing, per route ending on that chain (write-once steps only; already-executed steps are skipped):

1. `escrow.registerAdapter` — once per adapter the routes use;
2. `escrow.registerRoute(src, dst, adapterId, asset, destination token)`;
3. `adapter.setTrustedSibling(srcChainId, source adapter)` — the destination's accepted source;
4. `escrow.enableRelease(route)`.

**The script refuses (reverts, writes nothing)** if any preflight fails — fund/governance/epochLength mismatch on
either end (read live through forks of the remote chains), a token without code or unreadable `decimals()`, a
recorded remote adapter that is not a live v2 adapter bound to its chain's escrow, or a write-once slot already
set to a different value (that state cannot be corrected and must be investigated, not papered over).

## Step 3 — Wire: dispatch batches only after the destination batches executed (phase `dispatch`)

After **every** destination batch of the fund has been executed on-chain by its Safe:

```sh
BRIDGE_V2_FUND=<fund> BRIDGE_V2_PHASE=dispatch \
  forge script script/manage/WireBridgeV2.s.sol --rpc-url <chain rpc>
```

Emits `safe-transactions/<chainId>-<fund>-bridge-v2-dispatch.json` per chain, containing, per route starting on
that chain (the step-2 notes apply: the batch forks the destination chain, so on Base add `--network ethereum`
and keep `ALCHEMY_API_KEY` set):

1. `adapter.setTrustedSibling(dstChainId, destination adapter)` — the source's send target;
2. `escrow.registerRoute(src, dst, adapterId, asset, source token)`;
3. `escrow.setDispatchEligible(route, true)` — **LAST**.

**The ordering rule is enforced here, live**: for the dispatch batch, the script forks the destination chain and
re-reads its escrow — the route and asset must already be registered with the expected token, release already
enabled, and the destination adapter's sibling already set to the source adapter. If the destination batch has
not executed yet, the script reverts and writes nothing. Do not sign a dispatch batch before its destination
batch is on-chain.

**When to execute it**: generating the dispatch batch is safe at any time, but executing it starts the counters.
Execute it only at spec §9 step 5, after dealing is suspended, the approval sweep is done and settlement has moved to
the guard (steps 3–4). A dispatch before then puts a transfer in flight while settlement still runs on the old path.

## Signing and executing

- Each batch JSON names `createdFromSafeAddress` = the fund's governance Safe from the fund config; it is
  generated for the Safe Transaction Service / Safe UI of that chain.
- Each chain's batch is signed by that chain's Safe (the fund Safe exists per chain); destination batches of
  different chains are independent of each other, but a chain's dispatch batch depends on the destination batch
  of that route — run all `destination` batches first, then all `dispatch` batches.
- After execution, re-run the script in the same phase: it now emits nothing for fully-wired routes (idempotent)
  and refuses anything inconsistent.

## After wiring (pointers, not this runbook's job)

- Dispatches are fund transactions (`escrow.dispatch{value: fee}`) gated by the FundMandate bridge module and the
  escrow's dispatch eligibility (R9).
- Deliveries that park (finality delay not yet elapsed) are released by ANYONE through `releaseParked(payload)`
  once `dispatchedAt + finalityDelay[source]` passes; watchers per fund and chain surface the park events.
- CCTP (task 6): the deploy script's extension point adds a third adapter; wiring gains the same steps via the
  same phases.
