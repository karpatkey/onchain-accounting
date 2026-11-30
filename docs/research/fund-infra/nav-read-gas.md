# NAV-read gas on a mainnet fork

Block 26,500,000 (chain 1). EIP-7825 per-tx cap: 16,777,216 gas.
Test: `test/poc/fundconfig/FundConfigNavGas.fork.t.sol`. Data: `gas-nav-read.json`.

Commands:
`FOUNDRY_PROFILE=slow forge test --match-path test/poc/fundconfig/FundConfigNavGas.fork.t.sol -vv` (default-run warm repeat)
`FOUNDRY_PROFILE=slow forge test --match-path test/poc/fundconfig/FundConfigNavGas.fork.t.sol --isolate -vv` (fresh-transaction cold figures)
Result: 7 passed, 0 failed (last run after the review fixes: per-leg filter, strict asset staleness in `fundNav`).

## Method

- **Cold (fresh transaction):** `forge test --isolate` — every top-level call is its own transaction with a fresh access list, so every account, including feeds, is cold. The earlier `vm.cool` numbers were only partially cold: unnamed accounts (feeds, modules, Roles condition-buffer pointers) stayed warm from test setup.
- **Warm:** the identical call repeated immediately in the default run.
- **Production:** `getAccountNav(account, address(0))` on a fresh fork per account. Cold = the `--isolate` run, warm = repeat in the default run.
- A single tx starts cold, so cold is the per-tx figure. Warm applies only to later reads inside the same tx.
- The production block is 26,500,000, not 25,735,412. The NAV proxy `0x54EaD2A1…6214` is absent at 25,735,412. Account values differ from the 25.7M numbers in earlier notes.

## Production accounts: `getAccountNav` today

| Account | Cold gas | Warm gas | Over cap (cold) | Value (USD, 8dp) |
|---|---|---|---|---|
| ACCOUNT_2 | 17,472,950 | 9,521,950 | +695,734 | 58,094,797,709,493 (≈$0.58M) |
| ACCOUNT_9 | 18,078,092 | 9,976,092 | +1,300,876 | 1,698,251,351,540,557 (≈$16.98M) |
| ACCOUNT_10 | 18,924,729 | 10,313,229 | +2,147,513 | 8,112,344,709,219,076 (≈$81.12M) |

No stale price assets, and `quoteAssetStale` is false for all three. All three exceed the cap cold.

## fundNav per type (USDC quote, one fund per row)

| Case | Cold | Warm | Value / stale |
|---|---|---|---|
| Empty fund (no positions) | 4,471 | 2,471 | 0, not stale |
| Morpho, zero balance (N=1) | 328,503 | 135,503 | 0 |
| Morpho, funded (100k USDC) | 566,328 | 247,328 | 100,000 USDC, not stale |
| Aave V3 USDC, funded (100k) | 1,274,011 | 575,511 | 100,000 USDC, not stale |
| Curve gauge, zero balance | 188,339 | 91,839 | 0 |

Aave funded cold is about 1.27M for a single position. Its per-position marginal is much larger than Morpho's. Each priced wallet token or leg costs a `getPriceFeedCount` check (an unregistered asset is skipped and flags the NAV stale instead of reverting the read), a `calculateValue` and a `latestPrice` read, so a stale priced asset flags the NAV stale (`calculateValue` alone surfaces only the quote's staleness). The zero-balance Curve gauge row includes the registration checks of the three 3pool coins the gauge now declares as its principal assets.

## fundNav scaling, zero-balance Morpho positions

| N | Cold | Warm |
|---|---|---|
| 0 | 4,471 | 2,471 |
| 1 | 328,503 | 135,503 |
| 2 | 453,406 | 202,906 |
| 4 | 1,060,782 | 487,782 |
| 8 | 1,715,975 | 793,975 |
| 12 | 2,464,911 | 1,141,911 |

Fits (`gas = a + b·N`), ordinary least squares of the listed points (`fit` in `gas-nav-read.json`). The points are call gas (`vm.lastCallGas`), which excludes the transaction's 21,000 intrinsic gas, so transaction bounds reserve it:

- **Warm, standalone transaction**, N ∈ {1,2,4,8,12}: a ≈ 57,072, b ≈ 91,730 per position. Max N: **182** (16,772,932 including intrinsic at 182; 183 would need 16,864,662).
- **Cold, standalone transaction**, N ∈ {2,4,8,12}: a ≈ 163,574, b ≈ 193,876 per position. Max N: **85** (16,664,034 including intrinsic; 86 would need 16,857,910). N=1 cold (329k) is a first-touch outlier and is excluded. Calldata adds a little more on top.
- **Nested call** (a vault's subscription path calling `fundNav`): EIP-150 forwards at most 63/64 of the gas left, so from a tx at the 16,777,216 cap, after the 21,000 intrinsic, `fundNav` receives at most ⌊63·(16,777,216 − 21,000)/64⌋ = **16,494,400**. Cold max N: **84** (16,449,158); warm: **179**. This is an upper bound: the vault's own mint/deposit work before the call lowers it further.

## CRV staleness control

| Test | Before warp | After +1 day |
|---|---|---|
| CRV held, gauge declared | stale = false | stale = true |
| USDC held, Morpho declared | stale = false | stale = true |

The +1 day warp stales the USDC path too. The held-CRV result therefore does not isolate CRV. The staleness is time-driven: the 24h-heartbeat feeds go stale after a 1-day warp.
`findings-curve-crv.md` §2 is consistent with that, but CRV-specific staleness is not confirmed.

## Subscription: can the NAV be used on subscription?

Verdict: **sync (1) works for small funds only. Async (2) has the same per-tx ceiling. Oracle (3) is the fallback, and is not optimal.**

1. **Sync (NAV computed inside each subscription/redemption tx).**
   - **Gas fit, not a safety verdict.** Called nested from a vault, `fundNav` fits at most **84 cold** Morpho-type positions (179 warm); as a standalone transaction, 85 cold / 182 warm. The subscription tx must still fund the mint/deposit path and the settlement logic on top, so treat these as ceilings with headroom, not budgets.
   - **These measurements establish cost only.** The adapters value LP positions at instantaneous reserves, and the Uniswap V3 adapter reads live `slot0`, so a same-transaction manipulator can skew them. ADR 0017 explicitly requires revisiting LP valuation before NAV is consumed atomically on-chain. Before recommending synchronous settlement: manipulation-resistant LP valuation (ADR 0017's revisit options) or a non-atomic snapshot — a read recorded at its valuation block (on-chain at that block, or off-chain block-pinned and submitted through an authorized/proof-verified snapshot path, `settlement-and-threats.md` §2.3). `fundNav`'s fail-open stipends make it a diagnostic read; settlement must reject incomplete reads.
   - Does not work today for the production accounts: `getAccountNav` is 17.5–18.9M cold for ACCOUNT_2/9/10, all over the cap.
   - Aave-heavy funds reach the cap much sooner: one funded Aave position costs 1.27M cold.
2. **Async (ERC-7540-style, one NAV per settlement tx for a batch).**
   - Batching amortizes the NAV cost across requests. It does not raise the per-tx ceiling, and the settlement tx itself must fit.
   - Needed when the user-paid sync NAV gas per subscription is too high. Not needed when the cap binds, because batching does not help there.
   - Production accounts 2/9/10 still do not fit in one settlement tx.
3. **Oracle (pushed NAV, e.g. ERC-8330 snapshot or keeper-posted value).**
   - Feasible, **not optimal**. Costs: keeper update txs paid on a cadence, plus computing the NAV to post it (off-chain or on-chain).
   - Lags: the price is as old as the last push, which opens NAV-timing arbitrage. Bound it with staleness checks.
   - Fallback when the cap binds (large production accounts).

## fundNav inefficiency (noted, not fixed; fixes in [fundconfig-poc.md § Ideas to improve](fundconfig-poc.md#ideas-to-improve))

- One `NAV_CALCULATOR.calculateValue` call plus one `latestPrice` call per priced leg and per wallet token.
- `_walletTokens` is O(N²).
- `_moduleAt(i)` re-resolves through `REGISTRY.moduleOf` on each pass.
- `_balances` goes through `module.accounting` on each call.

## Caveats

- Failure paths are not uniform. `_balances` calls the adapter directly, with no gas limit or catch, so an adapter-level revert reverts `fundNav`; only the meta-adapter's internal per-instance reads fail open (stipend-capped, reported as empty). Neither path is separately measured.
- [INFERENCE] Price-feed reads likely dominate the production totals; not measured. The per-type costs above are not a production composition.
- Unmeasured: EtherFi, UniswapV3 LP, funded Curve pool/gauge, Aave borrow, and the other meta families. Production composition at 26.5M was not broken down by type.
- The `subscription` verdict uses the fit values and the production totals above. Per-position costs for production mixes are not derived.
