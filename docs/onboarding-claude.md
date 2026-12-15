# Onboarding (for Claude or a new contributor)

Read this before starting any non-trivial PR in this repo. It gives you the architectural mental model. For implementation details, follow the links into the per-domain docs — don't re-derive them.

This document is descriptive, not prescriptive. Conventions you must follow are in [`/CLAUDE.md`](../CLAUDE.md). How-tos are under [`./howto/`](./howto/).

---

## 1. The product, in one paragraph

This repo provides onchain primitives for portfolio accounting. The single entry point is `NAVCalculator`: given an `account` and a `quoteAsset`, it returns the **net asset value** of that account in that currency. NAV is computed by aggregating positions from a registry of **balance adapters** (each one knows how to read positions from a specific protocol — Aave, Compound V3, Morpho, etc.) and then valuing each position via the **price registry** (Chainlink or custom feeds). A separate **bridge** module (`BridgeEscrow` + per-protocol adapters) handles cross-chain asset movement with an invoice/release flow. There is no tokenized share, no subscribe/redeem; that lives in a layer above this one.

## 2. The four modules

```
NAVCalculator (UUPS upgradeable, AccessControl)
├── inherits Prices  ─┐
└── inherits Balances ─┴── per-asset feeds + per-account adapters
                          │
BridgeEscrow + adapters ───┘  (independent — does not touch NAV/balances; separate concern)
```

| Module | Lives in | One-line job |
|---|---|---|
| **Balances** | `src/balances/` | Registry of balance adapters. Each adapter returns `PositionBalance[]` for an account. |
| **Prices** | `src/prices/` | Per-asset price feeds (Chainlink + custom `ICustomPriceFeed`). Handles staleness + L2 sequencer. |
| **NAV** | `src/nav/` | One contract that extends Prices + Balances, registers assets, and computes NAV. |
| **Bridge** | `src/bridge/` | `BridgeEscrow` holds assets and tracks invoices; per-protocol adapters do the bridging. |

## 3. NAV flow (the load-bearing path)

User calls `NAVCalculator.getAccountNav(account, quoteAsset)`.

```
account, quoteAsset
        │
        ▼
NAVCalculator.getAccountNav
        │
        ▼
for each adapter in getAllAdapters():
    adapter.getAdapterPositions(account, address(0))   ──► PositionBalance[]
        │
        ▼
filter: keep positions whose asset is in the asset registry
        │
        ▼
for each position: lookup price, value = amount × price (sign by isDebt)
        │
        ▼
sum → NAV { value, quoteAsset, timestamp, stalePriceAssets, sequencerDown,
            quoteAssetStale, irregularPriceAssets, quoteAssetIrregular,
            monitorsUnhealthyPriceAssets }
```

Authoritative reference: [`src/balances/BALANCE_ADAPTERS.md`](../src/balances/BALANCE_ADAPTERS.md) §2.

Everything that goes wrong in NAV is one of three things:
1. **The adapter returned the wrong amount or sign.** Check the adapter's `getAdapterPositions` and the `isDebt` flag.
2. **The asset is not registered.** Filtered out silently.
3. **The price feed is stale or wrong.** Check Chainlink heartbeat, custom feed, or sequencer-down state.

## 4. Balance adapters: the framework

Every balance source — wallet ERC20 holdings, Aave supply/borrow, Compound V3, Morpho, Curve, Safety Module, etc. — is a contract that implements `IBalanceAdapter` (in `src/balances/IBalanceAdapter.sol`):

```solidity
function getAdapterPositions(address account, address assetFilter) external view returns (PositionBalance[]);
function getAdapterBalances(address account) external view returns (address[], uint256[], bool[]);
function getAdapterBalanceForAsset(address account, address asset) external view returns (uint256, bool);
function underlyingAssetsSupported() external view returns (address[]);
function supportsInterface(bytes4) external view returns (bool);  // ERC165
```

Returned `PositionBalance` has `amount` always positive + `isDebt` flag, plus `balanceAsset` (the `Asset` metadata — address, symbol, decimals — that `amount` is denominated in), `balanceAdapter` (`address(this)`), a three-level protocol taxonomy of `bytes32` slugs — `protocolBrand` (broadest version-stripped roll-up, e.g. `aave`), `protocolId` (broad ecosystem slug, e.g. `aave-v3`), and `protocolSubId` (specific protocol-product slug, e.g. `aave-v3-lending`, which selects the `positionId` decode schema and is the protocol component of the identity key) — `positionId` (bytes, abi-encoded **static** position anchor — never a per-request id), `positionKind` (enum from `PositionKind.sol`), `isLocked` (bool — `true` for the not-withdrawable portion of a withdrawal queue / cooldown; part of the identity key), and `positionInstanceId` (bytes32 — an OPTIONAL ephemeral per-item coordinate such as a Uniswap V3 NFT id or a withdrawal-request id, `bytes32(0)` otherwise; deliberately excluded from the stable identity key). The adapter does **not** know about prices. See [`docs/howto/position-identity-schema.md`](./howto/position-identity-schema.md) for the full schema.

Adapters live under `src/balances/{BalanceAdapters,MetaBalanceAdapters,AssistedBalanceAdapters}/` (multi-file protocols keep a `<protocol>/` subdir inside the family folder; the interfaces and the `MetaBalanceAdapter` base sit directly in `src/balances/`, while the assisted `AssistedCoordCache` base lives in `AssistedBalanceAdapters/`). A folder typically contains:

- `<Protocol>.sol` — the adapter contract (immutable; the constructor pins everything).
- For multi-instance protocols, a single `<Protocol>MetaBalanceAdapter` covering every instance (ADR 0010) instead of one contract per instance. The active instance set is governed on `NAVCalculator` via `addMetaInstances`/`removeMetaInstances`.

How adapters reach NAV today:
- **Per-chain addresses** — in `04_DeployBalanceAdapters.s.sol`, adapters whose only constructor argument is the NAV proxy are CREATE2-deployed at one address fleet-wide (`_create2NavOnly`); adapters with chain-specific constructor arguments (`MorphoMarketsMeta`, `UniswapV3PoolsMeta`, `FluidVaultsMeta`, `MerklRewards`, the vfat Sickle metas `UniswapV3SicklePoolsMeta` / `UniswapV4SicklePoolsMeta` / `FablesSickleRangesMeta` with their v2 `V3PositionIndex` / `V4PositionIndex` (`positionManager, sickleFactory`) and `FablesRangeIndex` (`sickleFactory`), and the plain `SickleWallet` (`navCalculator, sickleFactory`)) are CREATE2-deployed with `_create2WithArgs`, so their address is shared only where all the arguments are (every index takes the chain's `sickleFactory`, so none is fleet-identical); every other adapter is plain `new` (CREATE), chain- and run-specific (constructor args from `script/config/contracts-deployment-config/balance-adapters/<chainId>.json` for plain adapters and `script/config/contracts-deployment-config/meta-balance-adapters/<chainId>.json` for meta adapters; `04` reads both). Read deployed addresses from `script/config/deployments/<chainId>.json` (`.balanceAdapters.<name>`); do not assume they match across chains.
- **Registration** is done by `06_Configure.s.sol`, which broadcasts directly from the deployer EOA: `addBalanceAdapters(adapters)` for plain adapters and `addMetaBalanceAdapter(adapter, instances)` for meta-adapters, plus `addMetaInstances(adapter, …)/removeMetaInstances` for meta instance set changes (all idempotent).
- **No factory or registry contract exists.** The per-protocol factory pattern (`BalanceAdapterFactoryBase` / `BalanceAdapterRegistry`) in [ADR 0001](./decisions/0001-balance-adapter-factory-pattern.md) is designed but **not yet shipped** — `src/balances/factories/` does not exist.

Read [`src/balances/BALANCE_ADAPTERS.md`](../src/balances/BALANCE_ADAPTERS.md) for the contract-level details and [`./howto/add-balance-adapter.md`](./howto/add-balance-adapter.md) for the end-to-end walkthrough.

## 5. Price feeds

Two flavors:
- **Push oracle** — an `AggregatorV3Interface` contract read directly, registered with a heartbeat for staleness. `PriceType` has three of these, sharing one read path: `Chainlink` (what most assets use), `Redstone`, and `API3`.
- **Custom** — a contract implementing `ICustomPriceFeed` that derives a price (e.g., `sXDAI_CustomPriceFeed` combines the vault's ERC-4626 share rate with the NAV's own xDAI/USD price; `wstETH_CustomPriceFeed` reads `stEthPerToken()` × the NAV's ETH/USD, holding stETH/ETH ≡ 1.0 — it is **pure fundamental, with no market leg**). Used for receipt tokens, LP tokens, and synthetic rates. All custom feeds live under `src/prices/protocols/`. Note that since [ADR 0019](./decisions/0019-nav-sourced-base-price.md) the `base/USD` leg of a derived feed comes from the NAV's own selector, not a hardcoded oracle.

Feeds come in two roles. An asset's **primary** feeds are the only ones NAV prices off — the registry keeps a primary array per asset and selects the freshest healthy entry, falling back to the freshest usable stale one flagged `stale` ([ADR 0029](decisions/0029-staleness-flags-never-changes-value.md)) (every asset configured today carries exactly one) — while **monitor** feeds are used solely for divergence detection: if the primary drifts from the worst monitor past `divergenceToleranceBps`, or (for an asset given a non-zero `pegToleranceBps`) off $1 past that, the asset is flagged `irregular` rather than stale. Per asset the config carries them as `priceFeeds` (primary) and `monitorFeeds` in `nav-config/assets-and-price-feeds/<chainId>.json`.

L2 deployments check `chainlinkL2SequencerUptimeFeed`; if down or in grace period, prices are flagged stale.

Read [`src/prices/PRICE_ADAPTERS.md`](../src/prices/PRICE_ADAPTERS.md) for the full list of custom feeds and [`./howto/add-price-feed.md`](./howto/add-price-feed.md) when adding one.

## 6. Bridge module (separate concern)

`BridgeEscrow` holds assets per chain and tracks **invoices** (BRIDGING → COMPLETED). An authorized account calls `depositAndBridge(destinationChainId, assetSymbol, amount, adapter)`; the escrow creates an invoice, hands tokens to the adapter, and the adapter calls into the underlying bridge protocol (Across, CCIP, CCTP, Stargate, Superchain, Gnosis). On the destination chain, completion calls `releaseByInvoiceId(messagePayload)` which validates a checksum and releases funds. Source-side closure (`markInvoiceCompleted`) is an operator action.

Bridge has its own complete reference: [`src/bridge/BRIDGE_ADAPTERS.md`](../src/bridge/BRIDGE_ADAPTERS.md). It is independent of the balances/prices/NAV stack — a contributor can work on bridge without understanding NAV and vice versa.

## 7. Deployment lifecycle

Deployment is scripted and config-driven. Read [`script/DEPLOYMENT_SUMMARY.md`](../script/DEPLOYMENT_SUMMARY.md), [`script/deploy/README.md`](../script/deploy/README.md), and [`script/config/CONFIG_GUIDE.md`](../script/config/CONFIG_GUIDE.md) for specifics. Skeleton:

The whole flow is **EOA-only** (deployer key + `--broadcast`; no Safe executes deploy/config). The deployer EOA holds admin + MANAGER throughout; the security-council Safe becomes admin only at the end (step 07).

1. `01_DeployImplementations.s.sol` — libraries (PriceFeedLib, NAVRegistryLib) + implementation contracts (NAVCalculator, BridgeEscrow), via EOA CREATE2.
2. `02_DeployProxies.s.sol` — UUPS proxies + atomic initialize + role grants (admin + MANAGER to `chainConfig.admin`/`manager` = the **deployer EOA**; the atomic deployer renounces its own admin).
3. `03_DeployPriceFeeds.s.sol` — deploys per-chain custom price feed adapters; asset registration via `script/manage/RegisterAssets.s.sol`.
4. `04_DeployBalanceAdapters.s.sol` — deploys per-chain balance adapters from `contracts-deployment-config/balance-adapters/<id>.json` (plain) and `contracts-deployment-config/meta-balance-adapters/<id>.json` (meta).
5. `05_DeployBridgeAdapters.s.sol` — deploys per-chain bridge adapters (CCIP, Across, CCTP, Stargate, Superchain, Gnosis).
6. `06_Configure.s.sol` — **EOA broadcast**: add balance adapters to NAV, `addMetaInstances`/`removeMetaInstances` for meta-adapters, authorize bridge adapters on BridgeEscrow (idempotent).
7. `07_TransferAdminToSecurityCouncil.s.sol` — **last:** grants DEFAULT_ADMIN_ROLE + MANAGER to `securityCouncil` on both proxies and renounces the deployer's roles.

Plus one step whose number does not match its position: `08_DeployAssetKindRegistry.s.sol` deploys the per-chain `AssetKindRegistry`, wires both directions of the link to the NAV — `setAssetKindRegistry(registry)` so the NAV can read, `grantRole(MANAGER, registry)` so the facade can write — and classifies every asset in `nav-config/assets-and-price-feeds/<chainId>.json`. It runs **after `02` and before `03`/`RegisterAssets`** (`RegisterAssets` reverts `AssetKindRegistryNotDeployed` without it), and it **must precede `07`**, which gives away the two roles those calls need: `setAssetKindRegistry` is MANAGER-gated and `grantRole` requires `DEFAULT_ADMIN`.

For the operational sequencing see [`script/deploy/README.md`](../script/deploy/README.md) and [`script/DEPLOYMENT_SUMMARY.md`](../script/DEPLOYMENT_SUMMARY.md).

Per-chain configuration is split under `script/config/`: `chains/<chainId>.json` holds chain metadata + role addresses; `contracts-deployment-config/{custom-price-feeds,balance-adapters,meta-balance-adapters,bridge-adapters}/<chainId>.json` holds what to deploy; `nav-config/{assets-and-price-feeds,balance-adapters,meta-balance-adapters}/<chainId>.json` holds what to register on NAV; `deployments/<chainId>.json` holds the resulting deployed addresses. Deployed on 24 chains (see [`script/deploy/DEPLOYED_ADDRESSES.md`](../script/deploy/DEPLOYED_ADDRESSES.md)); the seven chains carrying `nav-config/` entries are Ethereum, Optimism, Gnosis, Polygon, Arbitrum, BSC, and Base.

Adding a new chain or new adapter is a config edit + a single deploy script run; see the `./howto/` guides.

## 7.5. Integration test freshness

The integration tests under `test/integration/` deploy a NAV stack on a forked chain at a pinned block, register every adapter from chain config, and assert exact NAV values for a set of accounts. (Every adapter *except* those declared in `test/integration/undispatched-adapters.json` — adapters that are enabled in deploy config but that the harness's hand-maintained dispatch chain does not resolve, so they are neither deployed nor registered. The declaration is enforced in both directions.) Fork blocks and expected NAVs are stored in `test/integration/accounts.json` — **the per-chain `NAV.<Chain>.integration.fork.t.sol` files are stubs that just point at the JSON**.

When you add an adapter that should appear in an existing test account's NAV, or when you want to add a new test account: edit `accounts.json` and run `script/test/refresh-integration-snapshot.sh`. The script bumps fork blocks, regenerates the expected NAVs, and (if `DEBANK_API_KEY` is set) cross-checks each NAV against Debank's USD total within a configurable tolerance. Tests stay deterministic; the Debank check happens at bump time only.

Full workflow + schema + tolerance triage: [`./howto/refresh-integration-test-blocks.md`](./howto/refresh-integration-test-blocks.md). Design rationale: [`./decisions/0003-integration-test-snapshot-workflow.md`](./decisions/0003-integration-test-snapshot-workflow.md).

## 8. Where to look when something is unclear

| Question | Best file |
|---|---|
| What does this protocol's adapter actually return? | The adapter source under `src/balances/{BalanceAdapters,MetaBalanceAdapters,AssistedBalanceAdapters}/` and its fork test. |
| What is registered on chain X today? | Deployed addresses: `script/config/deployments/<X>.json`. Registered assets: `script/config/nav-config/assets-and-price-feeds/<X>.json`. Balance adapters on NAV: `script/config/nav-config/{balance-adapters,meta-balance-adapters}/<X>.json` (deploy config under `contracts-deployment-config/`). |
| Why is the framework structured this way? | [`./decisions/`](./decisions/) ADRs. |
| How do positions flow into NAV? | [`src/balances/BALANCE_ADAPTERS.md`](../src/balances/BALANCE_ADAPTERS.md) §2 + §6 (`NAVCalculator.getAccountNav` → `PriceFeedLib.computeNav`). |
| Why are the assisted adapters (exit queues, non-enumerable staking pools) mutable while every other adapter is immutable? | [`./decisions/0015-assisted-balance-adapter-family.md`](./decisions/0015-assisted-balance-adapter-family.md) (family) and [`./decisions/0018-assistant-fed-assisted-balance-adapters.md`](./decisions/0018-assistant-fed-assisted-balance-adapters.md) (assistant-fed model; keeper path per ADR 0030). The Aave Safety Module was previously a documented exception (ADR 0002) but is now fully immutable per ADR 0005. |
| Bridge invoice lifecycle? | [`src/bridge/BRIDGE_ADAPTERS.md`](../src/bridge/BRIDGE_ADAPTERS.md). |
| How are integration-test fork blocks and expected NAVs kept current? | [`./howto/refresh-integration-test-blocks.md`](./howto/refresh-integration-test-blocks.md). |

## 9. Conventions and rules

These are not optional. See [`/CLAUDE.md`](../CLAUDE.md) for the canonical list. Highlights:

- Adapters return `PositionBalance` with positive `amount` + `isDebt` flag. Fields include `balanceAsset`, the three-level taxonomy `protocolBrand`/`protocolId`/`protocolSubId` (all bytes32), `positionId` (bytes), `positionKind` (enum from `PositionKind.sol`), `isLocked` (bool — withdrawable-now vs pending; a mutable per-leg attribute, excluded from the identity key), and `positionInstanceId` (bytes32 — optional ephemeral per-item coordinate, excluded from the stable identity key). See `docs/howto/position-identity-schema.md`.
- Adapters are immutable. The documented mutable-storage exception is the **assisted balance-adapter family** (ADR 0015): the exit-queue and non-enumerable staking-pool adapters (ether.fi, StakeWise V3, Nexus Mutual) that cache position *coordinates* only (never amounts) and re-verify ownership per read → under-report only. **That is only the contract-level half: in production the portfolio Safes' roles-modifier allow-list permits these protocol entries only through the assistant contracts, so a position cannot be active un-fed and the cache is *complete by construction*.** Enforced outside this repo — the owner mutators here are permissionless — so don't infer it from the code; the residual risk is a roles change adding a non-assistant path, untripwired here. The family is **assistant-fed (+ ADR 0030 keeper path)** (ADR 0018): `submit`/`remove` are `msg.sender`-keyed (roleless owner path), fed on-chain by an owner Safe that delegatecalls a stateless `BalanceAdapterAssistant`; ADR 0030 adds a `SUBMITTER_ROLE` keeper `submitFor` (admin = Security Council) for positions opened without an Assistant, a proof-of-death `removeFor`, owner `evict`, and a cache-free `previewPositions`. They extend the shared `AssistedCoordCache` base instead of being fully immutable. (Uniswap V3 / PancakeSwap V3 are **not** in this family — their NonfungiblePositionManager is `ERC721Enumerable`, so they are ordinary meta-adapters; ADR 0010.)
- The vfat Sickle adapters (chain 4663; ADRs [0026](./decisions/0026-sickle-held-positions.md) and [0027](./decisions/0027-ownership-validated-position-index.md)) add two more kinds of mutable state, both of which can only omit positions. (a) A write-once, self-validating **pool-key registry** (`IPoolKeyRegistry`) on the V4 and Fables adapters, which stores full `PoolKey` preimages; Fables keys it by its namespaced instance `instanceOf(poolId)`. (b) Standalone **consented v2 indexes** (`V3PositionIndex`, `V4PositionIndex`, `FablesRangeIndex`) of per-(holder, pool) position ids, capped at 64 per bucket. Only the holder, its verified Sickle owner or a filer one of them approved (`setFiler`) can write them. Each adapter re-verifies every entry live and exposes `coverage(account)` for the off-chain settlement gate. Idle tokens left in a Sickle are reported by the stateless plain `SickleWalletBalanceAdapter`.
- Adapters are deployed from the deployer EOA in `04_DeployBalanceAdapters.s.sol` (NAV-only ones by CREATE2 at one fleet-wide address, others by CREATE2 with chain-specific constructor arguments (incl. the multi-argument vfat Sickle metas, `SickleWallet` and the v2 indexes), the rest by plain CREATE) — read addresses per chain from `deployments/<id>.json` `.balanceAdapters.<name>` — and registered by `06_Configure.s.sol` calling `NAVCalculator.addBalanceAdapters` (plain) / `addMetaBalanceAdapter` (meta) directly from the deployer EOA (+ `addMetaInstances`/`removeMetaInstances` for meta-adapters). The factory/registry pattern (ADR 0001) is designed but not yet shipped.
- Tests: every adapter ships with both a unit test and a fork test against a real holder at a pinned block.
- The user merges PRs; we monitor CI and report.
