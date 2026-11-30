# FundConfig operating model

How a FundConfig fund would be run: who owns what, what is shared across funds and what is per fund, how positions are added, how dynamic positions work, how each component is upgraded, and where the design stops. Describes the POC in `poc/fundconfig/` as built; proposals are marked **Proposal**.

## Owners

| Actor | Holds | Can do | Cannot do |
|---|---|---|---|
| **Security Council** (Safe, behind timelock for NAV) | `ModuleRegistry.owner` (immutable); `NAVCalculator` admin / MANAGER roles (today's repo setup, `11_DeployTimelockController`) | Admit a new position module (write-once); register assets and price feeds; upgrade `NAVCalculator` | Change a registered module; touch a fund's Roles or positions |
| **Fund curator** (per fund; a Safe in production) | `FundConfig.CURATOR` (immutable) | `addPosition`, `removePosition`, `assignManager` | Write any Roles permission that no registered module derives; remove a position while the fund still holds value for it (adapter balance, or a wallet asset whose last declaration is being removed) |
| **Fund Safe owners** (the avatar's signers) | The fund Safe | Enable/disable modules (including the Roles clone), set a guard, move funds directly | Nothing on FundConfig itself; but their module/guard power is outside FundConfig's guarantee |
| **Manager / bot** | Role membership on the fund's Roles clone | Execute exactly the derived calls (`execTransactionWithRole`) | Anything not derived from a declared position |
| **Keeper** | `SUBMITTER_ROLE` on assisted/attested adapters (existing repo design, ADR 0030 / 0022) | Feed coordinates / proven amounts | Inflate value (under-report-only invariants) |
| **Anyone** | — | Read `fundNav`, `positions()`, `permissionSet()` | — |

`FundConfig` deploys the fund's Roles clone with itself as owner (`poc/fundconfig/FundConfig.sol:96`) and exposes no raw owner passthrough, so the curator's only lever on Roles is declaring positions.

## Shared vs per fund

```mermaid
flowchart LR
  subgraph Shared["Shared (one per chain)"]
    REG["ModuleRegistry<br/>owner: Security Council"]
    MOD["Position modules<br/>immutable"]
    ADP["Balance adapters<br/>immutable"]
    NAV["NAVCalculator<br/>prices, UUPS + timelock"]
    MC["Roles v2 mastercopy"]
  end
  subgraph Fund["Per fund"]
    SAFE["Safe (avatar)"]
    FC["FundConfig<br/>curator"]
    ROLES["Roles clone<br/>owner = FundConfig"]
  end
  REG --> FC
  MOD --> FC
  FC -->|derived leaves| ROLES
  ROLES -->|module| SAFE
  FC -->|fundNav| ADP
  FC -->|calculateValue| NAV
  MC -.clone.-> ROLES
```

| Change | Where | Who | Effect on existing funds |
|---|---|---|---|
| New position type | Shared: deploy module (+ adapter if none exists), `ModuleRegistry.register` | Security Council | None until a curator declares it |
| New asset / price feed | Shared: `NAVCalculator.registerAsset` | Security Council (MANAGER) | Lets positions in that asset be valued |
| Declare / remove a position | Per fund: `addPosition` / `removePosition` | Curator | That fund's Roles keys and NAV coverage |
| Add / remove a manager | Per fund: `assignManager` | Curator | That fund's Roles membership |
| Replace a module version | Shared deploy + per-fund migration | Security Council, then each curator | See Upgrades |

Per-instance accounting needs no global registration: meta-adapters value any instance passed to `getAdapterPositionsForInstances` (`src/balances/MetaBalanceAdapter.sol:308`). Pricing does: every asset a position reports must be registered in `NAVCalculator`, or `calculateValue` reverts.

## Lifecycle

**Launch a fund.** Deploy the Safe; deploy `FundConfig(registry, nav, factory, rolesMastercopy, safe, curator, roleKey, saltNonce)`, which deploys the Roles clone through the Zodiac ModuleProxyFactory with itself as owner and the Safe as avatar/target; Safe owners enable the clone as a module; curator calls `assignManager(bot, true)`.

**Add a position of an existing type.** Curator calls `addPosition(moduleId, instance)`. FundConfig asks the module to `validate(instance)` — instances are verified against canonical on-chain sources before any leaf is derived: Uniswap V3 pools via `FACTORY.getPool(token0, token1, fee) == pool`, Morpho vaults via the MetaMorpho / Vault V2 factories' `isMetaMorpho` / `isVaultV2`, Curve pools via the AddressProvider registry round trip (`get_lp_token` → `get_pool_from_lp_token`), Curve gauges via the GaugeController (`gauge_types`). No Security Council allowlist is needed; the Curve check covers main-registry pools only, so factory pools are rejected today. FundConfig rejects the declaration (`ReceiptOverlap`) if its `assets()` include another declaration's receipt token or the reverse, so nothing is counted twice. It then derives `permissions(instance)` for the new position only, re-merges every touched `(target, selector)` key from its stored branches into one Or-tree, writes it to Roles, and persists the new leaves so removal revokes exactly what was granted. Cost: ~1.20M gas for a fund's first `addPosition`; each later call on a shared key costs ~190k more than the previous one (fresh-transaction `--isolate` figures). Preconditions: module registered; the position's assets priced in `NAVCalculator`.

**Add a new position type.** Write the module (`permissions`, `accounting`, `assets`, `receipts`, `hasHolding`, `validate`), reuse or write the balance adapter (repo conventions: immutable, unit + fork tests, ADR if it breaks the immutability rule), review, then Security Council registers it. Module ids are write-once.

**Remove a position.** Curator calls `removePosition`. FundConfig asks the module's `hasHolding(instance, safe)`, a strict protocol-native read that reverts on a failed read instead of reporting empty; it never consults the adapter, whose fail-open reads could report a funded position as empty. It reverts `PositionNotEmpty` while the module reports a holding, and refuses while the Safe still holds a wallet asset whose last declaration is being removed — so a swap output held after the position that declared its token is gone cannot lose coverage (T4). The **persisted installed leaves** decide what is revoked: keys only this position contributed are revoked; merged keys are rewritten without its branch.

## Dynamic positions

| Kind | Example | How it is handled | Re-declaration needed? |
|---|---|---|---|
| Runtime ids inside one instance | Uniswap V3 LP NFTs | `Custom` condition in the module: the Safe owns `tokenId` and it belongs to the declared pool; the meta-adapter values all the Safe's NFTs in that pool | No |
| Requests / tickets | EtherFi withdrawal NFTs, StakeWise exit tickets | Assisted adapter + delegatecall assistant (existing ADR 0015/0018); module permits only the assistant; the EtherFi module also lists wallet eETH, so eETH held outside the queue is counted | No |
| New market or vault | A new Morpho vault, a new Aave reserve, a new Pendle maturity | New instance → curator `addPosition` | Yes, one tx per instance |
| Swap outputs | Uniswap V3 swap | Only into the declared pool's tokens; those are wallet assets of the position, and removal is refused while the Safe still holds one whose last declaration is going away | No |
| Rewards that arrive without a call | CRV from the Minter, Merkl, airdrops | Valued only if some declared position lists the token in `assets()` (or via the Merkl attested adapter); otherwise held but not counted | Declare the reward token |

Under-counting is the failure mode for undeclared inflows, never over-counting: a token the Safe receives but no position declares is simply not in `fundNav`.

## Upgrades

| Component | Upgradeable? | How it changes | Gap |
|---|---|---|---|
| Position module | No (immutable; registry write-once) | Deploy v2 under a new `moduleId`; each fund declares v2 and removes v1 | Removing v1 hits `PositionNotEmpty` because v1 and v2 value the same position. **Proposal:** `replacePosition(oldModule, newModule, instance)` that swaps leaves and keeps accounting continuous, checked by both modules reporting the same balance |
| Compromised or too-loose module | Leaves already written stay in every fund's Roles until each curator removes the position | — | **Proposal:** a registry `deprecate(moduleId)` plus a permissionless `revokeDeprecated(fund, moduleId)` that strips its leaves (revoke-only guardian, as Morpho V2's sentinel / Centrifuge's Supervisor) |
| Balance adapter | No (repo convention) | New adapter → new module version (module pins the adapter) | Same as module |
| FundConfig | No (no proxy; Roles ownership never leaves it) | Deploy FundConfig v2 (deploys a new Roles clone); Safe owners swap modules in one Safe tx (enable new, disable old); curator re-declares positions | Re-declaration is per position; the swap is a Safe-owner action outside FundConfig |
| Roles mastercopy (v2 → v3) | Per clone | New FundConfig with the new mastercopy, same swap | v3 is BUSL-1.1 until 2030 and its Custom-condition ABI differs (`zodiac-roles-v2.md`) |
| NAVCalculator | Yes (UUPS behind timelock) | Existing repo process | `fundNav` relies on `calculateValue` and the adapter interfaces staying stable |

`FundConfig` persists each position's leaves at `addPosition` and never re-derives them: later adds re-merge from storage and removal revokes the stored set (T10). A module whose permissions depend on live state (e.g. reading `vault.asset()`) therefore cannot change installed keys after the fact; a changed answer only affects a new declaration. Live module reads at add/remove time are `validate`, `hasHolding` and `assets`.

## Limitations

- **Safe-owner paths are outside the guarantee.** Owners can enable another module, set a guard, or disable Roles. FundConfig narrows the roles-vs-accounting gap to that path; it does not close it.
- **One accounting route per position.** Aave supply and borrow carry per-leg accounting filters: both legs of one reserve count once (no double count) and each leg's removal guard is per leg. Multi-leg products whose modules lack the filter (pool + gauge) still need two positions, and nothing enforces declaring both: a gauge declared without its pool values only the staked leg, so LP withdrawn to the Safe drops out of `fundNav` (the gauge's `hasHolding` does block removing the gauge while that LP is held). The gauge does list its pool's coins as assets, so an unpriced principal coin, which the gauge adapter drops from the staked leg, still flags the NAV incomplete. Closing the withdrawn-LP gap needs multi-route accounting or a declared-dependency check in `addPosition`.
- **No risk bounds in Roles.** Conditions pin targets, assets and recipients, not amounts, LTV or slippage (beyond the caller's `amountOutMinimum`).
- **NAV in a subscription tx.** Fits only small funds today, and gas fit is not valuation safety (`nav-read-gas.md`): the adapters value LP positions at instantaneous reserves (live `slot0` for Uniswap V3), so before any synchronous settlement the LP valuation must become manipulation-resistant (ADR 0017's revisit trigger) or the NAV must be a non-atomic snapshot. Batching price calls would raise the ceiling (`fundconfig-poc.md` § Ideas to improve); large funds need an async settlement or a pushed NAV. `fundNav` surfaces staleness for both the priced assets and the quote, but its fail-open reads make it a diagnostic, not a settlement input (`settlement-and-threats.md` §2.3).
- **`fundNav` has no per-position failure isolation** yet, unlike `NAVCalculator`.
- **Undeclared inflows are not counted** (see Dynamic positions).
- **Curator power.** The curator chooses which registered modules apply to the fund. Module admission is the Security Council's control; per-fund declarations have no timelock in the POC (**Proposal:** delay on `addPosition`, none on `removePosition`, mirroring timelocks only on risk-increasing changes).

## Validation of derived permissions

Two independent checks, both in this branch:

| Check | What it asks | Result |
|---|---|---|
| [permission-validation.md](permission-validation.md) (`FundConfigPermissionValidation.fork.t.sol`) | Does the live Roles v2 mastercopy enforce exactly what FundConfig derived? Generic over every leaf of the 8-position example fund: a satisfying call passes; each constrained argument mutated is rejected; undeclared selectors and targets, wrong execution options, merges and removal behave as derived | 239 checks, 0 mismatches |
| [defikit-diff/defikit-diff.md](defikit-diff/defikit-diff.md) (`node diff.mjs`, offline) | Is FundConfig at least as strict as what DeFi Kit (today's production source) grants for the same positions? Compares the selected DeFi Kit recipes, not deployed policies | 12 leaf variants with identical condition trees across 9 target/selector keys; Uniswap V3 LP stricter in FundConfig (tokenId bound by the custom check; DeFi Kit's increase/decreaseLiquidity pair as residual variants, not missing); DeFi Kit also grants Aave `setUserUseReserveAsCollateral` and `claimRewards`, which the POC modules omit; options now match (leaves use `None` unless the call needs ETH — the earlier Send gap is fixed); no DeFi Kit recipe for the swap, Curve and EtherFi positions |

The behavioural check validates enforcement against the derivation, not the derivation against intent; the DeFi Kit diff is the intent check for the overlapping protocols.
