# Attested balance adapters

The **attested** family — the fourth balance-adapter family, peer to plain `BalanceAdapter`s, meta-adapters
([ADR 0010](../../../docs/decisions/0010-meta-balance-adapters.md)), and the assisted family
([ADR 0015](../../../docs/decisions/0015-assisted-balance-adapter-family.md) /
[ADR 0018](../../../docs/decisions/0018-assistant-fed-assisted-balance-adapters.md)). Full rationale:
[ADR 0022](../../../docs/decisions/0022-attested-balance-adapter-family.md).

## What it is

Adapters whose positions **cannot be derived from on-chain state** and whose data is an **amount that lives
off-chain** (so there is no coordinate to cache and value live — that's the assisted family's shape). Instead an
**off-chain agent** feeds the adapter, and **every write carries an on-chain-verified proof** (an *attestation*).

Marker: **`IAttestedBalanceAdapter`** (`is IBalanceAdapter`, `src/balances/IAttestedBalanceAdapter.sol`) — advertises
the family via ERC-165 and the full family surface: the `SUBMITTER_ROLE`-gated writes `submit(address,bytes)` /
`submitBatch(address[],bytes[])` (payload opaque at this level, decoded per member), the stale-gated permissionless
clears `clearAttestation(address,address)` / `clearAccount(address)`, the read-only preview
`previewPositions(address,bytes)`, and the getters `attestations` / `assetsOf` / `isAttestationLive` /
`maxAssetsPerAccount`. It extends `IAccessControl`, so the role is discoverable through the marker itself.

## The shared base — `AttestedValueCache`

`AttestedValueCache.sol` is the family's abstract base (the peer of `AssistedCoordCache` next door). A new member
implements hooks, not machinery:

```
_liveEpoch()               -> bytes32   what the attestation epoch is (Merkl: getMerkleRoot())
_liveValue(...)            -> uint256   cached figure -> today's amount (Merkl: cumulative - claimed)
_verifyPayload(...)             decode + verify caller-supplied proofs (the proof scheme)
_assetLegs(...)            -> legs      one asset's value -> PositionBalance[]
_maxAssetsPerAccount()                 the per-account cache cap
_cachedLegCount / _previewLegCount      legs per asset (UPPER BOUND) for scratch-buffer sizing
_deleteMemberState(...)                drop member state alongside the attestation
_protocolBrand/_protocolId/_protocolSubId/_positionKind          typed identity
```

The base owns the `(value, epoch)` cache and its enumeration, stale-reads-zero, the stale-gated clears, the
NAV-version constructor probe, the per-asset gas-isolated read fan-out, the `previewPositions` skeleton with its
duplicate-asset guard, the `IBalanceAdapter` reads, and `_row`.

**Two rules a new member must not work around:**

1. `_upsertAttestation` is the **single point where a number enters the cache**, and it does not inspect a proof —
   it cannot, since the scheme is per-protocol. **Verify before calling it.**
2. The base's per-asset `catch` **drops** the failing asset. That is safe only for a **credit-only** member. A
   member must never emit a **debt** leg at all: the base now REJECTS one at runtime on both read paths, so there is nothing to override (`_collectLegs` is `internal` and NOT `virtual`). This is the credit-only charter, and it exists because a silently dropped
   debt leg makes NAV *larger* — the one direction forbidden here.


## Recipe: my protocol has SUB-ELEMENTS per asset

The cache holds **one attested value per `(account, asset)`**. If your protocol attests several things for the
same asset — several campaigns, several vesting streams, several positions — do not reach for a second cache. The
family's answer, proven by the first member:

1. **Attest the AGGREGATE.** The proof binds one number per asset; that number is the sum.
2. **Keep the breakdown as MEMBER state**, in your own mapping on the same `(account, asset)` key, written in
   `_storeMemberState` and dropped in `_deleteMemberState` so it can never outlive the attestation.
3. **Fan out in `_assetLegs`**, splitting the live value pro-rata across the breakdown. Use the LIVE value as the
   numerator and floor the division, so the legs always sum to at most the attested total.
4. **Declare the leg count** via `_cachedLegCount` / `_previewLegCount`, which must be UPPER BOUNDS on what
   `_assetLegs` emits.
5. **Cap the fan-out at WRITE time**, fail-loud, in your `_verifyPayload`. The read is bounded by the PRODUCT of
   that cap and `_maxAssetsPerAccount()`, never by either alone.

Merkl does exactly this with campaigns (`MerklRewardsAttestedBalanceAdapter.sol`): `Allocation.cumulativeAmount`
is the proof-bound total, `CampaignShare[]` is the breakdown, and the contract enforces only that the shares SUM
to the proven total.

**Know what this does NOT cover.** The breakdown is *not* attested — only its sum is checked — so per-sub-element
identity is display-grade, and a caller who can submit may relabel it. And staleness is per-`(account, asset)`, so
this shape cannot express sub-elements with **heterogeneous validity** (one stream stale while another is live).
A protocol needing that needs per-element epochs, which is a different cache — talk about it before building.


## Invariant (what makes it safe)

- **Role-gated submit, on-behalf-of.** The submit mutator takes an explicit `account` and requires
  **`SUBMITTER_ROLE`** (granted/revoked by `DEFAULT_ADMIN_ROLE`), enforced by the base at `_upsertAttestation` so a
  member cannot omit it. The **clears stay permissionless and stale-gated** — role-gating removal was audit finding
  L-02. The role does not protect the amount (the proof does); it protects cache admission and label integrity. (one agent feeds many accounts).
- **Proof-verified.** A write lands only if its proof validates against the protocol's live root → a faulty/malicious
  feeder can only cache an account's **real proof-bound VALUE**: **under-report, never over-report** on the number.
  The guarantee stops at what the proof commits to — auxiliary metadata cached alongside it (Merkl's campaign ids
  and split, only their SUM checked) is NOT attested and must be documented by the member.
- **Upsert, never suppress.** A submit adds/refreshes the elements it carries and **never drops** an omitted one;
  permissionless removal is only via the **stale-gated** `clearAccount` / a per-element clear (which revert while
  any entry is live). So a third party can neither inflate an account's balance nor suppress an entry already in the
  cache.
  **Member exception:** a member may replace the account's whole figure on each submit, settling every cached token
  again, which can only lower it. A member that opts into `_dropsZeroValues` also removes an entry when its own
  role-gated submit verifies a 0: the base runs the member's `_beforeAdmit` on that zero first; then, if an entry is
  cached, deletes it and emits `AttestationDropped(account, asset, submitter)` (not `AttestationCleared`). Such a
  member has no live-but-0 entry: after its own fresh submit, a token absent from `assetsOf` is 0. Derive does both
  ([ADR 0031](../../../docs/decisions/0031-derive-celestia-attested-adapter.md)); its role holders can then zero
  what a submit leaves out.
  **Cap-squatting by a third party is CLOSED** — since submits require `SUBMITTER_ROLE`, an outsider cannot
  occupy slots at all (the runbook keeps the original analysis struck through, because it explains what the role
  is actually protecting). The cap still binds for the *keeper's own* accumulated entries, which is why the
  garbage-collection pass remains mandatory.
- **Stale reads → 0.** A cached entry whose root ≠ the live root reads 0 (no extrapolation across a root rotation).

These adapters are documented exceptions to the immutability rule (cf.
[ADR 0005](../../../docs/decisions/0005-aave-safety-module-hardcoded-immutable.md)): narrow mutable cache state, no
admin-injected amounts, no upgrade path.

## Members

- **`MerklRewardsAttestedBalanceAdapter`** — Merkl (Angle Labs) unclaimed rewards. `submitProofs(user, Allocation[])` /
  `submitProofsBatch` upsert per-`(user, token)` merkle-proof-verified cumulative allocations; a NAV read reports
  `unclaimed = cachedCumulative − Distributor.claimed(user, token)` (0 if the cached root ≠ `Distributor.getMerkleRoot()`).
  Constructor `(distributor, navCalculator)`. Protocol-specific rationale:
  [ADR 0007](../../../docs/decisions/0007-merkl-trust-minimized-cache.md). Off-chain feeder: the kpk-agents
  `SubmitMerklProofs` automation. Implements the family's cache-free `previewPositions(account, bytes)` (decoding
  `bytes` to `Allocation[]`) — see below.
- **`DeriveCelestiaAttestedBalanceAdapter`** — collateral and options of a fund's Derive v3 subaccounts. Epoch = the
  hash of `VerifiableApp.getCelestiaAnchor()`, `stateRoot()` and `lastOpTimestamp()`: the Celestia height, which every
  batch raises, its header hash, `celestiaLastCommitment()`, the share commitment of the newest Derive batch blob,
  which every proof is checked against, the state root and the newest batch's time. VAPP's owner can write any anchor
  (`setCelestiaAnchor`) and leaves the root and the time as they are, so an earlier anchor written back revives an
  entry only while both equal their values at the submit: then VAPP's root is the same, so no batch has changed the
  state since the submit, and the entry is still inside its own batch's 30 minutes. Each is needed: a batch may keep
  the time while changing the root, or keep the root while moving the time later. A submit
  (`submitSubaccounts(account, firstShare, SubaccountProof[], bytes feeds)` or
  `submit(account, abi.encode(firstShare, SubaccountProof[], feeds))`) proves the blob's share 0, which fixes the
  share count and so the tree shape, then the shares holding each subaccount record at their blob indices
  (`derive/CelestiaShareProof.sol`), decodes the record (`derive/DeriveRecord.sol`, reverse-engineered format) and
  requires owner = account, no perps, mapped assets only (a collateral entry with a non-zero `subId` counts as
  unmapped), records at ascending, non-overlapping byte ranges of the blob, and VAPP's program key and verifier
  equal to the pinned pair. Options are valued at Derive's mark by a separate immutable `derive/DeriveOptionPricer.sol`
  from Derive's signed spot/forward/rate/vol feeds carried in `feeds` (`abi.encode(IDeriveOptionPricer.Feeds)`):
  every item signed by every pricer signer, within its deadline, at most 5 minutes old when pricing a live option
  or a spot (a live option's four items within 60 s of each other: one snapshot, not a mix), and used; Black-76 on
  the SVI slice for a live option, intrinsic at Derive's settlement TWAP for an expired one. A live option in the
  last 30 minutes before its expiry is refused (`InSettlementWindow`): Derive's forward blends the settlement TWAP
  in then, which the pricer does not model.
  A subaccount that holds options or a negative balance (a USDC borrow) is valued as equity in USD: cash at 1, every
  other collateral asset the pricer has a spot for at Derive's signed spot (its `CollateralSpot` table), long options
  at their value, short options and debt at theirs rounded up. A positive balance of an asset without a spot (e.g.
  USDT) is booked whole in its own units, outside the equity, and never shrunk; a debt in one is refused. Equity
  must be at least 0 on its own, so leaving a subaccount out of a submit can only lower the figure. It books as
  credit-only legs: non-cash collateral in its own units, cash, options and debt netted into the USDC cash token,
  and a negative net taken from the same subaccount's priceable non-cash legs at spot (rounded up, record order).
  The spot-priced legs are worth at most the equity. A live short option is priced at its signed rate item, so a
  negative rate raises its liability; a long at the rate floored at 0, which never over-values it. A record's own
  span is at most 32 shares from the one it starts in, and a proof carries at most one share past it, for the next
  record's head that frames it (`TooManyShares`). Every cached token is settled again and a token that comes to 0
  is removed (`AttestationDropped`), not cached as a live 0: a submit replaces the account's whole Derive figure, so
  every subaccount that holds value must be in the same submit (8 at most).
  One `Collateral` leg per token. The proof binds the bytes Derive posted to Celestia, not `stateRoot()`; option
  values rest on Derive's feed signers. Entries read 0 after the next batch (about 10 minutes), blob or not, once the
  batch is older than 30 minutes by VAPP's proven `lastOpTimestamp` (the same bound refuses submits, so a replay
  cannot revive a stalled batch), or after a program rotation. A batch without a blob leaves the commitment as it
  was, so the same proof can be submitted again (ADR 0031, Before acceptance 3). Constructors: adapter
  `(vapp, navCalculator, admin, pinnedVKey, pinnedVerifier, deriveAssets[], tokens[], cashAsset, pricer)` (pricer
  zero = records with options or debt refused); pricer
  `(OptionMarket[] markets, address[] signers, CollateralSpot[] collateralSpots)`. Proof builder:
  `script/test/derive-celestia-proof.py`. Rationale: [ADR 0031](../../../docs/decisions/0031-derive-celestia-attested-adapter.md).

## Preview (universal read on the interface)

`IAttestedBalanceAdapter` carries one universal read: **`previewPositions(address account, bytes calldata data)` →
`PositionBalance[]`**. It is a `view` that values `account`'s positions from **caller-supplied** proof data, with no
prior submit and **without writing the cache**. A member may read its own cache: Derive reads it to settle the
account's cached tokens again, as a submit would, which affects only zero entries and leg order. Each member
`abi.decode`s the opaque `data` into its own proof shape, verifies every proof against the
protocol's live root, and values it with the SAME helpers as the write path, so it can only ever surface the
account's real figure (under-report, never over-report). It writes nothing and has no effect on the NAV read
(`getAdapterPositions`, which continues to read the agent-fed cache). It is an *extra* for a portal / frontend /
third party that computes proofs off-chain.

The proof `data` is opaque `bytes` **on purpose**: one signature serves every attested adapter, present and future,
with `data` being whatever that protocol needs ([ADR 0022](../../../docs/decisions/0022-attested-balance-adapter-family.md)).
Members are **fail-loud** (revert on an invalid proof) and bound the returned set by the same per-account caps as the cache.

Merkl decodes `data` as `abi.encode(Allocation[])`, returns NAV-shaped `Rewards` legs (parity with
`getAdapterPositions`), **skips** reward tokens not registered on NAVCalculator (a leg needs the asset metadata), and
reverts on `CampaignSumMismatch` / over-cap campaigns or tokens / a `DuplicateAsset`.

## Adding a member

Implement `IAttestedBalanceAdapter` (+ `IBalanceAdapter`, and `IPositionDescribable` for labels): define the
per-protocol `submit` surface (typed element shape + its on-chain proof check) **and** the universal
`previewPositions(account, bytes)` (decode `bytes` into your proof shape, verify, value — reusing the same helpers as
`submit` so proof + campaign-shape validation and valuation stay identical between the two paths; each may still add
its own extra acceptance rules). Uphold the invariant above (upsert, or replace as its documented exception; proof
per write; stale→0; permissionless removal only via the stale-gated clears), and register it on `NAVCalculator` like any balance adapter. No assistant
contract — unlike the assisted family — but **the constructor takes an `admin_` and the keeper must be granted
`SUBMITTER_ROLE`** before it can write. Merkl's is `(distributor_, navCalculator_, admin_)`;
`04_DeployBalanceAdapters.s.sol` supplies the admin from the chain config's security council.
