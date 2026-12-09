# 0027 — Standalone, ownership-validated position indexes for non-enumerable position managers

- Status: proposed

## Context

Two of the venues on Robinhood Chain (chain id 4663) cannot answer "which positions does this holder
have?" from chain state:

- **Uniswap V4.** The `PositionManager` is a Solmate ERC721 with no enumeration extension.
  `balanceOf(holder)` works; `tokenOfOwnerByIndex` **reverts** (MEASURED on 4663). A holder's tokenIds
  exist only in `Transfer` logs, and an adapter answering a `view` call on the NAV hot path cannot read
  logs.
- **Fables** (a hook-pooled range product on Uniswap V4). A position is an ERC-6909 balance in the hook.
  v4-core's ERC6909 is a bare `mapping(address => mapping(uint256 => uint256))` with no enumeration and —
  unlike ERC-721 — **no count either**. There is no number anywhere on chain that says how many ranges a
  holder has.

This repo already has a family for adapters that cannot derive a position from on-chain state alone: the
assisted family (ADR 0015), fed permissionlessly by `msg.sender`-keyed submissions through a delegatecall
assistant (ADR 0018). `AssistedCoordCache` is both the cache and the adapter, caches **coordinates only**,
values live, and re-verifies ownership on every read, so it can only under-report.

Two properties of the 4663 case do not fit that mould:

1. **The holder cannot conveniently transact.** The position is owned by a vfat Sickle (ADR 0026), which
   executes only through vfat's own router under the fund's Zodiac Roles policy. `msg.sender`-keying would
   require routing a NAV-bookkeeping call through the fund's execution path on every re-centre.
2. **Ownership is directly verifiable at write time.** `PositionManager.ownerOf(tokenId)` and
   `hook.balanceOf(holder, rangeId)` are exactly the authority a submission needs. Keying by `msg.sender`
   would be a *weaker* statement than asking the protocol who owns the thing.

The failure this machinery exists to prevent is measured, not hypothetical: on 17 Sep 2026 a single
unindexed v4 tokenId hid **29.5 % of the fund** from its share price, and the gap stood from 17 to 20 Sep
2026 (MEASURED; the NAV reports an unseen position as zero, with no error).

The same failure recurred in October–November 2026: the SPY fund read **0.7203/share** instead of
**0.9802/share** for 74 hours (29–31 Oct), with shorter dips on 19 Oct, 21 Oct, 30 Nov and 2 Dec
(MEASURED; vaults-indexer#469). The index gate is consequently part of the production NAV-read path,
not merely an operator convenience.

## Decision

Ship the discovery index as a **standalone, ownership-validated contract** next to the adapter that reads
it — `V4PositionIndex` (`MetaBalanceAdapters/uniswap/v4/`) and `FablesRangeIndex`
(`MetaBalanceAdapters/fables/`) — rather than as a member of the assisted family. *(Amended 2026-12-09:
this originally read "permissionless"; writes now need the holder's consent — see the amendment.)*

Rules, identical in both:

- **`index(...)` takes nothing on the caller's word.** *(Superseded 2026-12-09: filing now needs the
  holder's consent — see the amendment below. Ownership is still checked at write time.)* It asks the protocol — `ownerOf(tokenId)` for v4,
  `hook.balanceOf(holder, rangeId)` plus `hook.rangeKey(rangeId).set` for Fables — and files the entry
  under whatever the protocol says. There is no argument that attributes a position to a holder who does
  not hold it, so there is nothing an owner or an allowlist would protect, and the operator never becomes
  a bottleneck.
- **The index is a hint, never an authority.** The adapter re-verifies ownership before valuing anything,
  so a stale entry (every re-centre burns an NFT or zeroes a range) and a deliberately poisoned one are
  the same thing to it: skipped. An index can therefore only ever fail to grow the NAV, never inflate it.
- **`prune(holder, ...)` is permissionless too, and refuses to remove an entry the protocol still backs**
  (`EntryStillValid`). Pruning is not a privilege; it reclaims storage the chain has already invalidated.
- **Incompleteness is surfaced as data, not as a revert.** Each adapter exposes
  `coverage(holder)` — `(indexedLive, heldTotal)` for v4, `(live, filed)` for Fables, where no held-total
  exists — for an off-chain gate to assert on before settlement. *(Tuples superseded 2026-12-09; see the
  amendment.)* Reverting instead would be strictly worse: `MetaBalanceAdapter`'s per-instance `catch` drops
  a reverting instance's legs, and `PriceFeedLib._getAdapterPositions` reads a whole-adapter revert as
  "nothing to report", so an adapter that reverted to signal "my index is behind" would drop the very
  positions it could see (that instance, or every position the adapter reports for the account) while the
  NAV read still succeeds. *(Corrected 2026-12-09: this line previously said such a revert "would price the
  entire fund at zero"; it drops that instance, not the fund.)*
- **Entries are bucketed per (holder, protocol-instance source).** *(Superseded 2026-12-09: both indexes
  now bucket per (holder, pool id); see the amendment.)* `FablesRangeIndex` keys entries by
  `(holder, hook)` and the adapter loads only the bucket named by the governed pool's own `PoolKey`. This
  is not cosmetic: the first build called every filed entry's hook before checking anything, so a stranger
  could file an entry naming a contract that answers the index (and therefore cannot be pruned) but
  reverts for the adapter, which blinded that holder's read for **every** instance. Found in review of
  APE-robinhood PR #46 and reproduced on a live fork, 24 Sep 2026.

- **~~Coverage and valuation share one bounded window.~~** *(Removed 2026-12-09.)* This bullet described a
  64-entry window per holder (V4 `MAX_POSITIONS`) or per holder and hook (Fables `MAX_RANGES`) over an
  open-filing index, with gas figures (~10.6M V4, ~7.7M Fables) that were measured **warm** and so
  understated a real read. Both constants are gone; the bound is now the per-instance budget shared by both
  holders and the per-(holder, pool) bucket cap, with cold gas pins — see the amendment. Its claim that the
  4663 indexes "serve unchanged" no longer holds either.
- **The pool-key registry is a documented mutable-state exception.** Permissionless
  `registerPoolKeys`/`learnPoolKeys` stores a self-validating PoolKey preimage. This state can affect
  discovery/valuation but cannot fabricate a position: V4 ownership and Fables balances are rechecked live,
  and a missing/incorrect key only omits positions (under-reporting). It is write-once and has no
  privileged setter. *(Amended 2026-12-09: both adapters now store the full raw `PoolKey` behind the
  `IPoolKeyRegistry` interface rather than `_poolCurrencies` / `_poolHook`; see the amendment.)*
- **Off-chain gates do not change settlement reads.** vaults-indexer#471 checks coverage for each NAV read,
  kpk-pilot#81 prepends V4 index calls to its batches, and ops checks coverage after rebalances. On-chain
  settlement still reads the unindexed NAV until the relevant index is called; the off-chain gate is what
  blocks settlement during that gap.

## Consequences

**Positive**

- Discovery works for holders that cannot submit on their own behalf, without adding a privileged key to
  the NAV read path.
- The trust statement is "the protocol says this holder owns this", checked twice (at write, and again at
  read), which is strictly stronger than "someone claimed this for themselves".
- The index is shared: operator tooling, monitoring, and the adapter read the same contract, and
  `coverage` gives the off-chain settlement gate one number to assert on.

**Negative**

- A **fourth** shape in a repo that already has plain, meta and assisted/attested families. It is
  deliberately not an adapter and holds no `PositionBalance` logic, but a reader looking for the cache in
  `AssistedBalanceAdapters/` will not find it there.
- **Completeness is not provable on-chain for Fables.** With no held-total, `coverage` can only report
  `(live, filed)`; "is anything missing?" is answerable only off-chain, by walking `Transfer`/ledger logs.
  This is the same residual exposure ADR 0015 accepts, and the same mitigation applies: the off-chain gate
  runs before any settlement, never after.
- Anyone can grow a holder's entry list, which is bounded in effect by the adapter's own per-holder scan
  cap and by `MetaBalanceAdapter`'s per-instance gas stipend, but does mean an index bucket is attacker-
  growable storage. *(Superseded 2026-12-09: only the holder, its verified Sickle owner or an approved filer
  can write a bucket, and each bucket is capped at 64.)*

## Amendment — PR #353 review (2026-12-09)

Review of PR #353 showed that ownership checks at write time do not stop a third party from evicting
positions. A gifted position really is owned by the holder, so an attacker could mint dust positions to a
Sickle (or gift dust Fables shares in real ranges), file them, and fill the bounded walk ahead of the real
positions. `prune` refuses live entries, so the real positions stayed out of valuation for good. Every gift
also raised V4's `balanceOf`, so coverage showed a gap the holder could never close. The indexes were
rewritten as **v2** (`INDEX_VERSION = 2`), and Uniswap V3 now has one too.

### Consented filing

- Only the **holder**, the holder's **verified Sickle owner**, or a **filer** either of them approved can
  `file`, `unfile` or `dismiss` (`HolderFilingConsent.canFile`). The Sickle owner is admitted on the same
  two-way check the adapters use (`SickleLib.ownerOfSickle`: `ISickle(holder).owner()` names it **and**
  `SickleFactory.sickles(owner) == holder`).
- `setFiler(filer, approved)` is keyed by `msg.sender`. A Safe approves a keeper once and the keeper files
  every later re-centre. The holder's filers and the Sickle owner's filers are independent; revoking is one
  call.
- Ownership is still checked at write: V3/V4 `file` reverts `NotHeld` unless `ownerOf(id) == holder`;
  Fables `file` needs a set `rangeKey` whose `hooks` is the hook asked (`HookMismatch`), and shares **or**
  owed fees (`NothingHeld`). Fables accepts an owed-only range because a full withdraw before `claimFees`
  leaves the holder's fees behind.
- The adapters still re-verify every entry at read time, so consent only narrows what gets filed. The
  index remains a hint and can only under-report.

### Buckets, reclaim and prune

- Buckets are per **(holder, pool)** and hold at most `MAX_BUCKET = 64` ids:
  - V4: the pool id, the same coordinate the adapter governs.
  - V3: `keccak256(abi.encode(token0, token1, fee))`, the pool's factory triple (`V3PositionIndex.bucketOf`).
  - Fables: the Uniswap V4 pool id. The hook is fixed per pool by the first filing (`hookOf[poolId]`), from
    the key's own preimage.
- The adapter reads one bucket per governed pool, so a busy pool cannot crowd out another.
- **Dead-slot reclaim:** `file` into a full bucket replaces the first entry the holder no longer holds (or,
  for Fables, with no shares and nothing owed) and emits `Pruned` for it. It reverts `BucketFull` only when
  all 64 are live. Every rebalance burns a filed id, so the filer does not need a separate `prune`.
- **Fables `replace`.** A Fables entry's liveness is not the holder's to control. A rangeId is a fixed
  (pool, ticks) coordinate and ERC-6909 shares are transferable, so a stranger can send one share of a
  range the holder has left and make its filed entry live again. Reclaim then skips it, `prune` refuses it,
  and a bucket of revived entries makes `file` revert `BucketFull`, leaving the new range unvalued.
  `replace(holder, hook, evicted, rangeId)` (consented) files `rangeId` in `evicted`'s slot whatever
  `evicted`'s liveness, so the fund can always name what to drop. V3/V4 have no equivalent because a
  rebalance burns the NFT, and a burned id cannot come back. *(Added 2026-12-09, PR #353 round-2 review.)*
- `prune` stays **permissionless** and still refuses a live entry (`EntryStillValid`). It removes only
  entries the read path already skips, so it cannot lower what is valued. Fables' `prune` refuses an entry
  with owed fees, and it refuses to run on a starved gas stipend (`ProbeGasTooLow`), so a caller cannot make a
  live entry look dead.

### Dismissal (V3 and V4)

- Gifts cannot be refused, so the holder records them instead. `dismiss(holder, ids)` (consented) lists
  held ids as deliberately not filed, at most `MAX_DISMISSED = 256` per holder.
- Coverage subtracts `heldDismissedCount(holder)`: the listed ids the holder **still holds**, re-read at
  coverage time. A dismissal whose gift has since left the holder stops counting by itself, so it cannot
  cancel out a later, real unfiled position. *(Corrected 2026-12-09, PR #353 round-2 review: the first v2
  build subtracted a stored `dismissedCount` and relied on someone calling `undismiss` once the gift left;
  until they did, a stale dismissal could exactly mask a real gap.)*
- `dismiss` needs `ownerOf(id) == holder`. Filed and dismissed are exclusive (`AlreadyFiled` /
  `AlreadyDismissed`). A full list first reclaims a listed id the holder no longer holds. With all 256 still
  held it reverts `DismissedFull`, and further gifts stay visible as a gap, which is the safe direction.
- `undismiss` needs consent while the holder still holds the id, and is **permissionless** once the id has
  left. That is storage cleanup only; coverage no longer depends on anyone calling it.

### Coverage

Each adapter's `coverage(account)` sums over every governed instance and both holders (the account and its
admitted Sickle). `valued` comes from `instanceValued(account, instance)`, which runs the same walk, budget
and gates as the NAV read, so it never counts a position valuation skips.

| Adapter | Tuple | Complete iff |
|---|---|---|
| `UniswapV3SicklePoolsMeta` | `(valued, held, dismissed)` | `valued + dismissed == held` |
| `UniswapV4SicklePoolsMeta` | `(valued, held, dismissed)` | `valued + dismissed == held` |
| `FablesSickleRangesMeta` | `(valued, filedLive, unkeyed)` | `valued == filedLive && unkeyed == 0` |

- V3/V4: `held` is `balanceOf(account) + balanceOf(sickle)` on the PositionManager; `dismissed` is both
  holders' `heldDismissedCount`.
  - A gap opens for a position nobody filed, one past the shared budget, one in an ungoverned pool, one
    whose tokens are not both registered, a gift not yet dismissed, and (V4) one in a pool whose hook has a
    remove-liquidity permission bit (bits 9, 8 or 0), which V4 does not value.
  - An instance whose valuation reverts counts as zero, as it does in the NAV.
- Fables: `filedLive` counts entries in both holders' whole buckets that still hold shares or owed fees.
  `unkeyed` counts governed instances with no registered PoolKey, which value nothing.
  - There is still no on-chain denominator, because ERC-6909 has no per-holder count. A range nobody filed
    is invisible here; the off-chain gate (every rangeId in an executed plan is known) is what catches it.
  - An instance whose valuation reverts counts as zero in `valued`, as in V3/V4. `filedLive` is read
    fail-closed: an entry counts live unless both liveness reads answer and prove it dead, so a hook that
    will not answer shows as a gap instead of shrinking the denominator. *(Corrected 2026-12-09, PR #353
    round-2 review: the first v2 build let one reverting instance revert the whole view.)*

### Why the V3/V4 jam cannot be closed on-chain

A denominator tied to an independent count of what the holder holds (`balanceOf`) can always be raised by
gifting. A denominator not tied to such a count cannot see an unfiled real position, which is the measured
incident class (17–20 Sep and 29–31 Oct 2026). So a gift still opens a gap. One consented `dismiss` closes
it, so the gap is transient and owner-clearable, never permanent. By design-time estimate (not measured),
clearing costs less than gifting: ~45–50k gas per dismissed id (two fresh slots: the list entry and the
id's record) against ~250k+ for one V4 mint. Past
`MAX_DISMISSED` still-held gifts, the gap stays open until the holder moves gifts out. Fables has no
denominator to jam.

### Uniswap V3 is indexed too

The V3 NonfungiblePositionManager is `ERC721Enumerable`, but its enumeration is the holder's whole NFT list,
and anyone can mint to any recipient. A walk bounded for the `eth_call` budget can be pushed past the real
positions by gifting dust ahead of them. That was reproduced on a kRHSPY fork at block 81,841,547 (6 Oct
2026, **simulated**): NAV fell 2.09%.

`UniswapV3SicklePoolsMeta` therefore values only NFTs filed in a consented `V3PositionIndex` (same base,
`ConsentedNftPositionIndex`, as `V4PositionIndex`). A V3 position nobody filed is not valued, and it shows in
`coverage`. The plain `UniswapV3PoolsMetaBalanceAdapter` on other chains is unchanged and still enumerates
on-chain.

### Gas bound (replaces the removed window bullet)

- Each instance walks at most `INSTANCE_BUDGET = 64` entries across both holders, Sickle first
  (ADR 0026 amendment). A bucket is at most 64, so the walk is bounded however the entries are split.
- Third parties cannot write buckets, so the walk holds only what the fund filed. The old dust-flood
  rationale for the cap no longer applies. One Fables caveat: a stranger can revive filed dead ranges (see
  `replace`), turning each cheap dead-entry read into a full valuation read until the holder removes them
  with `unfile` or `replace`.
- Cold pins on mocks (`vm.cool`, distinct ticks and pools, per instance):

| Adapter | Shape | Gas |
|---|---|---|
| V3 | 64 Sickle positions | 6.94M |
| V4 | 64 Sickle positions | 7.52M |
| V4 | 32 Sickle + 32 account | 8.18M |
| Fables | 32 Sickle + 32 account | 11.28M |

### Pool-key registry

- Both pooled adapters implement `IPoolKeyRegistry` (`registerPoolKeys`, `poolKeyOf(instance)`) and
  advertise it through ERC-165. Each stores the **full raw `PoolKey`**, so `keccak256(abi.encode(key))`
  re-derives the pool id and a successor can seed its keys from a predecessor without trusting it.
- V4 keys by pool id and is descriptive only: valuation reads each PoolKey off the position.
- Fables keys by its **namespaced instance** `instanceOf(poolId) = keccak256(abi.encode(ProtocolIds.FABLES,
  poolId))`. That lets the V4 and Fables adapters govern the same pool, because NAVCalculator lets only one
  adapter claim a coordinate. Fables' `positionId` stays `abi.encode(poolId)`.
- In Fables the stored `key.hooks` is load-bearing: it is the only hook the adapter calls for that instance.
  An instance with no key values nothing and counts as `unkeyed`.

### v1 indexes are not readable

The indexes already deployed on chain 4663 (`V4PositionIndex` at `0x025e980A…D301` and the v1
`FablesRangeIndex`) are open-filing v1 contracts with one unbounded list per holder. This source cannot read
them:

- All three adapters' constructors refuse an index whose `INDEX_VERSION()` is not 2
  (`UnsupportedIndexVersion`) or whose `SICKLE_FACTORY()` is not their own (`IndexSickleFactoryMismatch`).
  The NFT adapters also check `POSITION_MANAGER()`, and the Fables adapter refuses an index without the
  Fables-only `hookOf` getter. *(Round-2 review: only V4 checked, and only version and PositionManager.)*
- The deploy script resolves indexes only from the deployments JSON or a fresh deploy, and requires
  `INDEX_VERSION() == 2` and the expected `POSITION_MANAGER()` / `SICKLE_FACTORY()`.

Moving a fund means deploying v2 indexes and re-filing its live ids. The v1 views can be read off-chain to
list them.

### Operational prerequisites

- The Safe (the verified owner of the Sickle that holds the positions) must be able to call `file`,
  `unfile`, `dismiss`, `undismiss` and `setFiler` on `V3PositionIndex`, `V4PositionIndex` and
  `FablesRangeIndex`, plus `replace` on `FablesRangeIndex`. Either the Safe's Zodiac Roles policy grants
  those calls, or the Safe approves a filer bot once with `setFiler` and the bot files from then on.
- Without one of the two, no new position is valued after a re-centre. V3/V4 coverage shows the gap;
  Fables coverage cannot (no per-holder count), so the off-chain plan reconciliation is the only signal.
- Context item 1 above ("the holder cannot conveniently transact") still holds for the Sickle itself. The
  Sickle-owner and filer branches of consent are what route around it.
