# CCIP finality evidence (R7) — `CcipBridgeAdapterV2`

Date: 2026-12-17. Rule (spec draft 9 §4 R7): releases follow finalized dispatches. The adapter derives
`releasableAt = dispatchedAt + finalityDelayOf[srcChainId]` for every inbound delivery; this doc records the
per-lane `finalityDelay` the deployment must pass, with evidence.

## Summary

Chainlink's documentation states that CCIP executes a message on the destination only after the source chain's
transaction reaches full finality, **in both directions of every lane and in every CCIP version**:

- CCIP 1.x: "The Committing Decentralized Oracle Network (DON) waits for the block containing the transaction to
  achieve finality", and only then "relays the Merkle root of a batch of finalized messages to the OffRamp contract
  on the destination chain" (source 4).
- CCIP 2.0: "By default, CCIP 2.0 waits for full source-chain finality before validating messages, producing
  attestations, and executing messages on the destination chain" (source 3); "all messages wait for full source
  chain finality before attestation and execution on the destination chain. Faster-Than-Finality (FTF) is an
  opt-in capability" (source 1).
- Faster-than-finality is **opt-in at every layer** (sender `requestedFinalityConfig` in `ExtraArgsV3`, token pool,
  CCVs, executor, receiver), and all layers default to `WAIT_FOR_FINALITY_FLAG` (source 1). Our adapter's message
  carries only `GenericExtraArgsV2`-style extra args (`gasLimit`, `allowOutOfOrderExecution`) — no finality
  override — so a send through it cannot opt into FTF.

[INFERENCE] Therefore every lane this adapter uses should be finality-gated by default. This is documentation
evidence only: the per-lane on-chain configuration was not read (see below). **Decision: the deployment does not
rely on it.** It passes non-zero `finalityDelay` values equal to the Stargate adapter's per-source delays, so the
adapter parks until `dispatchedAt + delay` exactly as Stargate does. If CCIP is finality-gated as documented, a
message usually arrives after that time and releases immediately, so the delay costs nothing in the normal case.

## Per-lane table

"Finality-gated (documented)" = Chainlink's documentation says CCIP executes the message on the destination only
after the source chain's transaction is final; not verified on-chain per lane. `finalityDelay` is the constructor
value for that **source** chain; the values live in `script/config/bridge-v2/` and match the Stargate adapter's.

| Lane (source → destination) | Finality-gated (documented) | Source-chain finality method and time (source 3) | finalityDelay |
| --- | --- | --- | --- |
| Ethereum → Arbitrum | Yes (default, no FTF opt-in) | Ethereum: finality tag, ~12.8 min (v1 docs: 15 min) | same as Stargate (Ethereum) |
| Ethereum → Base | Yes (default, no FTF opt-in) | Ethereum: finality tag, ~12.8 min (v1 docs: 15 min) | same as Stargate (Ethereum) |
| Arbitrum → Base | Yes (default, no FTF opt-in) | Arbitrum: finality tag, 17 min | same as Stargate (Arbitrum) |
| Arbitrum → Ethereum | Yes (default, no FTF opt-in) | Arbitrum: finality tag, 17 min | same as Stargate (Arbitrum) |
| Base → Arbitrum | Yes (default, no FTF opt-in) | Base: finality tag, 18 min | same as Stargate (Base) |
| Base → Ethereum | Yes (default, no FTF opt-in) | Base: finality tag, 18 min | same as Stargate (Base) |

The finality times are estimates (source 3 marks them as such). On Arbitrum and Base, Chainlink's "finality tag"
means the L2 batch is final on L1, not that the fault-proof challenge window has closed. The residual R7 measures
against the challenge window is handled at confirmation (spec §6), not by this delay.

## On-chain lane configuration

- The live lanes into Ethereum from Arbitrum and Base run **OffRamp 2.0.0** (`0x408428bca0e24A25ac8baAc1b70f64AF257717c3`,
  listed by the mainnet Router `getOffRamps()`, 2026-12-17), not the CCIP 1.6 contracts vendored here.
- In CCIP 2.0 the finality knobs (token pool, CCV, executor and receiver `allowedFinalityConfig`) are on-chain and
  default to full finality (source 1); FTF requires every participant to opt in. They were **not read** per lane;
  the non-zero delays above make the adapter independent of them, and the constructor now rejects a zero delay
  outright (the same `ZeroFinalityDelay` floor the Stargate adapter enforces), so 0 can no longer be passed at all.
- Per source 1, the OffRamp treats a receiver that does not declare a finality config (a legacy
  `IAny2EVMMessageReceiver`, as this adapter is) as accepting full finality only.
- For USDC, Chainlink states finality is governed by the CCTP verifier's thresholds.

## Inbound sender encoding (verified on mainnet)

`ccipReceive` authenticates the source with `abi.decode(message.sender, (address))`. The vendored 1.6 `OffRamp`
wraps `sender` in a second `abi.encode`, which would break that decode, so the production encoding was checked
against real executions with `debug_traceTransaction` (call tracer, the `ccipReceive` call's calldata):

- Arbitrum → Ethereum through OffRamp 2.0.0, txs `0x0a7e6ff6a8a05179eb02e5f76129649e23d86e0de0231628f19a72d7f5175ca0`
  and `0x14e7d867faec8d576b56eb2be5fc82e070ebd993238be50faa4743a9092837b0`: `sender` is 32 bytes,
  `abi.encode(address)` (`0x…f0000058000021003e4754dca700c766de7601c2`).
- Solana → Ethereum through OffRamp 1.6.0 (`0x26d3681DfC9E4c8C79cfbf461adec8A21d5d73C5`), tx
  `0x02bc8f779be0660ed8919d7a0c0b22c5add2a0069361265ed6fe43d0840b40a8`: `sender` is the raw 32-byte source address,
  with no second encoding.

## Sources

1. https://docs.chain.link/ccip/concepts/execution-latency/ftf (last updated 2025-05-19): "CCIP 2.0's default
   finality behavior is identical to prior CCIP versions: all messages wait for full source chain finality before
   attestation and execution on the destination chain. Faster-Than-Finality (FTF) is an opt-in capability."
   Layer table: "All layers default to full finality (`WAIT_FOR_FINALITY_FLAG`)"; "If any layer rejects the
   requested mode, the message cannot be sent (revert at `ccipSend`) or cannot be executed".
2. https://docs.chain.link/ccip/concepts/architecture/overview: Finality — "By default, messages sent over CCIP
   wait for full source-chain finality before a verifier will attest, with the threshold defined by a finality tag
   or block depth depending on the blockchain's finality properties." Verify step — "Cross-Chain Verifiers (CCVs)
   watch the source chain independently, wait until the message reaches sufficient finality, and produce signed
   attestations."
3. https://docs.chain.link/ccip/concepts/execution-latency/finality-by-chain: "By default, CCIP 2.0 waits for full
   source-chain finality before validating messages, producing attestations, and executing messages on the
   destination chain." Table: Ethereum — Finality tag — ~12.8 minutes; Arbitrum — Finality tag — 17 minutes;
   Base — Finality tag — 18 minutes.
4. https://docs.chain.link/ccip/v1/ccip-execution-latency (last updated 2025-06-04; architecture of the 1.x
   contracts vendored here): "The Committing Decentralized Oracle Network (DON) waits for the block containing the
   transaction to achieve finality." / "After finality is reached on the source blockchain, the Committing DON
   relays the Merkle root of a batch of finalized messages to the OffRamp contract on the destination chain."
   Table: Ethereum — Finality tag — 15 minutes; Arbitrum — Finality tag — 17 minutes; Base — Finality tag —
   18 minutes.

## Delivery gas limit (`CCIP_DELIVERY_GAS_LIMIT`)

Measured through the real escrow and adapter logic:

- Parked delivery (finalityDelay > 0): **146,511 gas** including call overhead
  (`test/bridge/v2/CcipBridgeAdapterV2.t.sol::test_ccipReceiveWithPositiveDelayParksUntilReleasable`). The base
  stores a two-slot record and emits the payload instead of storing it.
- Parked after a failed immediate release (approve, reverting escrow call, park), base logic only: **182,603 gas**
  (`test/bridge/v2/BridgeAdapterV2.t.sol::test_releaseRevertDuringDeliveryParksInsteadOfRevertingTheCallback`,
  measured ad hoc; not asserted).
- Immediate release on the mainnet fork (real escrow, real token transfer to the fund): **242,116 gas**
  (`test/bridge/v2/fork/CcipBridgeAdapterV2.fork.t.sol::testFork_ccip_dispatchThroughRealRouterAndReceiveOnSimulatedArbitrum`).

`CCIP_DELIVERY_GAS_LIMIT = 500,000` is about twice the largest measurement: it covers heavier escrow states,
Safe recipients and storage growth, and keeps the park-on-revert path (R5: a reverting escrow must park, not
revert the callback) well inside the limit. The parked and immediate tests assert the measured gas fits the
constant, so a regression that pushes either path past the limit fails CI.
