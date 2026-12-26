# Review instructions for onchain-accounting

This repo computes a portfolio's NAV on-chain. Balance adapters report positions, price feeds price them, and
`NAVCalculator` aggregates them. Bridge adapters move funds between chains through an escrow. The repo map and every
convention are in `CLAUDE.md`. Read it before reviewing; this file only sets review priorities.

## What to look for, most important first

### 1. The NAV must never over-report

The governing invariant is **under-report only**: a NAV read that cannot see everything may report less, but never
more. Flag any change that can make the NAV too high:

- A debt leg dropped while its collateral leg is kept, or a debt read whose failure is answered as "no debt".
- A pending or queued amount (withdrawal requests, exit tickets, unlock queues) valued at a request-time upper
  bound or a stale price, when the protocol pays `min(requested, live)` or pays later at a price not yet known.
- A failed read answered with a non-zero fallback. A genuinely failed read should give 0 or revert.
- The same position counted twice: two adapters, two meta instances, or an old and a new adapter both registered.

### 2. A NAV read must never fail silently

A read that runs out of gas must make the NAV read revert. It must not return a smaller figure with clean flags.

- `try`/`catch`, low-level `staticcall`s and fail-open helpers on the NAV path swallow the callee's out-of-gas
  unless the gas spent is classified. The helpers are `GasStipendLib.exhausted` and `StaticCallLib.probeWordMetered`.
- The outer guards are `PriceFeedLib._getAdapterPositions` (per adapter) and
  `MetaBalanceAdapter._positionsForInstances` (per meta instance). A guard nested beneath them must classify against
  the gas its own frame sampled (`available`), not the 63/64 stipend it forwarded. Otherwise it fires below the
  outer threshold, and the outer guard reads the raise as a cheap, benign revert.
- A metered read placed inside a `this.` self-call sits one 63/64 slice deeper than the adapter's frame. That has
  the same effect, so flag new metered reads added inside self-calls.
- Label and description reads (`LabelLib`, `positionLabels`) are fail-open by design: a label must never revert.

### 3. The adapter contract

- `amount` is always positive and `isDebt` marks debt. `balanceAdapter` is `address(this)`.
- Position identity follows `docs/howto/position-identity-schema.md`: `protocolBrand`, `protocolId`,
  `protocolSubId`, `positionId`, `PositionKind`, `isLocked` and `positionInstanceId`.
- Adapters are immutable: no `Ownable`, no admin, no upgrade. The only exceptions are the assisted family
  (coordinate cache, ADRs 0015, 0018 and 0030) and the attested family (proof-verified amount cache, ADR 0022).
  Any other mutable state needs a new ADR.
- Meta-adapters (`MetaBalanceAdapter`) govern their instance set on `NAVCalculator`, not in the adapter.

### 4. Bridge adapters

- These are AccessControl contracts with an admin and a `MANAGER`. Check every role check on paths that move funds.
- Native ETH: know which adapters support it. Where an adapter does not, every entry point and every completion
  path must refuse a native invoice; otherwise a release can be paid out of the adapter's fee float.
- Fee-token allowances: a per-send approval must not overwrite a standing allowance the next send relies on.
- Cross-chain amounts: input and output tokens can have different decimals, and a zero relayer fee is never filled.
  Check what happens to funds left on the adapter.

### 5. Deployed bytecode and pinned addresses

- `foundry.toml` sets `bytecode_hash = "none"`, so a comment-only edit does not change bytecode. A code change does.
- `PriceFeedLib` and `NAVRegistryLib` are linked at pinned CREATE2 addresses (`foundry.toml`, `LibraryPins.sol`).
  A code change in their compilation closure (`src/prices`, `src/nav`, `src/utils`, …) moves the pins, and
  `LibraryPinConsistency` fails until they are regenerated in the same PR.
- CREATE2 adapter addresses are asserted in `test/nav/Create2FleetWideAddresses.t.sol`. A code change to one of
  those adapters must re-pin it there.
- A runtime-code change to a deployed contract makes its live address stale. The daily Bytecode drift job fails
  unless the PR adds a matching entry to `script/deploy/preflight/accepted-bytecode-drift.json` and records the
  redeploy and NAV swap.
- Deployed addresses live only in `script/config/deployments/<chainId>.json`, and they differ per chain.

### 6. Tests

- A new adapter needs a mock-only unit test and a fork test against a real holder at a pinned block.
- A fix needs a test that fails without it. Gas-starvation fixes need a sweep through the real outer guard (the real
  `NAVCalculator` or `MetaBalanceAdapter`), not a copy of it.
- Flag a test whose expected value comes from the same code or mock it is meant to check.
- Integration tests are driven by `test/integration/accounts.json`. Fork blocks and expected NAVs there are
  refreshed by `script/test/refresh-integration-snapshot.sh`, never edited by hand in `*.t.sol`.

### 7. Repo conventions (quote the `CLAUDE.md` rule when flagging)

- `NAV` casing: all caps in type-level names (contracts, test contracts included, interfaces, libraries, structs,
  errors, constants); `Nav` in mixedCase identifiers. `getAccountNav` and `navCalculator` are correct.
- In user-facing strings the protocol is `Morpho`, not "Morpho Blue".
- New files use `pragma solidity ^0.8;`.
- Comments say why, not what. Flag a comment whose claim the code does not support.

## Do not flag

- Formatting: CI runs `forge fmt --check`.
- Gas micro-optimisations, unless they are in a per-position loop on the NAV path.
- The literal `"NavRegistryLib"` salt seed and deployment key. It is deliberate: renaming it moves a pinned address.
- Adapter addresses that differ between chains.
- The documented mutable caches of the assisted and attested families, when they keep to their ADR.
