# Review instructions for onchain-accounting

Portfolio NAV on-chain: balance adapters report positions, price feeds price them, `NAVCalculator` sums them; bridge
adapters move funds through an escrow. Conventions are in `CLAUDE.md`. Priorities, most important first:

## 1. Never over-report
NAV may under-report, never over-report. Flag:
- a dropped or zeroed debt leg while its collateral is still counted (an unreadable debt read must drop the whole
  position or revert, never read as 0);
- a pending amount (withdrawal queue, exit ticket) valued at a request-time upper bound or a stale price;
- a failed credit read answered with a non-zero fallback (0 or a revert is fine);
- one position counted twice (two adapters or instances, or old and new adapter both registered).

## 2. Never fail silently
A NAV read that runs out of gas must revert, not return less with clean flags.
- `try`/`catch`, low-level calls and fail-open helpers swallow out-of-gas unless classified with
  `GasStipendLib.exhausted` / `StaticCallLib.probeWordMetered`.
- Outer guards: `PriceFeedLib._getAdapterPositions` (per adapter), `MetaBalanceAdapter._positionsForInstances`
  (per instance). A guard nested beneath one must classify against the gas its own frame sampled, not the stipend it
  forwarded. Flag a metered read placed one extra `this.` self-call deeper than the guard that classifies it: its
  raise lands below that guard's threshold and is swallowed. A read directly in the guarded frame is fine.
- Label reads (`LabelLib`, `positionLabels`) are fail-open by design.

## 3. Adapter contract
- `amount` positive, `isDebt` marks debt, `balanceAdapter == address(this)`; identity per
  `docs/howto/position-identity-schema.md`.
- Immutable (no admin, no upgrade) except the assisted (ADRs 0015/0018/0030) and attested (ADR 0022) caches.

## 4. Bridge adapters
- AccessControl (admin, `MANAGER`): check roles on every fund-moving path.
- An adapter without native support must refuse native at send and completion, or a release is paid from its fee
  float.
- A per-send approval must not overwrite a standing fee allowance. Watch decimals across chains and zero relayer fees.

## 5. Bytecode and pins
- `bytecode_hash = "none"`: comment edits don't change bytecode; code does.
- `PriceFeedLib` / `NAVRegistryLib` are pinned (`LibraryPins.sol`); code in their closure needs re-pinning
  (`LibraryPinConsistency`). CREATE2 adapters are pinned in `test/nav/Create2FleetWideAddresses.t.sol`.
- Changing a deployed contract's code needs an entry in `script/deploy/preflight/accepted-bytecode-drift.json`.

## 6. Tests
- New adapters: mock unit test plus a fork test at a pinned block.
- A fix needs a test that fails without it; gas fixes sweep through the real outer guard.
- Flag expected values taken from the code or mock under test.
- Don't hand-edit integration fork blocks or expected NAVs.

## 7. Conventions (quote the `CLAUDE.md` rule)
`NAV` in type names (test contracts too), `Nav` in mixedCase; "Morpho", not "Morpho Blue"; `pragma solidity ^0.8;`.

## Do not flag
Formatting (`forge fmt` in CI); gas micro-optimisations outside per-position NAV loops; the `"NavRegistryLib"` salt
seed; per-chain address differences; the documented assisted/attested caches.
