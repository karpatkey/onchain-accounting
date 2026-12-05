# 0032 — Immutable NAV-checked settlement

## Status

proposed

## Context

`kpkShares.processRequests` accepts an operator-supplied price, while the current NAV read scans the global adapter registry and is too costly to use for settlement. The design replaces that scan with a strict, per-fund declaration and checks every settlement price against its NAV. This records the choices of [the immutable NAV architecture spec](../specs/2026-12-03-immutable-nav-architecture.md); section references (§) below point there. It does not authorize activation before the gates in §8 are met.

## Decision

1. **Keep settlement NAV strict and per fund.** Each fund declares positions in its own immutable `FundConfig`; `fundNavLean` is the strict settlement read, distinct from reporting NAV. `FundConfig` and kpkShares remain separate contracts. A position or quote the read cannot value fails closed rather than relying on a reporting adapter's fallback behavior.

2. **Adopt and store feeds per fund.** Settlement reads the feed addresses and configuration stored in that fund's `FundConfig`, not the live registry. A NAV-sourced Custom primary is rescaled from the registry's base price to the fund's own adopted base price. This prevents a registry price change from changing the settlement price, while its remaining liveness dependencies must be pinned or disclosed (see §3.4).

3. **Use an immutable `SettlementGuard`.** The guard holds kpkShares' `OPERATOR` role and accepts calls only from a separately pinned settlement caller whose Roles permission is limited to `processRequests`. Its per-fund τ is fixed at construction and subject to a hard code cap. It compares the submitted price to the `fundNavLean` reference price and forwards only an in-tolerance request. The operator prices from `fundNavLean` at its target block; τ covers the subsequent change through inclusion, not a difference in valuation method (§3.5).

4. **Keep runtime coordinates in FundConfig.** Fund-created tickets and other coordinates are recorded atomically through the permitted action path; a keeper listed in `coordinateSubmitter` may file third-party positions using ADR 0030's ownership validation. Unrecorded third-party tickets are ignored: this avoids letting gifts freeze settlement, but understates NAV until filed. A single 256-coordinate cap reserves 32 slots for the owner path: keeper filings stop at 224 (ADR 0015, 0018, 0030).

5. **Treat Compound III as supply-only.** The lean read counts base-token supply, ignores collateral gifts, and fails on a base borrow. A Roles `Custom` condition caps `withdraw` at the live supplied balance (or allows the full withdrawal), preventing a withdrawal that would borrow against collateral.

6. **Count Merkl rewards only through the live-root store.** Use an ownerless `MerklCumulativeStore` (option C): anyone can submit a proof, but kind 7 counts the cumulative only while its proven root is the Distributor's live root. This replaces Merkl exclusion (option A) and the attested-cache approach. The read trusts Merkl governance and its live-root commitments; cumulatives are not monotonic, and entries can disappear or decrease across roots. Whether campaign creators can withdraw unclaimed rewards is an open check (§3.1; §8 item 13), not a settled assumption.

7. **Exclude attested caches from settlement.** Kind 4 is not declarable. Derive-bearing funds remain excluded until the completeness, settlement-chain verification, inclusion-time invariant, and trust-disclosure conditions in §3.7 hold (ADR 0022; ADR 0031 on PR #372, not yet merged).

## Consequences

Activation is conditional on the §8 criteria, including: complete declarations and execution-route controls; reviewed, adopted feeds and resolved stale-price/dust policy; restricted coordinate ingress and atomic recording; the kpkShares reset/bootstrap and rehearsed recovery; bounded and tested LP valuation; a decided inclusion-time/τ policy; declaration limits and gas headroom; separate asset administration and tested `OPERATOR` exclusivity; and writer cutover reseeding/reconciliation. Merkl activation additionally requires live proofs for every declared reward token before each read, the reporting path and alerts, a verified claim restriction and reward-token disposal route, and resolution of the campaign-withdrawal question.

Measured `fundNavLean` reads range from 152,176 gas (ETH Alpha) to 1,169,345 gas (USD Alpha), with 708,305, 735,880 and 409,530 for the other three measured funds (§4.1). Roles-call deltas for subscription batches of 1, 10 and 50 were 316,957, 762,157 and 2,756,279 gas, respectively; these exclude intrinsic/calldata gas and are not receipt gas (§4.3). Redemption and enforced-maximum headroom remain unmeasured activation gates.

Residual risks remain: incomplete or stale declarations can understate NAV; ignored gifts understate until keeper filing; stale or dust-triggered feed reads can block settlement; some assets cannot be declared until monitored; Merkl values are absent between root activation and resubmission and rely on Merkl governance; LP fees can be manipulated and divergence policy remains open; and the legacy ±30% kpkShares band can conflict with the NAV bound or freeze a stored price. Zero supply still needs authenticated bootstrap, reject-only processing still checks/stores price, and guard reachability alone does not prove `OPERATOR` exclusivity. The measured aggregate comparisons are not per-leg reconciliation or proof of completeness (§3.1–3.7, §4, §7).

## Alternatives considered

- **Registry scan (§4.4):** the measured hybrid still reads positions the fund did not choose, can be dust-triggered, and is not end-to-end strict.
- **Phylax (§4.5):** relies on participating builders and an attestation, has an unpublished assertion gas budget, and still requires a kpkShares upgrade.
- **Merkl exclusion (option A, §3.1):** leaves earned rewards out of settlement NAV. **Attested cache:** can be cleared or become stale at root activation. The live-root ownerless store is chosen instead, subject to the trust and open check in Decision 6 (ADR 0007).
