# Price Adapters: Architecture and Integration

This is the price-side counterpart to [`src/balances/BALANCE_ADAPTERS.md`](../balances/BALANCE_ADAPTERS.md). It describes the `Prices` abstract registry, the `ICustomPriceFeed` interface, the existing per-asset custom adapters, and how to add a new one.

> **Naming shorthand used below.** Per-asset feeds are written as `<Asset>_Price` (e.g. `rETH_Price`, `sUSDe_Price`). That is a shorthand, **not** a contract name — the contracts are `<Asset>_CustomPriceFeed` under [`src/prices/protocols/`](protocols/) (so `rETH_Price` is `rETH_CustomPriceFeed.sol`). When you need to grep for one, use the full `_CustomPriceFeed` name.

---

## 1. Overview

The price system gives `NAVCalculator` a price for any asset, in some "USD-like" unit. Each asset can have **multiple registered feeds** for redundancy; on every read, `Prices` picks the **freshest fresh feed** (freshest-wins selector). When no feed is fresh, the freshest *usable* stale feed still supplies the price and the asset is flagged stale: staleness is a flag, it never changes the value ([ADR 0029](../../docs/decisions/0029-staleness-flags-never-changes-value.md)). The price is 0 only when no feed is usable at all.

Four `PriceType` variants are supported:

| `PriceType` | Read path | Notes |
|---|---|---|
| `Chainlink` | `AggregatorV3Interface.latestRoundData()` | On-chain push feed. |
| `Custom` | `ICustomPriceFeed.getLatestPrice()` for price + stale; `latestRoundData()` for freshness timestamp | Custom adapters encode per-feed heartbeat logic internally. |
| `Redstone` | `AggregatorV3Interface.latestRoundData()` | Redstone Classic Push; same read path as Chainlink. |
| `API3` | `AggregatorV3Interface.latestRoundData()` | `Api3ReaderProxyV1` implements `AggregatorV2V3Interface`; only `latestRoundData` is used. |

All are subject to the **L2 sequencer uptime** check when a sequencer feed is set on `Prices`.

**`Prices` is the registry; per-asset custom contracts are the building blocks.**

---

## 2. Price flow: from asset to price

On every `latestPrice(asset)` call, `Prices._selectFeed` (`PriceFeedLib._selectFeedCore`) iterates all registered feeds for the asset and classifies each one ([ADR 0029](../../docs/decisions/0029-staleness-flags-never-changes-value.md)):

1. **Lookup** — `_priceOracles[asset]` is a `PriceFeedConfig[]` array. Reverts with `PriceFeedNotSet` if empty.
2. **Per-feed read** — non-Custom types call `AggregatorV3Interface.latestRoundData()`. Custom feeds call `ICustomPriceFeed.getLatestPrice()` for `(price, internalStale)`, then `latestRoundData()` for `updatedAt`. All calls are wrapped in try/catch. A feed is **unusable** (never selected) if its read reverts, its price is ≤ 0 or out of range, or an API3 answer scales to 0.
3. **Clock-skew normalisation** — `effectiveTime = min(updatedAt, block.timestamp)`. Any feed reporting a future timestamp is clamped to prevent it from systematically winning the freshness race.
4. **Classify** — a usable feed is **fresh** if it is not self-reported stale and `block.timestamp - effectiveTime < cfg.chainlinkHeartbeat`; fresh feeds are counted in `healthyFeedCount`. Otherwise it is **usable-stale**, unless it is a rate-only Custom feed (no timestamp to age) or its `effectiveTime` is at least `MAX_STALE_PRICE_AGE` (7 days, `src/constants.sol`) old, in which case it is unusable.
5. **Rank** — any fresh feed beats any stale one; within a tier a real-timestamp feed beats a rate-only one, then the largest `effectiveTime` wins. Ties go to the feed at the lowest array index.
6. **Result** — a fresh winner returns `stale = false`. A usable-stale winner returns **its price** with `stale = true` and `healthyFeedCount == 0`. Only when no feed is usable does it return `(0, firstFeed.decimals, true)`.
7. **L2 sequencer** — top-level `latestPrice()` ORs in `checkL2SequencerUptime()`: stale if the sequencer is down or within the grace period. The price is kept.
8. **Return** — `(int256 price, uint8 decimals, bool stale, bool irregular)`. `irregular` is the divergence-vs-monitor-feeds signal (`PriceFeedLib.irregularForSelected`, computed from the primary just selected). It still runs on a usable stale price, so a frozen feed drifting from a fresh monitor raises `irregular` alongside `stale`; only an L2 sequencer outage suppresses it. The configured Custom monitors share their primary's base, so when that base is stale they are stale too and no comparison runs; such an asset is in `stalePriceAssets` but not in `monitorsUnhealthyPriceAssets`.

Special case for Custom `updatedAt == 0`: treated as `block.timestamp - 1` (no trackable oracle — the feed is fresh unless it reports itself stale, and yields to any feed with a real timestamp). A rate-only feed that reports itself stale is unusable, because there is no timestamp the 7-day cap could bound. See ADR 0009 for rationale.

### 2.1 `latestPrice(asset)` — top-level flow

```mermaid
flowchart TD
    A([latestPrice<br/>asset]) --> B{_priceOracles<br/>array empty?}
    B -- yes --> ERR1([revert<br/>PriceFeedNotSet])
    B -- no --> C[_selectFeed]
    C --> D{L2 sequencer<br/>uptime check}
    D -- sequencer down<br/>or in grace period --> SEQ[stale = true]
    SEQ --> RET
    D -- ok --> RET([return price, decimals,<br/>stale, irregular])
```

### 2.2 `_selectFeed` — per-feed classification and best-available selection

```mermaid
flowchart TD
    START([_selectFeed]) --> INIT[winnerIdx = none]
    INIT --> LOOP[for each feed i<br/>in _priceOracles]

    LOOP --> TRY{try read feed i}
    TRY -- "failed (revert, no code,<br/>malformed reply, over its gas limit)" --> SKIP[unusable: skip feed i]
    SKIP --> NEXT

    TRY -- ok --> CUSTOM{priceType<br/>== Custom?}

    CUSTOM -- yes --> CG[getLatestPrice<br/>→ price, internalStale]
    CG --> CK1{price ≤ 0?}
    CK1 -- yes --> SKIP
    CK1 -- no --> CLR[latestRoundData<br/>→ updatedAt]
    CLR --> CLAMP

    CUSTOM -- no --> AV3[latestRoundData<br/>→ price, updatedAt]
    AV3 --> CK2{price ≤ 0?}
    CK2 -- yes --> SKIP
    CK2 -- no --> CLAMP

    CLAMP["effectiveTime =<br/>min(updatedAt, block.timestamp)"]
    CLAMP --> STALE_GATE{"internalStale or<br/>age >= heartbeat?"}
    STALE_GATE -- no --> HEALTHY[fresh<br/>healthyFeedCount++]
    STALE_GATE -- yes --> CAP{"rate-only or<br/>age >= 7 days?"}
    CAP -- yes --> SKIP
    CAP -- no --> RANK
    HEALTHY --> RANK{"outranks winner?<br/>fresh > stale, real ts > rate-only,<br/>then larger effectiveTime"}
    RANK -- yes --> UPDATE[winnerIdx = i]
    UPDATE --> NEXT
    RANK -- no --> NEXT[next feed]
    NEXT --> LOOP

    LOOP -- done --> WINNER{any winner?}
    WINNER -- no --> NONE([return price=0<br/>firstFeed.decimals<br/>stale=true])
    WINNER -- yes --> RETURN([return winner price<br/>winner decimals<br/>stale = !winner.fresh])
```

A feed must answer `getLatestPrice()` and `governingFeedFreshness()` with at least two words and `latestRoundData()` with
at least five. A Chainlink, Redstone, API3 or sequencer feed may use 500,000 gas per read (the most expensive live one uses
33k), a Custom feed 3,000,000 (the most expensive live one, NXM, uses 486k), including what it reads from the NAV. Extra data
is ignored; anything else is a failed read, treated like a revert (ADR 0029). Registration refuses a feed whose price read
(`latestRoundData()`, or `getLatestPrice()` for a Custom feed) fails this way, and a Custom feed whose `latestRoundData()`
fails after spending at least 7/8 of its limit. A caller that sends too little gas gets `FeedReadOutOfGas(feed)`, never a
missing price or monitor.

Inside one Custom read, up to 5 burning direct reads of the base (its primaries plus the sequencer feed) still leave the derived
asset priced; a 6th makes it 0 and stale while the base itself still prices. It is one fewer for a Custom feed that itself needs
about 500,000 gas (NXM, wNXM). Keep a base at 4 primaries or fewer (`preflight_config.py` refuses more).

---

## 3. Data structures

### 3.1 PriceFeedConfig (registered config)

Defined in `IPrices`.

| Field | Type | Description |
|---|---|---|
| `priceFeed` | `address` | Chainlink aggregator, API3/Redstone feed address, or custom contract (`ICustomPriceFeed`). |
| `decimals` | `uint8` | Decimals of the returned price. Pinned at registration from the feed itself (for API3 feeds the 18-dec proxy is stored as `decimals = 8`; see §10.3). |
| `priceType` | `PriceType` | Enum `{ Chainlink, Redstone, API3, Custom }`. |
| `chainlinkHeartbeat` | `uint256` | Staleness window in seconds. Required non-zero for all feed types. For **Chainlink / Redstone / API3** feeds: `Prices.sol` checks `block.timestamp − effectiveUpdatedAt >= heartbeat`. For **Custom** feeds: the feed is fresh only if `getLatestPrice().stale` is false **and** `latestRoundData().updatedAt` passes the same heartbeat gate (`updatedAt == 0` is treated as `block.timestamp - 1` so rate-only feeds participate but yield to feeds with a real push timestamp). A feed past its heartbeat still prices, flagged stale, until it is `MAX_STALE_PRICE_AGE` (7 days) old, so every finite primary heartbeat must be below 7 days: registration reverts `HeartbeatNotBelowStaleCap` otherwise (`type(uint256).max` excepted), and the preflight heartbeat guard checks the config. |

### 3.2 Custom feed return shape

`ICustomPriceFeed.getLatestPrice()` returns `(uint256 price, bool stale)`. `price == 0` makes the feed unusable. `stale == true` with a positive price makes it **usable-stale**: it loses to any fresh feed but still supplies the price when none is fresh (ADR 0029). `latestRoundData().updatedAt` is also read for the heartbeat gate, the 7-day cap and the freshness ranking (see §2). A feed returns `(0, true)` only on a **structural** failure (a zero rate, a non-positive answer, a decimals or band violation); when an input is merely stale it returns the computed price with `stale = true`.

---

## 4. Prices contract (registry behavior)

`Prices` is an abstract contract used by NAVCalculator. It maintains:

- **Per-asset feed configs:** `mapping(address => PriceFeedConfig[]) internal _priceOracles`. Each asset has a dynamic array of feeds.
- **L2 sequencer state:** `chainlinkL2SequencerUptimeFeed` and `chainlinkL2SequencerGracePeriod` (default 1 hour, minimum 1 hour enforced on-chain). Set once via `__Prices_init` at NAV initialization; grace period adjustable by MANAGER via `setChainlinkL2SequencerGracePeriod` (floor: `>= 1 hours`).

Internal API (used by NAVCalculator):

- `_addPriceFeed(asset, priceFeed, heartbeat, priceType)` — checks support via `checkPriceOracleSupport`, then **upserts**: if the (asset, feed) pair is already registered it UPDATES `chainlinkHeartbeat` in place and emits `PriceFeedHeartbeatUpdated`; otherwise it reads decimals from the feed and appends a `PriceFeedConfig`. Re-registering with an *identical* heartbeat still reverts `PriceFeedAlreadyRegistered`, and a `priceType` differing from the stored one reverts `PriceFeedTypeImmutable`. Heartbeat must be non-zero.
- `_removePriceFeedAt(asset, index)` — swap-with-last + pop. Reverts with `CannotRemoveLastFeed` when only one feed remains.
- `_removePriceFeed(asset, priceFeed)` — locates feed by address, calls `_removePriceFeedAt`. Reverts with `PriceFeedNotFound` if not registered.
- `_removeAllPriceFeeds(asset)` — `delete _priceOracles[asset]`, used by `unregisterAsset` only.
- `_priceFeedCount(asset)` — returns array length.
- `checkPriceOracleSupport(asset, priceFeed, priceType)` — public; for Custom: ERC165 check, **plus an asset-binding check** — the feed's own `underlyingAssetSupported()` must equal `asset`, else it reverts `CustomFeedAssetMismatch(asset, feed, feedAsset)` — **plus a circularity check** on `INavSourcedPriceFeed.BASE_ASSET()` (see §5.2) — **plus the NAV's own bounded read** of `getLatestPrice()`, and a refusal if `latestRoundData()` fails after burning its gas; for Chainlink/Redstone/API3: rejects `ICustomPriceFeed`-shaped feeds and makes the bounded `latestRoundData()` read. A read that fails reverts `InvalidPriceOracle`, not the feed's own error. The same validator backs `registerAsset`, `addOrModifyPriceFeed` and `addMonitorFeed`, so both checks are enforced everywhere a Custom feed can be attached to an asset — this view is the transaction-free way to pre-flight it.

External view API:

- `getPriceFeedCount(asset)` — number of registered feeds.
- `getPriceFeedAt(asset, index)` — `PriceFeedConfig` at that index (reverts with `PriceFeedIndexOutOfBounds`).
- `getPriceFeeds(asset)` — full array.

`NAVCalculator` exposes `registerAsset(asset, oracle, priceType, heartbeat)` (MANAGER) which combines `_addPriceFeed` with adding the asset to the Balances asset registry. Additional feeds are registered via `addOrModifyPriceFeed(asset, oracle, priceType, heartbeat)`.

---

## 5. ICustomPriceFeed

Every custom feed must implement this interface (and ERC165).

| Method | Purpose |
|---|---|
| `getLatestPrice()` | Returns `(uint256 price, bool stale)`. Price is in `decimals()` precision. Return `(0, true)` on a structural failure; when an input is only stale, return the computed price with `stale = true` (ADR 0029). |
| `latestRoundData()` | Returns `(roundId, answer, startedAt, updatedAt, answeredInRound)` — same shape as Chainlink's `AggregatorV3Interface`. **`Prices.sol` calls this** to obtain `updatedAt` for the heartbeat gate and freshness ranking among surviving Custom feeds. See §5.1 for what to return. |
| `governingFeedFreshness()` | Returns `(uint256 updatedAt, uint256 heartbeat)` for the underlying Chainlink leg that GOVERNS this feed's staleness — the leg with the largest `age/heartbeat` ratio; `(0, 0)` when there is no trackable Chainlink dependency. Read by `NAVCalculator.getPriceData` so the two values are a real, matched pair from one oracle (unlike `latestRoundData().updatedAt`, which is the worst-case timestamp used for *selection* and carries no companion heartbeat). Advisory: it does not on its own determine staleness. |
| `decimals()` | Returns the number of decimals the price is expressed in. Pinned at construction. |
| `underlyingAssetSupported()` | Returns the asset address this feed prices. Single asset per feed (1:1 contract-to-asset). **Checked on-chain at registration:** `registerAsset` / `addOrModifyPriceFeed` / `addMonitorFeed` all read this and revert `CustomFeedAssetMismatch` unless it equals the asset being registered. This is an *admission check, not a runtime invariant* — it is read once, at registration, and never again on any read path. **Back it with an `immutable` pinned in the constructor** (every in-repo feed does): a feed that can change its answer afterwards can break the binding post-registration, and by flipping between registrations one such feed can back two assets. That grants an attacker nothing a hostile feed could not already do by lying in `getLatestPrice()`, but it does mean the 1:1 property holds by feed convention, not by enforcement. |
| `supportsInterface(bytes4)` | Must return `true` for `type(ICustomPriceFeed).interfaceId` and `IERC165`. |

Every custom feed must **additionally** implement `INavSourcedPriceFeed.BASE_ASSET()` — see §5.2. It is deliberately a separate interface: adding a member to `ICustomPriceFeed` would change `type(ICustomPriceFeed).interfaceId` and make every already-deployed feed fail the ERC165 gate.

### 5.0 `BaseCustomPriceFeed` — the "rate × NAV-base/USD" skeleton

Most liquid-staking feeds follow the same shape: read the base asset's USD price from the **NAV's own selector** (`NAVCalculator.getPriceData(baseAsset)` — typically ETH/USD via WETH), apply the staleness gate, multiply by an 18-decimal on-chain exchange rate, and return the result in `NAV_DECIMALS` (8). That boilerplate — the five `ICustomPriceFeed` thunks, the immutables, the constructor validation, and the read/staleness/normalize math — lives once in [`src/prices/BaseCustomPriceFeed.sol`](BaseCustomPriceFeed.sol) (introduced by [ADR 0011](../../docs/decisions/0011-nav-size-and-shared-abstractions.md)); the base/USD read goes through [`src/prices/NavBaseUsdLib.sol`](NavBaseUsdLib.sol).

**Base/USD comes from the NAV, not an embedded Chainlink oracle** ([ADR 0019](../../docs/decisions/0019-nav-sourced-base-price.md)). Sourcing the base term from the same selector the NAV prices the base asset's own position legs with makes it **cancel cleanly** when NAV is quoted in the base — fixing the mixed-feed error where an LST used Chainlink ETH/USD while WETH used API3. **Circularity invariant:** `baseAsset` must be priced by *direct* feeds (Chainlink/API3/Redstone), never by a NAV-sourced custom feed.

A concrete feed extends `BaseCustomPriceFeed`, passes `(underlying, nav, baseAsset)` to the constructor, and implements **only** `_rate()` — the protocol's exchange rate as 18-decimal base-token units per 1 underlying (e.g. ETH per rETH). The base computes `price = rate · base8 / 1e18` (`Math.Rounding.Floor`, `base8` = the NAV-selected base/USD normalized to 8 dp) and marks the price stale, keeping the computed value, when the NAV reports the base **feed** stale (no base feed fresh). It returns `(0, true)` when the NAV has no usable base price or `_rate()` returns 0 ([ADR 0029](../../docs/decisions/0029-staleness-flags-never-changes-value.md)). L2 **sequencer-down alone does not** mark it stale: `NavBaseUsdLib` un-folds `pd.sequencerDown` so custom-priced positions keep their last price during an outage — matching how `computeNav` values direct positions (the top-level `nav.sequencerDown` flag is the sequencer signal). See [ADR 0019](../../docs/decisions/0019-nav-sourced-base-price.md).

**Eleven** feeds extend this base and collapse to ~10–25 LOC each — each supplies an 18-decimal on-chain `_rate()` (`rsETH_Price` also overrides `getLatestPrice` / `latestRoundData` to flag a paused Kelp oracle stale): `rETH_Price`, `cbETH_Price`, `ETHx_Price`, `rsETH_Price`, `ezETH_Price`, `ezETH_L2_Price`, `osToken_Price`, `NXM_Price`, plus the three pure-fundamental ones whose rate needs no oracle at all — `wstETH_Price` (`stEthPerToken()`), `weETH_Price` (`getRate()`) and `eETH_Price` (a constant `1e18`; stETH's primary `stETHFundamental` is a second instance of that contract). Two sibling skeletons cover the other common shapes: **`TwoFeedChainlinkPriceFeed`** ([`src/prices/TwoFeedChainlinkPriceFeed.sol`](TwoFeedChainlinkPriceFeed.sol)), for feeds whose rate comes from a Chainlink-ABI **rate feed** rather than an on-chain call — `asset/base` × the NAV's `base/USD` (`cbETH_L2_Price`, `rsETH_L2_Price`, `weETH_L2_Price`, `wstETH_L2_Price`, `LDO_Price`, `syrupUSDC_L2_Price`, plus the generic `CrossRateCustomPriceFeed` and its named subclasses `stETH_Price` / `OETH_Price` / `lsETH_Price` and the `*CrossRate` monitor feeds) — and **`ERC4626VaultRatePriceFeed`** ([`src/prices/ERC4626VaultRatePriceFeed.sol`](ERC4626VaultRatePriceFeed.sol)), for vault shares priced by `convertToAssets` × the NAV's `base/USD` (`sUSDe_Price`, `sUSDS_Price`, `sXDAI_Price`, `syrupUSDC_Price`, `RWIV_Price`, `sGHO_Price`, `spUSDC_Price`, `spUSDT_Price`, `spETH_Price`, `sDAI_Price`). Only **four** feeds are genuinely bespoke and implement the interface directly: `ETHPlus_Price` (a basket, no single rate leg), `ankrETH_Price` (an inverted rate — `ratio()` is a denominator, so the division is kept last), **`ChainlinkCrossRateCustomPriceFeed`** (below), and **`InvertedChainlinkCustomPriceFeed`** ([`src/prices/protocols/InvertedChainlinkCustomPriceFeed.sol`](protocols/InvertedChainlinkCustomPriceFeed.sol)) — a GENERIC inverter for any Chainlink **`USD / X`** feed, i.e. one quoted the reciprocal of the asset/USD direction every primary here registers. `price = 10**NAV_DECIMALS * 10**feedDecimals / answer`, Floor, **division kept last** for the same reason as `ankrETH_Price`. It is NOT a {INavSourcedPriceFeed} consumer — a `USD / X` pair is already USD-denominated — but it still implements the interface and answers `BASE_ASSET() == address(0)`, because registration probes that selector and **fails closed**. Deployed for mainnet `wARS` (Chainlink `USD / ARS`); note a direct `ARS / USD` feed also exists and sits ~6.4% away, so which reference is authoritative is an operator decision recorded in that feed's config `$comment`. **`ChainlinkCrossRateCustomPriceFeed`** ([`src/prices/protocols/ChainlinkCrossRateCustomPriceFeed.sol`](protocols/ChainlinkCrossRateCustomPriceFeed.sol)) is the `TwoFeedChainlinkPriceFeed` shape with BOTH legs read from Chainlink — `X / B` × `B / USD`, no NAV read, `BASE_ASSET() == address(0)` — for an asset whose NAV base would be itself: mainnet WBTC's monitor (`WBTCCrossRate`, `WBTC / BTC` × `BTC / USD`) cannot use `CrossRateCustomPriceFeed`, because the NAV prices BTC/USD on WBTC and registration rejects that (`CustomFeedBaseCircular`). `updatedAt` is the older leg's; a stale leg carries the price flagged stale (ADR 0029); a non-positive answer, a `decimals()` change on either leg, or a rate outside `[MIN_RATE, MAX_RATE]` returns `(0, true)`.

Conventions:

- **Always favor an existing Chainlink feed for the dollar leg** of the price (e.g., DAI/USD, ETH/USD, USDC/USD). Don't roll your own dollar oracle.
- **Read on-chain rates directly** (wstETH's `stEthPerToken`, rETH's `getExchangeRate`, cbETH's `exchangeRate`, etc.) rather than going through an off-chain oracle when the rate is canonical and cheap.
- **Return `(0, true)` on a structural failure, and the computed price with `stale = true` when an input is only stale** (ADR 0029). Don't revert.
- **All inputs are immutable, including heartbeats.** Pin every Chainlink heartbeat in the constructor as an immutable. New feed = redeploy. No setter, no MANAGER call needed after deployment.

### 5.1 Staleness design for custom feeds

#### How `Prices.sol` uses Custom feeds in the multi-feed model

`Prices.sol` reads `(price, stale)` from `getLatestPrice()`: `price == 0` makes the feed unusable, and `stale == true` means it is not fresh. `latestRoundData()` is then called to obtain `updatedAt`, and the same classification that applies to Chainlink/Redstone/API3 feeds is applied (`effectiveTime = min(updatedAt, block.timestamp)`; fresh if `!stale && block.timestamp - effectiveTime < heartbeat`; otherwise usable-stale until `MAX_STALE_PRICE_AGE`, see §2). A custom feed returning `updatedAt == 0` is treated as `block.timestamp - 1` so it participates but yields to any feed with a real push timestamp (ADR 0009 §rationale).

#### Why `getLatestPrice().stale` is the primary staleness signal

**Multi-feed adapters have multiple Chainlink feeds, each with its own heartbeat.** The correct staleness condition is:

```
stale = block.timestamp − u1 > H1  OR  block.timestamp − u2 > H2
```

`Prices.sol` stores only a single `chainlinkHeartbeat` per asset. There is no single threshold `H` such that `block.timestamp − min(u1, u2) > H` is exactly equivalent to the OR above when `H1 ≠ H2`:

- `H = max(H1, H2)` — misses the faster feed going stale (false negative).
- `H = min(H1, H2)` — flags the slower feed as stale too early (false positive).

Encoding the check inside each adapter's `getLatestPrice()` is the only approach that works correctly for all heartbeat combinations. Each adapter pins its rate leg's heartbeat as an immutable and does the OR check directly, folding in the base/USD leg's staleness from the NAV's own selector (via `NavBaseUsdLib`) rather than pinning a second heartbeat.

Single-rate adapters (e.g. `rETH_Price`, `cbETH_Price`) benefit from the same pattern: the on-chain exchange rate (rETH exchange rate, cbETH exchange rate) has no heartbeat of its own — it updates from protocol interactions — so the only staleness source is the NAV-sourced base/USD leg, whose stale flag the adapter surfaces directly. Checking that in `getLatestPrice()` is natural.

`wstETH_Price` combines `stEthPerToken` (an on-chain rate, no heartbeat) with the **NAV-sourced ETH/USD** base ([ADR 0019](../../docs/decisions/0019-nav-sourced-base-price.md)), holding stETH/ETH at 1.0. Its only heartbeat-bearing leg is therefore the NAV's ETH/USD.

**Register a multi-feed Custom adapter with the slowest underlying leg's heartbeat.** Per the multi-feed model above, `Prices.sol` applies the single registered `chainlinkHeartbeat` to the adapter's `latestRoundData().updatedAt` as a *secondary* gate (after the primary `getLatestPrice().stale` gate). Since `latestRoundData()` surfaces the **slowest** leg's `updatedAt`, the registered heartbeat must be at least that leg's heartbeat — otherwise a tight scalar (e.g. 3600) falsely marks the asset stale whenever the slow leg hasn't ticked within the window (the exact failure a single threshold cannot avoid; see the false-positive/false-negative note above). wstETH and stETH register `heartbeat = 86400` even though both are now single-leg (`stEthPerToken` and a constant `1e18` respectively, each against the NAV's ETH/USD): the value is inherited from when they carried a slow stETH/ETH market leg, and it stays correct for a different reason. A heartbeat LOOSER than the base's own (3600) cannot over-report, because `NavBaseUsdLib` propagates the base asset's staleness verdict regardless — so the primary `getLatestPrice().stale` gate already covers the ETH/USD leg, and the secondary gate simply never binds first. Tightening it to 3600 would only add a redundant blackout window. Registering `type(uint256).max` is an equivalent alternative that disables the secondary gate entirely and delegates staleness fully to the adapter; the finite slowest-leg value is preferred here because it keeps a real NAV-level backstop and is consistent with the other Custom entries. (Note: on the legacy live NAV, whose `ICustomPriceFeed` has no `latestRoundData()`, the heartbeat param is ignored for Custom feeds and staleness is taken solely from `getLatestPrice()`.)

#### Heartbeat in `getLatestPrice()`

Every Chainlink heartbeat used in an adapter's staleness check is pinned as an immutable constructor argument and should match the official value published in the Chainlink registry. Look up heartbeat values at:
- https://data.chain.link/ (UI — search by feed name)
- JSON registry per chain (machine-readable; `heartbeat` field):

| Chain | ChainId | URL |
|---|---|---|
| Ethereum | 1 | https://reference-data-directory.vercel.app/feeds-mainnet.json |
| Arbitrum One | 42161 | https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-arbitrum-1.json |
| Base | 8453 | https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-base-1.json |
| Optimism | 10 | https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-optimism-1.json |
| Polygon | 137 | https://reference-data-directory.vercel.app/feeds-matic-mainnet.json |
| Gnosis | 100 | https://reference-data-directory.vercel.app/feeds-xdai-mainnet.json |
| BNB Chain | 56 | https://reference-data-directory.vercel.app/feeds-bsc-mainnet.json |

#### What `latestRoundData()` must return

`latestRoundData()` is called by `Prices.sol` for `updatedAt` (heartbeat gate + freshness ranking) and is also available to external monitoring tools via the standard Chainlink interface.

| Feed type | `updatedAt` | `answer` |
|---|---|---|
| Single Chainlink feed + on-chain rate | Pass through the Chainlink feed's `updatedAt` directly. The on-chain rate (exchange ratio, DSR chi, etc.) has no heartbeat — it updates with protocol interactions and is never the staleness bottleneck. | Computed price from `getLatestPrice()`. |
| Multiple Chainlink feeds | `min(updatedAt_1, updatedAt_2, …)` — the oldest timestamp across all constituent feeds. This reflects worst-case freshness. | Computed price from `getLatestPrice()`. |
| Indirect oracle (e.g. ETHPlus via Reserve Protocol) | `min(IAsset.lastSave())` across prime basket components — the Reserve Protocol equivalent of `updatedAt`. | Computed price from `getLatestPrice()`. |
| No trackable oracle dependency | `0` (return `(0, 0, 0, 0, 0)`). `Prices.sol` treats this as `block.timestamp - 1` so the feed participates but yields to any feed with a real timestamp. | — |

**Threshold for external callers of multi-feed adapters**: an external caller checking `block.timestamp − updatedAt > H` should use `H = min(H1, H2, …)` — the smallest heartbeat among constituent feeds. Using a larger value can silently miss the faster feed going stale.

**`answer` field**: returns the computed price when healthy, `0` when stale or when underlying prices are invalid (non-positive). This is unchanged by ADR 0029, for external Chainlink-ABI readers; `Prices.sol` reads the price from `getLatestPrice()`, which carries the stale price. Do not infer freshness from a non-zero `answer` alone — always check `updatedAt` or call `getLatestPrice()` directly.

#### The registered `chainlinkHeartbeat` for custom feeds

`_addPriceFeed()` requires a non-zero heartbeat for all feed types. For custom feeds this value is used by `Prices.sol` as the heartbeat gate on `latestRoundData().updatedAt` (alongside `getLatestPrice().stale`), and it must stay below `MAX_STALE_PRICE_AGE` (7 days). Set it to the slowest constituent Chainlink heartbeat for the adapter — i.e. `max(H1, H2, …)` — so the external heartbeat gate does not fire before the internal staleness check would.

For feeds backed by Reserve Protocol (ETHPlus): set this to the slowest Chainlink heartbeat among the basket's underlying feeds — 86 400 s for the current ETH+ basket. Re-evaluate if basket composition changes.

### 5.2 `INavSourcedPriceFeed.BASE_ASSET()` — the circularity gate

A NAV-sourced custom feed prices its asset as `rate × base/USD` and reads the `base/USD` term back out of the **same NAV** — `NavBaseUsdLib.baseUsd(NAV, BASE_ASSET)` → `nav.getPriceData(BASE_ASSET)` (ADR [0019](../../docs/decisions/0019-nav-sourced-base-price.md)). That is safe only while the **circularity invariant** holds: `BASE_ASSET` must be priced by *direct* feeds (Chainlink/API3/Redstone), never by a feed that calls back into the NAV.

`BASE_ASSET` is a constructor argument checked for nothing but ERC20-ness, and for an LST there is no on-chain ground truth for what the base *should* be. So the invariant is enforced at **registration**, the chokepoint the NAV actually controls:

| Feed answers `BASE_ASSET()` … | Registration |
|---|---|
| a value `!= asset` (incl. `address(0)`) | **accepted** |
| `== asset` | reverts `CustomFeedBaseCircular(asset, feed)` |
| not at all / short return / dirty word | reverts `CustomFeedBaseUnreadable(asset, feed)` |

**Every custom feed must answer.** Unreadable is a rejection on purpose — the failure being closed is unbounded recursion, so "the base could not be read" must not collapse into "the base is fine". A feed with **no** NAV dependency declares that by returning `address(0)`; `ETHPlus_CustomPriceFeed` (which prices from the Reserve Protocol basket and never calls back) is the in-repo example. The three shared bases and `ankrETH_CustomPriceFeed` expose it as an `immutable`.

**What the gate does not cover**, deliberately:

- It is an **admission check, not a runtime invariant** — read once at registration, never on a read path (same standing as `underlyingAssetSupported()`). A feed with a *mutable* base can pass and then recurse; back `BASE_ASSET` with an `immutable`.
- It does not catch a **two-hop cycle** (feed for A based on B, feed for B based on A). Detecting that needs an ordering-dependent scan of the registry, which cannot answer reliably — a base with no custom feed today can acquire one tomorrow — so two-hop stays with review and the deploy-time preflight.
- It does not validate that the base is the *right* asset, only that it is not the asset itself. A feed built with `BASE_ASSET = USDC` when it should be WETH still registers cleanly and silently misprices; `ERC4626VaultRatePriceFeed` is the only family with a real constructor check (`baseAsset == vault.asset()`, reverts `BaseAssetMismatch`).

Left uncaught, the failure is quiet: `_selectFeedCore` wraps each custom-feed call in a bare `try`/`catch` with no gas cap, so the recursion burns ~63/64 of the caller's gas and then the healthy feed answers anyway. Measured in `test/prices/CustomFeedBaseCircularity.t.sol`: the same `getPriceData` read costs **50,389 gas** normally and **7,728,753 gas** with one circular feed registered — and returns the correct price both times.

---

## 6. How NAVCalculator uses prices

For each `PositionBalance` returned by an oracle, NAVCalculator:

1. Calls `latestPrice(asset)` on the price registry.
2. Gets `(price, decimals, stale, irregular)`. **`stale` has two independent causes, and they behave differently:**
   - **Feed staleness** — no registered feed for that asset is fresh. Feed selection then returns the freshest usable stale price, the position is valued at it, and the asset is listed in `NAV.stalePriceAssets` ([ADR 0029](../../docs/decisions/0029-staleness-flags-never-changes-value.md)). Only when no feed is usable at all (every read fails, or the last update is at least 7 days old) is `price = 0` and the position summed as a zero-value leg; the asset is still listed.
   - **L2 sequencer down or within grace** — `latestPrice` ORs `checkL2SequencerUptime()` into `stale`, but `price` is **still populated** and positions are **not** zeroed. This cause is surfaced only by the top-level `nav.sequencerDown` flag; it does **not** put the asset in `NAV.stalePriceAssets`, which is built from feed staleness alone (`_selectFeedCore`). See [ADR 0019](../../docs/decisions/0019-nav-sourced-base-price.md) for why zeroing per position during an outage would produce an internally inconsistent NAV.
   - `irregular` is a pricing-**quality** signal, not a validity flag: the primary diverged from its monitors beyond `divergenceToleranceBps`, or (stablecoins) off $1 beyond `pegToleranceBps`. `price` is still populated. It is evaluated on a usable stale price too, so it can be `true` alongside `stale` when a fresh monitor disagrees; only an L2 sequencer outage suppresses it. Diverged assets are listed in `NAV.irregularPriceAssets`.
3. Computes `value = amount × price` (sign by `isDebt`).
4. If `quoteAsset != address(0)`, divides by `latestPrice(quoteAsset)` so NAV is denominated in the quote currency. A stale quote converts at its last usable price (`quoteAssetStale` is set); a quote with no usable price reverts `QuoteAssetUnpriceable(quoteAsset)` rather than returning a USD sum labelled as the quote.

So custom feeds are **building blocks** for value computation. Their staleness flags propagate into `NAV.stalePriceAssets` so callers can decide the right policy — but read `nav.sequencerDown` separately, because a sequencer outage marks prices stale without listing a single asset there.

---

## 7. Implemented custom feeds

All in `src/prices/protocols/`. Pattern is one file per asset; L2-specific variants get a `_L2_` infix. Feeds marked **(base)** below extend `BaseCustomPriceFeed` and implement only `_rate()` (see §5.0); the rest either extend a sibling skeleton (`TwoFeedChainlinkPriceFeed` or `ERC4626VaultRatePriceFeed`, also §5.0) or implement `ICustomPriceFeed` directly.

> **Explorer identity collapses across this whole family — verify bindings by CALLING, not by reading.**
> Every `ERC4626VaultRatePriceFeed` subclass adds nothing but a constructor pass-through, and
> `foundry.toml` sets `bytecode_hash = "none"`, so the metadata hash that would otherwise distinguish
> them is stripped. Measured on mainnet 2026-08-26: `RWIV` and `spUSDC` have **identical 2029-byte
> runtime code differing in exactly 40 bytes** (positions 686–954 — the inlined `VAULT`/`BASE_ASSET`
> immutables, each emitted at two use sites). Explorers mask immutables when matching, so Etherscan,
> Sourcify, Routescan and Blockscout all report **every** feed in this family under whichever name was
> verified first — currently `RWIV_CustomPriceFeed` — and show no constructor arguments.
>
> The source they display is functionally the right code, and the contracts ARE verified. But the
> explorer cannot tell you which vault a given feed is pinned to. To establish that, call
> `underlyingAssetSupported()` (the vault) and `BASE_ASSET()` (the base asset) on the address itself.
> This is a property of the family, not of any one deployment.

### Yield-bearing vault wrappers (rate × base-USD feed)

Mostly stablecoin-denominated, but not exclusively: `spETH_Price` is WETH-denominated and sits here because the mechanism is identical — a vault share rate multiplied by its base asset's USD feed. The heading said "stable wrappers", which made the taxonomy wrong the moment spETH was added.

| Feed | Asset | Underlying inputs |
|---|---|---|
| `sUSDS_Price` | sUSDS | USDS/USD (via NAV) × Sky savings rate |
| `sUSDe_Price` | sUSDe | USDe/USD (via NAV) × Ethena vault share rate |
| `sGHO_Price` | sGHO | GHO/USD (via NAV) × Aave sGHO vault share rate (`convertToAssets`) |
| `sXDAI_Price` | sXDAI | xDAI/USD (via NAV) × Gnosis savings rate (Gnosis Chain only) |
| `syrupUSDC_Price`, `syrupUSDC_L2_Price` | syrupUSDC | USDC/USD (via NAV) × Maple syrup rate |
| `spUSDC_Price` | spUSDC | USDC/USD (via NAV) × Spark Savings vault rate (`convertToAssets`) |
| `spUSDT_Price` | spUSDT | USDT/USD (via NAV) × Spark Savings vault rate. **Registered at heartbeat 90000, not 86400** — USDT/USD is itself registered at 90000 and a derived feed inherits its base's timestamp, so a tighter gate could only manufacture a stale verdict |
| `spETH_Price` | spETH | WETH/USD (via NAV) × Spark Savings vault rate |
| `sDAI_Price` | sDAI | DAI/USD (via NAV) × Sky savings rate |
| `RWIV_Price` | RWIV | USDC/USD (via NAV) × Nexus RWI Vault share rate (`convertToAssets`) |

### Liquid (re)staking tokens

| Feed | Asset | Underlying inputs |
|---|---|---|
| `cbETH_Price` **(base)**, `cbETH_L2_Price` | cbETH | cbETH-per-ETH rate × ETH/USD. **`cbETH_Price` is deployed nowhere** — mainnet cbETH is not held. Retained intentionally: its on-chain `exchangeRate()` is *fundamental*, independent of the Chainlink cbETH/ETH *market* feed `cbETH_L2_Price` composes, so it is the natural monitor feed if mainnet cbETH is ever held. See *Built but intentionally not deployed* below. |
| stETH primary | stETH (Mainnet) | **1.0 × ETH/USD** — a unit-rate `eETH_CustomPriceFeed` (`stETHFundamental`). stETH/ETH is held at 1.0, matching wstETH and eETH. |
| stETH monitor | stETH (Mainnet) | stETH/ETH (Chainlink **market**) × ETH/USD via the generic `CrossRateCustomPriceFeed` (`stETHCrossRate`), alongside the Chainlink stETH/USD monitor — divergence-only, never prices the NAV. |
| `lsETH_Price` | lsETH (Mainnet) | lsETH/ETH (Chainlink) × ETH/USD — thin `CrossRateCustomPriceFeed` subclass |
| `wstETH_Price` | wstETH (Mainnet) | `stEthPerToken` × ETH/USD — pure fundamental: stETH/ETH is held at **1.0** (Lido's redemption invariant), NOT read from a market feed. ETH/USD cancels when NAV is quoted in ETH. Market divergence is surfaced by its monitors, not by moving this price. |
| `wstETH_L2_Price` | wstETH (Arbitrum/Base/Gnosis) | wstETH/ETH rate × ETH/USD |
| `rETH_Price` **(base)** | rETH | `getExchangeRate` × ETH/USD |
| `rsETH_Price` **(base)**, `rsETH_L2_Price` | rsETH | rsETH-per-ETH rate × ETH/USD. **`rsETH_Price` (mainnet) is also stale while Kelp's LRTOracle is paused**: on an rsETH drop beyond its price-change limit the oracle pauses itself without storing the new price, so the rate is frozen at the pre-drop value. The feed resolves the oracle live (`RATE_PROVIDER.rsETHPriceOracle()` → `paused()`) and reports `stale = true` with the price unchanged while it is paused or unreadable (ADR 0029). It keys on the pause bit, so it reads fresh again as soon as Kelp unpauses, even before the price is updated (accepted). **`rsETH_L2_Price` (Arbitrum) is NOT covered (known gap):** its rate feed relays the same stored `rsETHPrice` and was republished unchanged, inside its heartbeat, through the May 2026 pause, so it reads fresh at the frozen rate; an L2 feed cannot read the L1 pause. |
| `eETH_Price` | eETH | eETH-per-ETH × ETH/USD |
| `weETH_Price` | weETH (Mainnet) | **`getRate()` × ETH/USD** — pure fundamental, no Chainlink leg (eETH/ETH held at 1.0). |
| `weETH_L2_Price` | weETH (L2) | weETH/eETH Chainlink rate × ETH/USD (bridged; no on-chain rate available there). |
| `ezETH_Price` **(base)**, `ezETH_L2_Price` **(base)** | ezETH | Renzo reporter rate × ETH/USD. *Removed from config 2026-10-23 (issue #357): ezETH leaves the NAV on 1 and 42161 in the ADR 0029 rollout batch; contracts kept.* |
| `ETHx_Price` **(base)** | ETHx | Stader `StaderStakePoolsManager.getExchangeRate` × ETH/USD |
| `osToken_Price` **(base)** | osETH (Mainnet), osGNO (Gnosis) | StakeWise `OsTokenVaultController.convertToAssets(1e18)` × underlying/USD (ETH/USD for osETH, GNO/USD for osGNO). One generic contract per (osToken, controller, underlying/USD feed) — extensible to any future osToken. Held osTokens are wallet ERC20s reported by `ERC20DefaultBalanceAdapter`. |
| `ankrETH_Price` | ankrETH (Mainnet) | ETH/USD × 1e18 / `ratio()` (ankrETH's `ratio()` is ankrETH-per-ETH, so ETH-per-ankrETH = 1e18/ratio) |
| `InvertedChainlinkCustomPriceFeed` (deployed as `wARS`) | wARS "Peso Argentino" (Mainnet) | `1e8 × 10^feedDecimals / answer` from Chainlink **`USD / ARS`** `0xBb65fa58…` — an INVERTED feed: the oracle is quoted ARS-per-USD, the reciprocal of the asset/USD direction every other primary here uses, so registering it directly would over-report ~2.5 million×. Division kept LAST (the answer is the denominator). Generic over any `USD / X` pair. `BASE_ASSET() == 0` — no NAV dependency. Re-asserts the aggregator's `decimals()` per read (the cached unit is a NUMERATOR here, so a decimals decrease would OVER-report, unlike every sibling feed). NOTE a direct `ARS / USD` feed also exists at `0xE41cD2Dc…`, ~6.4% away; `USD / ARS` is the deliberate operator choice — see that feed's config `$comment`. |
| `ChainlinkCrossRateCustomPriceFeed` (deployed twice as MONITORS: `WBTCCrossRate` and `WBTCCrossRateRedstone`) | WBTC (Mainnet) | Chainlink **`WBTC / BTC`** `0xfdFD9C85…` (or, for `WBTCCrossRateRedstone`, RedStone `WBTC/BTC` `0xD260596f…`) × Chainlink **`BTC / USD`** `0xF4030086…`, both read directly (one `mulDiv`, division last, normalised to 8 dec). WBTC's depeg monitor: its primary `BTC / USD` prices bitcoin, not the token. Generic over any `X / B` × `B / USD` pair. `BASE_ASSET() == 0` — no NAV dependency, so it is registrable where a NAV-sourced cross-rate is circular. `updatedAt` = older leg; each leg aged against its own heartbeat (86400 / 3600, the declared values); re-asserts both legs' `decimals()` per read; rate band 0.01–1.5 BTC (floor lowered from 0.5 on 2026-10-26 so a deep depeg still raises `irregular` instead of dropping both WBTC monitors). |
| `OETH_Price` *(RETIRED 2026-08-12 — contract still deployed, no longer CONFIGURED as a NAV asset; it is still REGISTERED on the live NAV, which this config change does not undo)* | OETH (Mainnet) | OETH/ETH (Chainlink) × ETH/USD — a thin `CrossRateCustomPriceFeed` subclass; Origin OETH rebases ~1:1 to ETH and is priced off the Chainlink OETH/ETH feed |

### Other derived

| Feed | Asset | Notes |
|---|---|---|
| `LDO_Price` | LDO | LDO/ETH (Chainlink) × ETH/USD (via NAV) — thin `TwoFeedChainlinkPriceFeed` subclass |
| `ETHPlus_Price` | ETH+ | **Deployed nowhere** (`"enabled": false`); ETH+ is priced by the Chainlink "Calculated ETH+/USD" feed instead — this 8-dec Custom feed is incompatible with that 18-dec feed (`PriceFeedDecimalsMismatch`). Retained with its disabled config entry as the record of why. See *Built but intentionally not deployed* below. Reserve Protocol RToken. Price = (basketsNeeded / totalSupply) × basketPrice(low). Returns stale if `IBasketHandler.status() != SOUND` (catches IFFY — lagging oracle — as well as DISABLED) or if `block.timestamp − min(IAsset.lastSave()) > RESERVE_PROTOCOL_HEARTBEAT`. `latestRoundData()` returns `updatedAt = min(IAsset.lastSave())` across prime basket components for external observability. |
| `CrossRate_Price` | generic | Generic helper: `asset/base × base/USD` from a Chainlink rate feed × the NAV's base/USD (used when no direct asset/USD feed exists, or to keep a shared feed cancelling — e.g. the `stETHCrossRate` MONITOR instance computes stETH/ETH × ETH/USD — stETH's PRIMARY is the fundamental unit-rate feed, not this) |
| `NXM_Price` **(base)** | NXM, wNXM (Mainnet) | Nexus Mutual RAMM `getInternalPrice()` (ETH-per-NXM, manipulation-resistant TWAP) × ETH/USD. NXM has no external market oracle by design. One instance per priced token: NXM, and wNXM (the 1:1 wrapper a Nexus member can unwrap to NXM, so book value is realizable — matches how aggregators price wNXM). |


### Proof-fed spot: `DeriveCelestiaSpot_Price` (HYPE)

`DeriveCelestiaSpot_CustomPriceFeed` is the one feed here that is **pushed by anyone with a proof**, not read from a
protocol or an oracle. Chainlink has no HYPE/USD feed on Ethereum; every Derive batch blob carries the engine's own
copy of its HYPE spot, stored in the layout of a signed spot item (price, confidence 1e18, timestamp, deadline =
timestamp + 3600). Nobody signed this number, and it equals none of the signed items the public API serves (it is
within a few bp of them). `update(ShareProof first, PriceProof p)`
proves the shares holding that entry against `VAPP.celestiaLastCommitment()` (the same `CelestiaShareProof` the
`DeriveCelestiaAttestedBalanceAdapter` uses; ADR 0031, "A HYPE price from the same batch"), decodes it, and stores
`(price8, t1, epoch)`.

| Property | Value |
|---|---|
| Price | `price18 / 1e10` floored to 8 decimals; zero refused |
| Age | the price's own timestamp t1, never the submit's block: `t1 <= lastOpTimestamp`, `lastOpTimestamp - t1 <= 300 s`, batch at most 30 min old, `t1` strictly newer than the stored price (replay / older-price refusal) |
| `getLatestPrice()` | the stored price; `stale` once `block.timestamp - t1 >= HEARTBEAT` (1 h) and still returns the price (ADR 0029); `(0, true)` before the first update |
| `latestRoundData()` | `updatedAt = startedAt = t1`, never in the future (audit finding M-01); `answer = 0` while stale |
| `governingFeedFreshness()` | `(t1, HEARTBEAT)` |
| `BASE_ASSET()` | `address(0)`: no NAV dependency |
| Register with | `registerAsset(asset, feed, PriceType.Custom, 3600)`: the feed's own heartbeat (ADR 0025) |
| Immutables | VAPP, program key, verifier (all pinned; a rotation makes `update` revert), asset, 16-byte currency name |
| Trust | The batch is the trust: Derive's sequencer authors the blob, as for the balance adapter. The blob is bound to Celestia, **not** to the state root, and its byte layout is reverse engineered from 70 batches (Derive publishes none). The submitter chooses only when to update; the sequencer chooses the price |

Builder and fixtures: `script/test/derive-celestia-price-proof.py`, `test/integration/derive-celestia/spot_*.json`.
Deploy config: `custom-price-feeds/1.json` `DeriveHypeSpot`, `"enabled": false` until ADR 0031's Before acceptance 5
and 5a close (`03` deploys every enabled feed in one run). Enabling it is one change: `"enabled": true` there and this
asset in `nav-config/assets-and-price-feeds/1.json` (preflight refuses an asset whose Custom feed is disabled):

```json
"HYPE": {
  "address": "0x0762365e088Fb8D285b295d782BB7b23690713e2",
  "$kindComment": "The LayerZero HYPE OFT Derive pays out for its HYPE collateral (WithdrawalOutbox.resolveAsset). Priced by DeriveHypeSpot (ADR 0031, 'A HYPE price from the same batch'); Chainlink has no HYPE/USD feed on Ethereum. Stale 3600 s after the price's own timestamp, keeps its last price (ADR 0029).",
  "accrualKind": "None",
  "labels": ["Hyperliquid"],
  "priceFeeds": [{ "type": "Custom", "feed": "DeriveHypeSpot", "heartbeat": 3600 }]
}
```

### Built but intentionally not deployed

Three feeds compile and are tested but are deployed on **no chain**. Two of them (`cbETH_Price`, `ETHPlus_Price`)
keep a reachable-but-never-taken `03_DeployPriceFeeds` branch (`isAdapterEnabled` returns false); the third
(`stETH_Price`) has **no deploy site at all**. This is a recorded choice, not an oversight — do not delete them as
dead code, and do not wire them up without the corresponding held position.

| Feed | Why it is not deployed | Why it is kept |
|---|---|---|
| `cbETH_Price` | Mainnet cbETH is not a held asset, so there is no `cbETH` key in `custom-price-feeds/1.json` and no `nav-config` registration. | It reads `cbETH.exchangeRate()` — a **fundamental** rate — while `cbETH_L2_Price` composes a Chainlink cbETH/ETH **market** feed. Independent sources are exactly what a divergence check needs, so this is the natural **monitor** feed if mainnet cbETH is ever held. `Prices` keeps `_monitorFeeds` strictly separate: "NEVER used to price the NAV; read only to detect divergence", with "exactly one primary feed per asset, with redundancy moved to `_monitorFeeds`". Fundamental primary + market monitor is the shape wstETH and weETH already use. |
| `stETH_Price` | stETH's primary is now the fundamental unit-rate feed, and its market cross-rate monitor is deployed from the **generic** `CrossRateCustomPriceFeed` (the renamed `stETHCrossRate` config block matches that helper's shape), so this named subclass has no remaining deploy site. | It is a zero-override, constructor-only `CrossRateCustomPriceFeed` subclass. Its only remaining dependants are `test/prices/protocols/fork/stETH_CustomPriceFeed.fork.t.sol` and `test/prices/CustomFeedBaseCircularity.t.sol` (`test_realFeedTypesAnswerBaseAsset` instantiates it as the concrete stand-in for the abstract `CrossRateCustomPriceFeed`/`TwoFeedChainlinkPriceFeed` root — it is *not* the circular feed there, which is a `NavSourcedFeed` mock); check both before deleting it. (Not the integration harness — `IntegrationFromConfigBase._deployStEthCrossRate` deliberately builds the generic `CrossRateCustomPriceFeed` so the fork test exercises the bytecode production ships.) |
| `ETHPlus_Price` | Its config entry is `"enabled": false`. ETH+ is priced by the Chainlink "Calculated ETH+/USD" feed registered in `nav-config`; this 8-dec Custom feed cannot co-register with that 18-dec feed (`PriceFeedDecimalsMismatch`). | The disabled entry and its `$comment` are the **record** of why a custom feed did not work for ETH+. Deleting the contract would leave that explanation dangling. |

(`sDAI_CustomPriceFeed` was deleted once — superseded on Gnosis by `sXDAI_CustomPriceFeed`, with mainnet sDAI
unregistered at the time — and has since been **restored**: mainnet sDAI is a registered asset again, so the
feed is live rather than dead code. The deletion was correct when made; it is recorded here so the next reader
checks `script/config/nav-config/assets-and-price-feeds/1.json` before concluding it is unused again.)

**Monitor `*CrossRate` feeds.** `ETHx_CrossRate_Price`, `ezETH_CrossRate_Price`, and `osETH_CrossRate_Price` are thin `CrossRateCustomPriceFeed` subclasses registered as **`monitorFeeds`** for `ETHx` / `ezETH` / `osETH` — they **never price the NAV**. Each is read only to compute `divergenceBps` against its asset's primary on-chain-rate feed (`ETHx_Price` / `ezETH_Price` / `osToken_Price`), all three under a 250 bps divergence tolerance. PR #151 replaced freshest-wins redundancy for these instances with the primary-plus-monitors model, so none of them is a fallback source and none can win a feed selection.

Their rate legs are **not** uniform, and two of the three have been re-sourced since this section was first written — check `custom-price-feeds/1.json` rather than assuming:

| Instance | `asset/ETH` rate leg | Methodology | Detects a market depeg? |
|---|---|---|---|
| `ETHx_CrossRate_Price` | **Chainlink** ETHx/ETH **proxy** (`0xC5f8c4aB…`, 18-dec) — migrated 2026-07-27 off RedStone, which is sunsetting its ETHx feeds; repointed from the raw aggregator to its proxy 2026-07-30 (see below) | market | **Yes** — independent of Stader's rate in source *and* methodology |
| `osETH_CrossRate_Price` | Redstone Classic Push osETH/ETH (`0x66ac817f…`) | market | **Yes** |
| `ezETH_CrossRate_Price` | RedStone multi-feed **`ezETH_FUNDAMENTAL`** (`0x701e83Bd…`, 8-dec) — migrated 2026-07-22 after RedStone sunset the Classic Push ezETH/ETH market feed | **fundamental** | **No** — see below |

**2026-10-23 (issue #357): ezETH is removed from config on mainnet and Arbitrum** (no production client holds it), so neither ezETH monitor below is configured any more; the ADR 0029 rollout unregistered the asset with all its feeds (Ethereum 2026-11-04, Arbitrum 2026-11-25). The paragraph is kept as the record of why ezETH had no working market check.

**2026-11-17 (issue #371): Arbitrum `rsETHCrossRate` is removed.** Chainlink is deprecating the RSETH/ETH market feed it read (`0xb0EA543f…476A`), and no independent market price for rsETH exists on Arbitrum (the only live alternative, an API3 exchange-rate dAPI, repeats the same Kelp rate as the primary). rsETH on Arbitrum is priced by `rsETH_L2` alone (Chainlink rsETH/ETH exchange rate × ETH/USD); its 250 bps `divergenceToleranceBps` stays configured but is inert with no monitor (same as osETH). The config block is deleted rather than set `enabled: false`, so the declared-heartbeat guard does not keep checking a delisted feed. Removed on-chain by a NAV-timelock `removeMonitorFeed` (executed 2026-12-15).

`ezETH`'s monitor is the exception worth knowing: its rate leg is now *fundamental*, so it compares one fundamental rate (RedStone's) against another (Renzo's `RestakeManager`). The **source** is independent; the **methodology** is not. Two fundamental sources agreeing says nothing about market price, so ezETH's 250 bps tolerance cannot fire on the depeg it exists to catch. That gap was closed by adding a SECOND monitor rather than by re-sourcing this one: `ezETHCrossRateMarket` — a generic `CrossRateCustomPriceFeed` over the RedStone Classic Push ezETH/ETH **market** feed (`0xF4a3e183…`, heartbeat 46 800 s, deployed via `_deployCrossRateMonitor`) — is registered alongside it, so ezETH carries two monitors and the market-vs-fundamental comparison exists again. **⚠ As of 2026-10-22 that market feed has not updated since 2026-08-20 (RedStone sunset it), so `ezETHCrossRateMarket` is stale and excluded and the gap is open again; likewise osETH's market monitor `osETHCrossRate` reads a RedStone osETH/ETH feed whose `latestRoundData()` now reverts. Both are now `enabled: false` in config, dropped from the ezETH/osETH `monitorFeeds`, and deregistered on-chain by `MigrateToMonitorFeeds` in the ADR 0029 rollout; replacements are tracked in issue #357.**

> ### 📌 RESOLVED — why ETHx's rate leg is the proxy and not the aggregator
>
> **Do not "simplify" this address to the aggregator it wraps.** Until 2026-07-30 the configured rate leg was `0xC499ec76e2F5ac15e127A352Bc40cF24FC472401` — the raw **access-controlled aggregator** that sits *underneath* the `EACAggregatorProxy`. That made the monitor **undeployable**, not merely blind, and it is believed to have been the root cause of a live deploy blocker.
>
> **The durable lesson: "right pair" and "readable on-chain" are independent properties.** The bad address satisfied every check a config review would run — `description()` is `"ETHx / ETH"`, `decimals()` is 18, and `latestRoundData()` answers a `cast call` — yet **no contract could read it.** Chainlink's `SimpleReadAccessController` grants access when `_user == tx.origin`, which holds for a direct EOA `eth_call` and fails for every contract. Measured on mainnet:
>
> | Probe on the raw aggregator | Result |
> |---|---|
> | `checkEnabled()` | `true` |
> | `hasAccess(<any contract>, "")` | **`false`** |
> | `hasAccess(<EOA / zero addr>, "")` | `true` |
>
> So `OracleArgumentChecks.assertChainlinkOracle` probed `latestRoundData()` inside a `try`, was denied, and the constructor reverted **`NotChainlinkOracle()`** — making **`_deployEthxCrossRate()`** revert during simulation (grep it in `03_DeployPriceFeeds.s.sol` — both its call site and its body). Note it is that **named** deploy function, *not* the generic `_deployCrossRateMonitor`; ETHx does not use the generic helper (its call sites are stETH / rETH / weETH / ezETH / rsETH only). Because `vm.writeJson` side effects are **not** rolled back on revert, the failed run left phantom `customPriceFeeds` addresses in `deployments/1.json` that `04` then collided with — one wrong address cascading into a corrupted deployment record.
>
> **The discriminator is access control, NOT `aggregator()`.** A reverting `aggregator()` proves nothing — every RedStone feed reverts it too (they are not `EACAggregatorProxy`) and all of them are perfectly contract-readable. Probed across every mainnet rate leg, the raw ETHx aggregator was **the only one with an access controller at all**; `stETH/ETH`, `rETH/ETH`, `lsETH/ETH`, `osETH/ETH`, `OETH/ETH` and both ezETH feeds have no `checkEnabled()` and are unconditionally readable.
>
> **How the replacement was established** — sourced, not guessed, from two independent directions: Chainlink's `reference-data-directory` (`name: "ETHx / ETH"`, `proxyAddress: 0xC5f8c4aB…`, `contractAddress: 0xC499ec76…`, `decimals: 18`), and the aggregator's own `AddedAccess(0xc5f8c4ab…)` event at block 20270750 — i.e. the aggregator recording that it granted read access to that proxy. Then proven with four checks, all executable in `test/prices/protocols/fork/ETHx_RateFeedProxy.fork.t.sol`: (1) `aggregator()` returns `0xC499ec76…` — the decisive one, since it proves the proxy sits above *exactly* the aggregator that was configured rather than a same-named different feed; (2) `description()` is `"ETHx / ETH"`; (3) `decimals()` is 18; (4) it is **constructible from a contract context**, which is the property that was actually missing. That test also pins the bug: constructing against the raw aggregator must still revert.
>
> **Note for the finding-#5 deploy-time rate-feed guard:** `description()` was **correct** on the bad address, so a description-based pair assertion would *not* have caught this. Only construction from a contract did. That is one of the two reasons a description assertion cannot be the guard's only check — the other being that RedStone Classic-Push feeds return the bare string `"Redstone Price Feed"`, with no pair at all.

Note also that since [ADR 0019](../../docs/decisions/0019-nav-sourced-base-price.md) the `ETH/USD` leg of all three comes from the NAV's own selector, not a second hardcoded Chainlink feed — so the base term cancels against the primary's, and a divergence reading reduces to rate-vs-rate.

`_L2_` variants exist for assets where the canonical rate lives on L1. They typically read a Chainlink-secured rate feed on the L2 (rather than calling the L1 rate-provider directly) and inherit the L2 sequencer check via `Prices`.

---

## 8. How to create a new custom price feed

Detailed walkthrough lives at [`docs/howto/add-price-feed.md`](../../docs/howto/add-price-feed.md). Quick checklist:

### 8.1 Contract layout

**If your feed is just `rate × base/USD` (the NAV-sourced base times an 18-decimal on-chain rate), extend `BaseCustomPriceFeed` instead** — pass `(underlying, nav, baseAsset)` to its constructor and implement only `_rate()`. The five interface methods, immutables, validation, and staleness/normalize math come for free (see §5.0; e.g. `rETH_CustomPriceFeed`). If the rate comes from a Chainlink-ABI rate feed rather than an on-chain call, extend **`TwoFeedChainlinkPriceFeed`** (pass `(underlying, rateFeed, rateHeartbeat, nav, baseAsset)`; e.g. `weETH_L2_CustomPriceFeed`, or `CrossRateCustomPriceFeed` for a generic cross-rate); if it's an ERC-4626 vault share, extend **`ERC4626VaultRatePriceFeed`** (pass `(vault, nav, baseAsset)`; e.g. `sUSDe_CustomPriceFeed`). The full checklist below applies to bespoke feeds that don't fit any of those shapes (derived multi-feed rates, no single rate leg, an inverted rate, or a non-standard `latestRoundData`).

1. Create `src/prices/protocols/<Asset>_CustomPriceFeed.sol` (`_L2_` infix for L2-specific variants: `<Asset>_L2_CustomPriceFeed.sol`).
2. Implement `ICustomPriceFeed`, `IERC165`, and `INavSourcedPriceFeed` — the last is `BASE_ASSET()` alone, and a bespoke feed with no NAV dependency declares `address public constant override BASE_ASSET = address(0)`. Registration **rejects** a Custom feed that cannot answer it (§5.2); the three shared bases already implement it, so this step only applies to feeds written from scratch.
3. Pin every input as `immutable` in the constructor: token address, dollar-leg Chainlink feed, rate provider, heartbeats.
4. Use `OracleArgumentChecks` (`src/utils/OracleArgumentChecks.sol`) for constructor validation: `assertERC20Address`, `assertChainlinkOracle`, `assertNotZeroNumber`, `assertNonZeroAddress`.
5. In `getLatestPrice`:
   - Read Chainlink leg first; bail out with `(0, true)` if `price <= 0`.
   - Apply heartbeat: if `block.timestamp - updatedAt >= heartbeat`, set `stale = true` and keep computing the price (ADR 0029).
   - Read on-chain rate. If non-positive or out-of-range, return `(0, true)`.
   - Combine and rescale to the target decimals (use `RATIO_DECIMALS` constants when the rate has its own scale).
6. Implement `latestRoundData()` — see §5.1 for what to return. For a single Chainlink dependency: pass through that feed's round data, substituting `answer` with the computed price. For multiple Chainlink feeds: return the tuple with the lowest `updatedAt`, again substituting `answer`.
7. `decimals()` returns the pinned decimals (typically the Chainlink feed's decimals).
8. `underlyingAssetSupported()` returns the token address.
9. Implement `governingFeedFreshness()` — the `(updatedAt, heartbeat)` of the Chainlink leg with the largest `age/heartbeat` ratio, or `(0, 0)` if the feed has no trackable Chainlink dependency.

### 8.2 Tests

- Unit test under `test/prices/protocols/<Asset>_CustomPriceFeed.t.sol` with mocked Chainlink + rate provider:
  - Happy path: known inputs → expected output.
  - Negative Chainlink price → `(0, true)`.
  - Stale heartbeat → `(computed price, true)` — the price is carried, flagged stale (ADR 0029). The NAV decides how long a stale price may be used (`MAX_STALE_PRICE_AGE`).
  - Zero or negative rate → `(0, true)`.
- Fork test under `test/prices/protocols/fork/<Asset>_CustomPriceFeed.fork.t.sol` against the real feed at a pinned block — assert the price is within a reasonable range and not stale.

### 8.3 Registration

Once deployed, register via `NAVCalculator.registerAsset(asset, customFeed, PriceType.Custom, heartbeat)` (MANAGER role). The asset config under `script/config/nav-config/assets-and-price-feeds/<chainId>.json` should hold the asset entry; `script/manage/RegisterAssets.s.sol` reads it and calls `registerAsset` (the first feed) plus `addOrModifyPriceFeed` (any additional feeds). The custom feed contract itself is deployed earlier by `script/deploy/03_DeployPriceFeeds.s.sol`.

---

## 9. Configuration and use

### 9.1 Asset registration

Per-chain asset registration config lives at `script/config/nav-config/assets-and-price-feeds/<chainId>.json`, keyed by asset symbol, each carrying the token `address` and an ordered `priceFeeds[]` array (see [`script/config/CONFIG_GUIDE.md`](../../script/config/CONFIG_GUIDE.md) for the full schema). Each feed entry has a `type` (`Chainlink` / `Redstone` / `API3` / `Custom`), a `heartbeat`, and either an `address` (all types except `Custom`) or a `feed` name (`Custom` only, resolved post-deploy from `script/config/deployments/<chainId>.json` `.customPriceFeeds.<name>`). The `chains/<chainId>.json` file carries only chain metadata and roles — not asset or feed config. For a custom feed, the entry typically looks like:

```json
{
  "wstETH": {
    "address": "0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0",
    "priceFeeds": [
      {
        "type": "Custom",
        "feed": "wstETH",
        "heartbeat": 86400
      }
    ]
  }
}
```

`script/manage/RegisterAssets.s.sol` reads these and registers the first feed through `AssetKindRegistry.registerAsset` — which forwards to `NAVCalculator.registerAsset` in the same transaction, so the asset is registered, classified and labelled atomically — then calls `NAVCalculator.addOrModifyPriceFeed` for any additional ones.

### 9.2 Adding the same asset on multiple chains

Each chain has its own `priceFeed` deployment. L2 variants use `*_L2_Price` so the L1 rate provider isn't called from the wrong chain. Pick the right variant based on where the rate canonically lives.

### 9.3 Updating a feed / adding redundancy

Custom feeds are immutable. To change inputs (e.g., new Chainlink feed address), redeploy the adapter, add it with `NAVCalculator.addOrModifyPriceFeed(asset, newFeed, priceType, heartbeat)` (MANAGER), and remove the old one with `NAVCalculator.removePriceFeed(asset, oldFeed)`. Removal reverts if it would leave the asset with no feeds — add first, then remove.

> **To change only the HEARTBEAT, do not swap feeds.** Call `addOrModifyPriceFeed` with the SAME feed address and the new heartbeat: it updates the registration in place, touching neither the feed address, nor `priceType`, nor decimals, nor array position. Re-registering with an unchanged heartbeat still reverts `PriceFeedAlreadyRegistered`, so the double-registration guard survives. Before this existed the heartbeat was effectively immutable — `removePriceFeed` refuses an asset's last feed and registration refused a duplicate address — and changing one number took a four-transaction mirror swap that briefly put an unaudited pass-through contract in the pricing path.

To add a second (or third) feed for redundancy without removing the existing one, just call `addOrModifyPriceFeed`. Both feeds participate in the freshest-wins selection from that point on.

---

## 10. Discovering and verifying feed addresses

All known feed addresses are catalogued in [`script/config/price-feeds-catalogue.json`](../../script/config/price-feeds-catalogue.json), organised by chain → token → provider. The sections below describe how to look up and verify addresses from each provider.

### 10.1 Chainlink

Chainlink maintains a public reference directory for all deployed AggregatorV3 feeds.

**Reference data directory (JSON API):**

```
# Ethereum Mainnet
https://reference-data-directory.vercel.app/feeds-mainnet.json

# Arbitrum
https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-arbitrum-1.json

# Optimism
https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-optimism-1.json

# Base
https://reference-data-directory.vercel.app/feeds-ethereum-mainnet-base-1.json

# Polygon
https://reference-data-directory.vercel.app/feeds-matic-mainnet.json

# BNB Chain
https://reference-data-directory.vercel.app/feeds-bsc-mainnet.json

# Gnosis
https://reference-data-directory.vercel.app/feeds-xdai-mainnet.json
```

Each JSON entry contains `contractAddress`, `name` (e.g. `"ETH / USD"`), `decimals`, and `heartbeat`. The same addresses are browseable at [docs.chain.link/data-feeds/price-feeds/addresses](https://docs.chain.link/data-feeds/price-feeds/addresses).

**Decimals:** 8 for all USD-denominated feeds (standard). A handful of Chainlink feeds return 18 decimals (e.g. the ETH+/USD feed at `0x66Ab9003...`) — these cannot be registered directly as `PriceType.Chainlink` alongside 8-dec feeds because `PriceFeedLib.addFeed` enforces decimal consistency across all feeds for an asset (reverts `PriceFeedDecimalsMismatch`). Note: `PriceType.API3` feeds also return 18 decimals from the proxy but are normalised to 8-dec automatically by `PriceFeedLib` — see §10.3.

### 10.2 Redstone Classic Push

Redstone Classic Push feeds implement `AggregatorV3Interface` and are updated by Redstone's relayer on-chain (same model as Chainlink). The full list is browseable at [app.redstone.finance/push-feeds](https://app.redstone.finance/push-feeds) (requires JavaScript rendering).

**Deployment manifests:** The canonical source is the private `redstone-monorepo-priv` repository. If you need feeds not listed in the catalogue, contact Redstone via [Discord](https://discord.gg/redstone) or check the app.

**Verified addresses in the catalogue:**

| Feed | Chain | Address | Contract name |
|---|---|---|---|
| weETH/USD | 1 | `0x0c2c7ded01ccdfab16f04aff82af766b23d6be0a` | `MergedAdapterWithRoundsWeethV1` |
| ETHx/USD | 1 | `0x1ba0c3c2db83b34961dfa683038e11852f57920a` | `PriceFeedStaderEthxWithoutRoundsV3` |

**Decimals:** 8. **Heartbeat:** varies per feed.

**Adding new Redstone addresses:** Browse the app or ask Redstone directly, then add the entry under the relevant chain → token in `price-feeds-catalogue.json` with `"Redstone": { "address": "0x...", "pair": "...", "decimals": 8, "heartbeat": <seconds> }`.

### 10.3 API3 dAPI communal proxies

API3 dAPIs use a deterministic CREATE2 factory. The communal `Api3ReaderProxyV1` proxy address depends only on the dAPI name (`bytes32`) — it is the **same address on every chain** where the factory is deployed.

**Factory (same on all chains):** `0x1Fe170311Cb13e3bfB96DeC8FAadcf97BF843381`

**Compute an address:**

```js
// npm install @api3/contracts
const { computeCommunalApi3ReaderProxyV1Address } = require('@api3/contracts');

// Example — same result for chainId 1, 42161, 8453, 10, 56, 100, 137
const proxy = computeCommunalApi3ReaderProxyV1Address(1, 'ETH/USD');
// → 0x5b0cf2b36a65a6BB085D501B971e4c102B9Cd473
```

**Or call the factory on-chain:**

```solidity
IApi3ReaderProxyV1Factory(0x1Fe170311Cb13e3bfB96DeC8FAadcf97BF843381)
    .computeApi3ReaderProxyV1Address(
        bytes32("ETH/USD"),  // right-padded dAPI name
        1,                   // dappId = 1 for communal proxies
        ""                   // empty metadata
    );
```

**Critical caveat:** A computed address is where the proxy *would* be deployed. It must actually be deployed before `latestRoundData()` responds. Verify via the [API3 Market](https://market.api3.org) (select chain + dAPI → "Skip OEV Rewards") or call `latestRoundData()` on-chain and check for revert.

**Decimals:** All API3 communal proxies return **18 decimals** — this is a protocol-level invariant of the communal proxy factory, not a per-feed choice. `PriceFeedLib` handles the scaling automatically: at registration time it asserts `decimals() == 18` (reverts `InvalidPriceOracle` otherwise) and stores `decimals = 8` in `PriceFeedConfig`; at read time it divides the raw 18-dec answer by `1e10` before returning it. Callers always receive 8-decimal USD prices, consistent with Chainlink and Redstone feeds.

**Default heartbeat:** 86 400 s (24 h) for managed feeds with 1 % deviation threshold.

**Registering an API3 feed:**

```solidity
// priceType = PriceType.API3; heartbeat = 86400 (confirm on the Market page first)
nav.addOrModifyPriceFeed(asset, proxyAddress, IPrices.PriceType.API3, 86400);
// The proxy must return 18 decimals; non-18-dec proxies revert with InvalidPriceOracle.
```

**Browse available dAPIs:** [market.api3.org](https://market.api3.org)

### 10.4 Verifying feed liveness

A computed API3 address (or any new feed address) must be verified as live before being added to the catalogue or registered on-chain. Use `cast call` from Foundry:

```bash
# Returns 5 values → feed is deployed and responding.
# Reverts with no output → proxy not deployed on this chain.
cast call --rpc-url $RPC_URL $PROXY_ADDRESS \
  "latestRoundData()(uint80,int256,uint256,uint256,uint80)"
```

**Example — ETH/USD on Ethereum mainnet:**

```bash
cast call \
  --rpc-url https://eth-mainnet.g.alchemy.com/v2/$ALCHEMY_KEY \
  0x5b0cf2b36a65a6BB085D501B971e4c102B9Cd473 \
  "latestRoundData()(uint80,int256,uint256,uint256,uint80)"
# 18446744073709557506 325032000000000000000 1747917359 1747917359 18446744073709557506
# ↑ Five values returned — proxy is live.
```

**Interpreting the result:**

| Result | Meaning |
|---|---|
| Five integers printed | Feed is deployed and responding — note `updatedAt` (4th value) to check recency. |
| `(no output)` / revert | Proxy not deployed on this chain — `"deployed": false` in the catalogue. |

**Check multiple chains in parallel** (replace `$RPC_*` with your RPC env vars):

```bash
ADDR=0x5b0cf2b36a65a6BB085D501B971e4c102B9Cd473
SIG="latestRoundData()(uint80,int256,uint256,uint256,uint80)"

for rpc in $RPC_MAINNET $RPC_ARBITRUM $RPC_BASE $RPC_OPTIMISM $RPC_GNOSIS $RPC_BSC $RPC_POLYGON; do
  echo -n "$rpc → "
  cast call --rpc-url $rpc $ADDR "$SIG" 2>&1 | head -1
done
```

**After checking, update the catalogue.** In `script/config/price-feeds-catalogue.json`, set `"deployed": true` or `"deployed": false` on each API3 entry. Update `_meta.api3_liveness_checked` to today's date. Re-run this check whenever:
- a new chain is added to the catalogue,
- a new dAPI name is added, or
- more than ~6 months have passed (API3 deploys proxies progressively and a previously undeployed address may have become live).

This same `cast call` pattern works for Chainlink and Redstone feeds — if the call reverts, the feed is not deployed on that chain.

---

## 11. Quick reference

- **Interface:** `src/prices/ICustomPriceFeed.sol`
- **Registry:** `src/prices/Prices.sol` and `src/prices/IPrices.sol`
- **Feed configs:** `_priceOracles[asset]` → `PriceFeedConfig[]` (use `getPriceFeedAt`, `getPriceFeedCount`, `getPriceFeeds` to read)
- **Existing feeds:** `src/prices/protocols/`
- **Feed address catalogue:** [`script/config/price-feeds-catalogue.json`](../../script/config/price-feeds-catalogue.json)
- **Walkthrough:** [`docs/howto/add-price-feed.md`](../../docs/howto/add-price-feed.md)
- **Design rationale:** [`docs/decisions/0009-multi-feed-price-redundancy.md`](../../docs/decisions/0009-multi-feed-price-redundancy.md)
- **Cross-reference:** [`src/balances/BALANCE_ADAPTERS.md`](../balances/BALANCE_ADAPTERS.md) (balance side of the same architecture)
