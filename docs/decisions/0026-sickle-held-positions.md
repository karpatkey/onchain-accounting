# 0026 — Adapters may report positions held by an account's vfat Sickle, admitted by a two-way check

- Status: proposed

## Context

Every balance adapter in this repo so far answers one question: *what does `account` itself hold?* That
assumption is wired into the family — `MetaBalanceAdapter._positionsForInstances` passes the queried
`account` straight through to `_instancePositions`, and `NAVCalculator` is strictly account-scoped
(`getAccountNav(account, quote)`; there is no sub-account aggregation anywhere in its surface).

KPK's three index vaults on Robinhood Chain (chain id 4663) break that assumption. They route
concentrated liquidity through [vfat](https://vfat.io), whose deposit path moves the portfolio's tokens
out of the Avatar Safe into that Safe's **Sickle** — a per-owner proxy the vfat `SickleFactory` deploys —
and the Sickle is what ends up owning the LP position. An adapter that only inspected `account` reports
**zero** for a fully deployed portfolio, and the NAV *fails open*: `PriceFeedLib._getAdapterPositions`
reads an adapter revert as "nothing to report" and an unregistered leg is dropped silently, so the
failure mode is a confidently wrong number, not an error.

MEASURED (chain 4663, block 90,186,157, 16 Oct 2026): the kRHUSD Avatar Safe
`0x01F18eadd996e41235A9155Ec9aF5878c6ED6294` holds its entire working book through Sickle
`0x6f94B45B68d9d446706436eB9D55E3a600a723Ba`; `SickleFactory.sickles(avatar)` returns that Sickle and
`Sickle.owner()` returns that Avatar.

The nearest precedent in this repo is `GearboxV3CreditAccountsMetaBalanceAdapter`, which values positions
held by a separate factory-created contract. It does **not** resolve that contract from the account: the
Credit Account is the governed instance coordinate, curated by `MANAGER`, and the adapter then checks
ownership in the other direction (`creditAccountInfo(ca).borrower == account`, else empty). That shape was
considered here and rejected — see below.

## Decision

Introduce `SickleHeldPositions` (`src/balances/MetaBalanceAdapters/vfat/`), an abstract mixin over
`MetaBalanceAdapter`. A Sickle-aware adapter implements `_holderPositions(holder, instance, assetFilter)`
instead of `_instancePositions`; the mixin calls it once for the account and once for the account's
admitted Sickle, and concatenates. *(Amended 2026-12-09: the hook now takes a `budget` and the two calls
share one per-instance budget, Sickle first; see the amendment.)*

**An address is admitted as a second holder only when both immutable vfat contracts agree, in both
directions:**

    SICKLE_FACTORY.sickles(account) == sickle   AND   ISickle(sickle).owner() == account

The forward map alone would make the factory a single point of authority over what an account appears to
own. The reverse attestation alone would admit any contract that returns the right address. Together they
have no third-party-reachable satisfying assignment for an account that does not own that Sickle:
deploying a Sickle, transferring an NFT into someone else's Sickle, or calling anything on either contract
moves neither read.

Both reads are bounded `StaticCallLib` probes and **fail open to "no second holder"** — no Sickle, a
factory that does not answer, a mismatched owner, and an address with no code all resolve to
`address(0)`. The direction of that failure is the family's: an unresolvable Sickle **under-reports**. The
alternative is not "report an error": resolution runs inside every instance's frame, so a revert there would
make `MetaBalanceAdapter`'s per-instance `catch` drop each instance's legs for **both** holders, the
account's own positions included. *(Corrected 2026-12-09: this paragraph previously said the alternative
was "price the whole fund at zero". A revert drops the affected instances, not the fund.)*

**Isolation stays the base's.** Both holder reads happen inside one `_instancePositions` frame, so the
per-instance `try`/`catch` and the `GasStipendLib` exhaustion classification apply to the pair exactly as
they do for every single-holder adapter. The fan-out is not widened and no shared code changes shape; the
only edit to an existing contract is one `virtual` keyword on
`UniswapV3PoolsMetaBalanceAdapter._instancePositions`, so the Sickle variant reuses that valuation rather
than copying it. *(Superseded 2026-12-09: that `virtual` was reverted and the base V3 adapter is
byte-identical to `main`; the V3 Sickle adapter no longer subclasses it. See the amendment.)*

### Why not the Gearbox shape (Sickle as a governed instance)

It would need no new pattern, but it costs a `MANAGER` transaction per vault and per re-deployment, and it
puts the instance set — the thing the NAV reads on every single call — in the path of an operational event
that happens without warning. It also does not fit the coordinate: the governed instance here is the
**pool**, shared across vaults, while the Sickle is per-account. Encoding `(pool, holder)` pairs would
multiply the governed set by the number of funds and make every new fund a NAV governance action before
its first deposit could be priced.

## Consequences

**Positive**

- A portfolio whose positions sit behind a vfat Sickle is priced correctly, with no NAV configuration per
  fund and no privileged key in the read path. *(Narrowed 2026-12-09: what is priced is every **filed**
  position in a **governed** pool, up to the per-instance budget. These three adapters never priced the
  plain tokens a Sickle holds; `SickleWalletBalanceAdapter` now covers those for NAV-registered assets. See
  the amendment.)*
- The admission rule is a two-line check a reviewer can evaluate in isolation, and it is testable without
  a fork (both contracts are mockable).
- The mixin is protocol-agnostic. Three adapters use it today (Uniswap V3, Uniswap V4, Fables); a fourth
  venue is a subclass, not a new pattern.

**Negative**

- This is the first place in the repo where `getAccountNav(A)` can include value an address other than `A`
  holds. That is a real widening of what an adapter is allowed to say, and it rests on the correctness of
  two vfat reads. If vfat ever ships a factory whose `sickles` mapping is writable by its owner, the
  forward half of the check degrades to "the factory says so" and only the `owner()` attestation remains.
- Two extra staticcalls per instance. A `view` adapter has nowhere to cache the resolution, so it repeats
  for every instance in the governed set; both calls hit the same two addresses, so only the first pays
  cold-account pricing.
- Per-(holder, instance) isolation, which the original chain-4663 build had, is deliberately **not**
  carried over: a reverting instance now costs that instance's legs for both holders rather than for one.
  The narrower boundary is the one every other adapter in this repo lives with, and the case it protected
  against (a hostile pool reverting only for the Sickle) is defended at its source in the Fables adapter
  instead.

## Amendment — PR #353 review (2026-12-09)

### One budget per instance, shared by both holders

`SickleHeldPositions` now bounds each instance's walk at `INSTANCE_BUDGET = 64` entries in total, summed
over both holders.

- The hook is `_holderPositions(holder, instance, assetFilter, budget)`, returning `(rows, walked, valued)`.
- `_walkInstance` reads the **Sickle first** with the full budget, because that is where a deployed
  portfolio's positions sit. The **account** gets `INSTANCE_BUDGET − walkedBySickle` and is not read at all
  when nothing is left.
- A hook that reports `walked > budget` reverts `InstanceBudgetOverrun`, which drops the instance rather
  than letting the bound silently stop holding.
- Output order is unchanged: account rows, then Sickle rows.
- `valued` counts the positions that passed every valuation gate. The adapters' `coverage` views sum it, so
  a position cut by the budget shows as a gap ([ADR 0027](0027-ownership-validated-position-index.md)
  amendment).

The previous shape called an unbounded per-holder hook twice. One instance's gas then depended on how many
entries each holder had, and every adapter carried its own cap (`MAX_POSITIONS`, `MAX_RANGES`). Those
constants are gone.

### The V3 Sickle adapter no longer subclasses the base V3 adapter

Overriding `UniswapV3PoolsMetaBalanceAdapter._instancePositions` needed a `virtual` keyword on a contract
whose bytecode is deployed on several chains. That edit is reverted, and the base file is byte-identical to
`main`.

`UniswapV3SicklePoolsMetaBalanceAdapter` now extends `MetaBalanceAdapter` and `SickleHeldPositions`
directly. It walks a consented `V3PositionIndex` bucket per (holder, pool) instead of `tokenOfOwnerByIndex`
(ADR 0027 amendment). It shares the per-position maths through `UniswapV3PoolLib`, so the amounts cannot
diverge. It repeats the slugs, positionId, pool-token gate, leg filter and labels, which must stay in step
with the base adapter.

### Idle Sickle balances: `SickleWalletBalanceAdapter`

The three LP adapters value LP positions only. Tokens a re-centre, partial exit or fee claim leaves in the
Sickle were priced by nobody, because `ERC20DefaultBalanceAdapter` reads only `balanceOf(account)`.

`SickleWalletBalanceAdapter` (`src/balances/BalanceAdapters/`) is a new plain adapter for those tokens:

- It reports the admitted Sickle's ERC20 balance of every NAV-registered asset, and its native balance under
  the ERC-7528 sentinel.
- The Sickle is admitted by the same two-way check (`SickleLib.sickleOf`). Any failure resolves to "no
  Sickle" and an empty result, so it can only under-report.
- It never reads the account's own balances, which the default adapter already reports.
- Its rows carry the wallet identity (`WALLET` slugs, `abi.encode(asset)`, `Wallet` kind), so they are
  summed with the account's own wallet rows. `balanceAdapter` tells the two sources apart.

`ERC20DefaultBalanceAdapter` is unchanged; it is deployed fleet-wide and immutable.
