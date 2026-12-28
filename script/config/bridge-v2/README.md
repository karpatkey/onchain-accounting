# Bridge v2 configuration (`script/config/bridge-v2/`)

Per-chain protocol constants and per-fund topology for the bridge v2 deploy and wiring scripts
(`script/deploy/12_DeployBridgeV2.s.sol`, `script/manage/WireBridgeV2.s.sol`). See
`script/deploy/BRIDGE_V2_RUNBOOK.md` for the operator flow and `script/config/README.md` for the rest of the
config layout.

## Files

| File | Read by | Contents |
|---|---|---|
| `<chainId>.json` | 12_DeployBridgeV2 (constructor arguments) | CCIP router + chain selector/finality-delay lanes, LayerZero endpoint, Stargate endpoint/eid/delay lanes and local token → pool map |
| `funds/<name>.json` | both scripts | fund, governance, epochLength, enabled chains, routes as (srcChainId, dstChainId, adapter, asset, srcToken, dstToken) |
| `script/config/deployments/bridge-v2/<fund>/<chainId>.json` | WireBridgeV2 | deployed escrow + adapter addresses for one fund on one chain, written by 06 with `PERSIST_DEPLOYMENTS=1` (one record per fund, so several funds can share a chain) |

## Values and their sources (all verified 2026-12-17)

**CCIP routers** (repo `contracts-deployment-config/bridge-adapters/<chainId>.json`; on-chain
`Router.typeAndVersion()` = `Router 1.2.0`; Chainlink CCIP directory):

| Chain | Router |
|---|---|
| 1 | `0x80226fc0Ee2b096224EeAc085Bb9a8cba1146f7D` |
| 42161 | `0x141fa059441E0ca23ce184B6A78bafD2A517DdE8` |
| 8453 | `0x881e3A65B4d4a04dD529061dd0071cf975F58bCD` |

**CCIP chain selectors** (Chainlink CCIP directory; verified on-chain via `router.isChainSupported(selector)` for
every lane in use — Ethereum→Arbitrum/Base, Arbitrum→Ethereum/Base, Base→Ethereum/Arbitrum all `true`):

| Chain | Selector |
|---|---|
| 1 | `5009297550715157269` |
| 42161 | `4949039107694359620` |
| 8453 | `15971525489660198786` |

**LayerZero endpoint** `0x1a44076050125825900e736c501f859c50fE728c` — the same address on all three chains
(repo bridge-adapter configs; verified by `eth_getCode` on mainnet, Arbitrum and Base). **Eids** from LayerZero's
endpoint-id table, verified on-chain via `endpoint.eid()`: Ethereum `30101`, Arbitrum `30110`, Base `30184`.

**Stargate pools** (Stargate V2 deployment artifacts / stargate.finance; verified on-chain via `pool.token()`):

| Chain | Local token | Pool |
|---|---|---|
| 1 | USDC `0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48` | `0xc026395860Db2d07ee33e05fE50ed7bD583189C7` |
| 42161 | USDC `0xaf88d065e77c8cc2239327c5edb3a432268e5831` | `0xe8CDF27AcD73a434D661C84887215F7598e7d0d3` |
| 8453 | USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` | `0x27a16dc786820B16E5c9028b75B99F6f604b5d26` |

All three pools hold Circle's native USDC (on Arbitrum `0xaf88d065e77c8cC2239327C5EDb3A432268e5831`, symbol `USDC`,
read on-chain from the pool's `token()` 2026-12-17; bridged USDC.e is a different token, `0xFF970A61A04b1cA14834A43f5dE4533eBDDB5CC8`),
the same token CCIP delivers, so both adapters register the same local token for the USDC asset on each chain.

**Finality delays** (seconds, per SOURCE chain — R7; a delivery parks until `dispatchedAt + delay[source]`):

| Source chain | Delay | Basis |
|---|---|---|
| 1 | 900 | Ethereum finality ~12.8 min (Chainlink docs); covers the mainnet USDC pool's 15 confirmations read 2026-12-15 (owner-controlled, so rounded up) |
| 42161 | 1800 | Arbitrum finality ~17 min (Chainlink docs), rounded up to a half hour |
| 8453 | 1800 | Base finality ~18 min (Chainlink docs), rounded up to a half hour |

**CCIP delays equal the Stargate delays per source, deliberately.** The Stargate delay must exist because the
pool's LayerZero confirmations are owner-controlled and not ours to set. CCIP's lanes are documented as
finality-gated by construction (all layers default to full source finality; FTF is opt-in at every layer and our
messages do not opt in — `src/bridge/v2/adapters/CCIP_FINALITY.md`), so a delay of 0 would be justified by
documentation alone. The deployment still carries the same conservative per-source delay as Stargate because
that evidence is **documentation-only** (no on-chain per-lane finality knob to read or enforce), and a
documentation change cannot retroactively extend a delay baked into a deployed adapter.

**Fund tokens** (`funds/*.json`): Circle USDC contract addresses (mainnet, Arbitrum native, Base native) plus the
pool tokens above.
