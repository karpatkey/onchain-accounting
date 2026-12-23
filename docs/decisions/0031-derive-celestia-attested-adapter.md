# 0031 — Derive v3 balances: an attested member verified against Derive's Celestia blob commitment

**Status:** proposed (2026-11-20)
**Extends:** [0022](0022-attested-balance-adapter-family.md) (attested family). No change to `NAVCalculator` or to
the Merkl member ([0007](0007-merkl-trust-minimized-cache.md)).

## Context

A fund Safe that trades on Derive v3 keeps its collateral and positions on Derive's sequencer. Ethereum holds the
`VerifiableApp` (VAPP, `0xd330…58BB`): the current state root, an SP1 proof per batch (about every 10 minutes,
measured), and `celestiaLastCommitment()`, the Celestia share commitment of the newest batch's data blob, which
`getCelestiaAnchor()` returns with the trusted Celestia height and header hash. Derive publishes no state layout and
no per-account proof, so the root cannot be used directly.

Each batch's blob is public on Celestia. Its subaccount section was decoded (Rust bincode varints; evidence in
`derive-spike/docs/research/derive-v3-l1-verification.md`, addenda of 2026-11-19 and 2026-11-20). Every record holds
id, manager, owner, collateral entries (asset, `subId`, balance, interest index) and positions, and only subaccounts
that changed in the batch appear. A prototype (`derive-spike/onchain`) verifies a record's shares against
`celestiaLastCommitment()` and decodes it, tested on real batches and on a fork of mainnet.

## Decision

1. **A new attested member, `DeriveCelestiaAttestedBalanceAdapter`**, on `AttestedValueCache`:

   | Hook | Implementation |
   |---|---|
   | `_liveEpoch()` | `keccak256(abi.encode(height, headerHash, lastCommitment, stateRoot, lastOpTimestamp))` from `VAPP.getCelestiaAnchor()`, `VAPP.stateRoot()` and `VAPP.lastOpTimestamp()`; 0 while `lastCommitment` is 0 (nothing to prove against). Every `submitBatch` raises `height` (`_checkCelestiaHeads` requires `newHeight > prevHeight`), so the epoch moves at every batch, one that posts no new blob included. `stateRoot` and `lastOpTimestamp` are in the hash because the owner's `setCelestiaAnchor` writes any anchor and leaves both as they are: an earlier anchor written back revives an entry cached under it only while both equal their values at the submit. Then VAPP's root is the same, so no batch has changed the state since the submit, and the entry is still inside its own batch's 30 minutes. Each is needed: `submitBatch` accepts `minOpTimestamp == maxOpTimestamp == lastOpTimestamp`, a batch that moves the root but not the timestamp, and `newRoot == oldRoot`, a batch that moves the timestamp but not the root and would otherwise keep the entry live past its own batch's 30 minutes (option marks move with time). `stateRoot` is written only by `initialize` (before any entry), `submitBatch` (which raises the height anyway) and `setRoot` (which zeroes `lastOpTimestamp`, already a 0 read), so no fresh entry reads 0 early. |
   | `_verifyPayload(epoch, account, data)` | Refuse if VAPP's newest batch is more than 30 minutes old. Verify the blob's share 0 at index 0 and read the share count from it. For each subaccount in `data`: verify its shares against the commitment of the anchor the epoch hashes (read again with `getCelestiaAnchor()` in the same call), at their stated blob indices (the subtree layout comes from the share count, never from the submitter), require at least one share (`NoShares`) and consecutive indices, decode the record; require `owner == account`, zero perps; require the records of one submit to occupy ascending, non-overlapping byte ranges of the blob (`RecordsOverlap`); require `programVKey()` and `verifier()` equal the immutable values passed to the constructor (the reviewed pair at deployment). In the subaccounts that hold options or debt, have the pricer value every option and price at its signed spot every non-cash collateral balance except a positive one of an asset it has no spot for (booked whole, outside the equity), from the signed feeds in `data` (decision 5); require each such subaccount's own equity to be at least 0, and book its credit-only legs; sum per token, map each Derive asset id (collateral `subId` 0 only) to its Ethereum token through an immutable table, scale 12 decimals to the token's, and return every token the records cover or the account has cached, zero included (the base removes a cached token that comes to 0). |
   | `_isLive` | Live iff the stored epoch equals the live epoch, the batch is at most 30 minutes old by VAPP's proven `lastOpTimestamp` (the batch's `maxOpTimestamp`, an SP1 public input; the same bound refuses submits), and the program pins still hold. A batch since the submit moves the epoch, and so does a `setCelestiaAnchor` writing another anchor; one writing back the submit's anchor revives the entry only as `_liveEpoch()` allows. Measuring the age from the batch, not from the write, means a late first submit or a replay cannot make a stalled batch count again. |
   | `_liveValue`, `_assetLegs` | The attested amount; one `Collateral` credit leg per asset, net of options and debt. |

2. **What the proof binds, stated as 0022 requires.** The proof binds the decoded amounts to a blob whose share
   commitment equals VAPP's `celestiaLastCommitment()`. The member checks no Celestia inclusion (no data root, no
   Blobstream): the commitment is whatever VAPP stores, normally the blob-chain tip set by a proven `submitBatch`,
   but also any value the owner writes with `setCelestiaAnchor`, which takes no proof (Consequences, trust). It does
   **not** bind them to `stateRoot()`: VAPP's verified source shows the SP1 public values carry both the state roots
   and the blob-chain tip, but whether the guest program proves that blob equals the state transition is decided in
   the guest, which is not published. The owner wallet and subaccount id come from the
   same bytes. The asset table, the option-market table, the feed signer set and decimals are constants, not
   attested. Option values come from Derive's signed oracle feeds, not from the proof (decision 5).

3. **Written at settlement, not per batch.** The settlement guard holds `SUBMITTER_ROLE` and, in one transaction,
   calls `submit(safe, proof)`, then `getAccountNav`, then `processRequests`. No keeper resubmits each batch.
   Between settlements the Derive leg reads 0 (stale epoch); `attestations(safe, asset)` still returns the last
   proven value, epoch and time for dashboards. A token that came to 0 has no entry: the submit removed it
   (decision 5).

4. **Freshness by touching the account.** A submit needs the record in the blob VAPP commits to, and a cached record
   reads 0 at the next batch, whether or not it posts a blob. A batch without a blob leaves the commitment as it
   was, so the old record can be submitted again (Before acceptance 3). Before settling, a keeper moves a dust amount
   between two subaccounts the fund owns (`private/transfer_spot`, session key with scope 12 only, which Derive
   limits to same-owner subaccounts). No Ethereum transaction is needed.

5. **Options and USDC debt at Derive's mark and spot, from Derive's signed feeds; perps refused.** The record lists
   each option as (option asset, series, amount); the series packs expiry, strike (8-decimal USD) and a call flag.
   Derive's option asset ids come from `public/get_instrument` (`base_asset_address`: `0xd071…3623` BTC, `0x4bb4…1eb4`
   ETH, `0x7344…64d9` HYPE; quote USDC). Options are cash-settled in Derive's USDC cash asset, taken at $1, so
   every option is worth its value in cash: long rounded down, short rounded up.
   - **Equity per subaccount.** On Derive, buying an option without enough USDC borrows the USDC, so the balance
     goes negative (subaccount 122119: 0.12 HYPE, −3.89049674163 USDC, 10 × HYPE-20261127-75-C), and a covered call
     is collateralised by the underlying, not by cash. A subaccount that holds options or a negative balance is
     therefore valued as equity in USD, 12 decimals: cash at 1; every other collateral asset the pricer has a spot
     for at Derive's signed spot (a positive balance rounded down, a debt rounded up); options as above. A positive
     balance of a non-cash asset the pricer has no spot for (outside `CollateralSpot[]`, e.g. USDT) is booked in its
     full own units but adds nothing to the equity; a debt in such an asset is refused (`UnmappedSpotAsset`). **The
     equity must be at least 0 on its own.** Equity is never netted across subaccounts. The contract cannot prove
     the submitter showed every subaccount of the wallet, so this keeps omission safe: every submitted subaccount
     is worth at least 0, and leaving one out can only lower the figure. This assumes Derive has no recourse from
     one subaccount to another (see Before acceptance). A subaccount with only non-negative collateral and no
     options needs no price and is booked as is.
   - **Credit-only legs, in the fund's units.** The family refuses debt legs (0022, `DebtLegRejected`), so debt is
     netted before it reaches the book, per subaccount, and the spot-priced legs are worth at most the equity at the
     signed spot: (1) every non-cash asset with a positive balance stays in its own units (a HYPE-denominated fund
     needs HYPE legs to stay in HYPE units); (2) cash, options and every debt, a non-cash debt at spot rounded up,
     net into the cash token; (3) if that net is negative, the subaccount's priceable non-cash legs shrink by the
     shortfall, in record order, each by the units worth it at spot, rounded up (against the fund). Only assets with
     a spot in the pricer are priced. A positive balance without one (e.g. USDT) is booked whole beside those legs,
     outside the equity, and never shrunk, so it cannot cover a shortfall; if the priceable legs cannot, the submit
     reverts (`NegativeEquity`). A subaccount's shortfall is taken from its own legs, never covered by another
     subaccount's cash. Example (subaccount 122119): net cash = −3.89 + 10 × 0.2139 = −1.75 USD, so the 0.12 HYPE
     leg becomes 0.12 − 1.75 / 62.37 = 0.0919 HYPE and the cash leg 0. The NAV Calculator prices each leg at its own
     feed, so the USD total differs from the equity by that feed's spread to Derive's spot.
   - **A submit replaces the whole figure; a zero leaves no entry.** Every token the account has cached is settled
     again, as is every token the submitted records cover and the cash token whenever a subaccount was priced. A
     token that comes to 0 is removed from the cache (`_dropsZeroValues`) rather than kept as a live 0, so there is
     no live entry a third party could clear: the base runs `_beforeAdmit` on the zero, deletes the entry and emits
     `AttestationDropped(account, asset, submitter)`. After the fund's own fresh submit, a token absent from
     `assetsOf` is 0. A value that fell to zero (within one batch only prices move) replaces the earlier positive
     one, and a subaccount left out contributes nothing. Every subaccount that holds value must therefore be in the
     same submit, so the 8-subaccount cap is a per-fund limit, and a partial submit by any `SUBMITTER_ROLE` holder
     zeroes the value of the subaccounts it leaves out.
   - **Prices.** A submit carries Derive's signed spot, forward, rate and SVI vol items, as served by
     `public/get_latest_signed_feeds`. A separate immutable contract, `DeriveOptionPricer`, verifies them, prices the
     options and returns the signed spot of each non-cash collateral asset the adapter asks for (a constructor
     table `CollateralSpot[]` maps a Derive collateral asset id to the option market whose spot feed prices it:
     Derive marks HYPE collateral and HYPE options at one HYPE spot). A pure USDC borrow against HYPE needs the
     spot item alone. It is split out so the adapter stays under the EIP-170 size limit. This pricer prices the
     equity rule only; the price the NAV Calculator values a HYPE leg at is a separate feed read from the same
     batch ("A HYPE price from the same batch" below). The signing scheme is not
     documented by Derive; it is Lyra v2's `BaseLyraFeed` scheme, recovered from live data: EIP-712
     `FeedData(bytes data,uint256 deadline,uint64 timestamp)`, domain name `Lyra{Spot,Forward,Rate,Vol}Feed`,
     version "1", chain 957, verifying contract = that feed's Derive-chain address (12 addresses for ETH, BTC, HYPE,
     each checked against both signers). Every item must carry one signature from each of the pricer's fixed signers
     (today `0xe920…4f18`, `0xee68…e763`), be within its deadline, be at most 30 s ahead of the block
     (`MAX_FEED_CLOCK_SKEW`: Derive's clock against a block up to one slot behind; such an item counts as age 0), carry
     the `confidence` Derive publishes (exactly 1e18 for spot, forward and rate; at least 0.95e18, the recorded value,
     for vol: a lower value is Derive flagging the item, and the submit is refused), and be used; items that
     price a live option or a collateral asset must be at most 5 minutes old, and the spot, forward, rate and vol
     items of each live option must lie within 60 seconds of each other (`MAX_FEED_SPREAD`), so each option is valued
     from one snapshot rather than a mix the submitter picks from the 5-minute window. Markets are checked
     independently: Derive updates each market's feeds on its own. All live expiries of a market share its one spot
     item, so each expiry's forward, rate and vol must lie within 60 s of that spot; the proof builder refetches a
     market's feeds when they do not. The four kinds sit within 22 s of each other for every option in the recorded
     fetches. Without a pricer the adapter keeps the earlier behaviour: a negative balance
     ({NegativeBalance}) or an option is refused.
   - **Live option:** Black-76 on Derive's SVI slice. SVI as Derive publishes it: k = ln(K / SVI_fwd), clamped to
     ±4·sqrt(a + b·σ); w = a + b·(ρ(k − m) + sqrt((k − m)² + σ²)), capped at 144; vol = sqrt(w / SVI_refTau).
     Black-76 with F = spot + fwd_diff, τ in 365-day years, a total-vol cap of 24. The rate enters only through the
     discount e^{−rτ}, and a larger discount raises both call and put, caps included. A short is priced at the
     signed rate, so a negative rate raises its liability. A long is priced at the rate floored at 0, so it never
     reads above a mark that floors the rate (under-report). Whether Derive's mark floors a negative rate only
     decides how conservative the figure is (Before acceptance 4).
   - **Live option in its settlement window: refused.** In the last 30 minutes (1,800 s) before expiry, Derive's
     forward blends the running settlement TWAP into its price (Lyra v2 `LyraForwardFeed`). The pricer does not
     model that blend, so it refuses a live option that close to its expiry (`InSettlementWindow`); the settlement
     guard settles outside those windows. Once expired, the option is valued at the settlement price (next item).
   - **Expired option:** intrinsic value at Derive's settlement price, (currentSpotAggregate −
     settlementStartAggregate) / 1800 from the forward item stamped at the expiry; an empty or inverted window
     (currentSpotAggregate ≤ settlementStartAggregate) is refused, since it would settle at 0 and read a long put
     at its full strike. Checked against Derive's published settlement of ETH-20261116: 1819.511710943306, all digits.
   - **How close to Derive's mark.** On subaccount 108093 (177 options), from a snapshot where the feeds were
     identical before and after `public/margin_watch`, the same formula in Python matched Derive's marks with a
     median gap of 0.00008%, worst 0.10%, $0.08 on $46,629. Not bit-exact: Derive's pricing code is not public. The
     onchain library matches 50-digit references (N(x) to 1e-12, Black-76 to 1e-12 relative) and the Python
     reference to the micro-USDC on two real subaccounts.
   - **A real borrow, checked against Derive.** Subaccount 122119 (0.12 HYPE, −3.89049674163 USDC, 10 ×
     HYPE-20261127-75-C) read through the adapter from its record in the batch at Ethereum block 26,456,460
     (2026-11-20 12:59 UTC) and Derive's signed feeds of 2026-11-22 20:03 UTC: the legs are 0.091641218458 HYPE and
     0 USDC, worth 5.714964376689 USD at the signed HYPE spot (62.36237877291293). `public/margin_watch` read
     5.715103424349 in the same minute: the gap is −0.0024%, inside the 0.1% the test allows. The account had not
     changed between the batch and the capture (`margin_watch` balances equal the record's). Fixture:
     `test/integration/derive-celestia/hype_split_122119_cdp.json`.
   - **Licensing.** Lyra's open-source `SVI.sol` and `Black76.sol` are GPL-3.0/AGPL; nothing was copied. The math
     (`derive/DeriveOptionMath.sol`) is written from the published formulas.
   - Perps are refused: the record's per-perp fields beyond the amount are not decoded.
   - A collateral entry with a non-zero `subId` is treated as unmapped: a non-zero balance refuses the submit. What
     the field means for collateral is an open question (Before acceptance 4).

6. **In-flight value: skip the settlement window, do not value it.** Value between the fund Safe and Derive is in
   neither leg: a deposit queued in the `OnchainActionManager` (`0xE366…AD3`) until a batch applies it; a withdrawal
   the `WithdrawalOutbox` (`0x7c74…FA63`) rate-limits into its queue, paid later by permissionless `processQueue`;
   a withdrawal deferred after a failed transfer, paid by the owner's `deferredProcess`. A normal withdrawal is paid
   inside `submitBatch` itself. A withdrawal's debit is in a committed batch before any payout, and a new batch
   zeroes older entries, so in-flight value is only ever missing, never counted twice; and it matters only at
   settlement (decision 3).
   - **Check.** The settlement guard runs `script/test/derive-celestia-proof.py --preflight SAFE` immediately before
     it signs and settles only on exit 0 (1: something in flight, 2: a read failed). At one block, Ethereum only:
     no deposit, deposit-to-new-subaccount or withdrawal request from the Safe with an action id at or above
     `VAPP.consumedPublicAccIndex()`; no unpaid queued withdrawal, each read in the bucket it was enqueued in (a later
     `setBucketLimit` moves the Safe's bucket, not its old entries); no deferred one with
     `deferredWithdrawals(id) != 0`. The log scans start at deployment, or with `--since-eth` at the previous
     settlement's Ethereum pin, and need an archive RPC (about 2 s on Alchemy).
   - **Observed.** From the outbox's deployment to block 26,507,752 (2026-11-27): 187 of about 6,081 payouts were
     queued, all in the shared global bucket, each paid in full within 1,882 blocks (median 225, about 45 minutes);
     5 were deferred, all since paid. The check, run for one of those recipients (`0x1e1f…124b`) at its enqueue
     block 26,354,952, exits 1 on its 682,753.36 USDC queue entry, and 0 today.

7. **Shares on HyperEVM: the operator combines both chains at pinned blocks; the bridge legs join the check.** The
   fund subscribes and redeems on HyperEVM and reaches Derive from Ethereum, the same Safe address on both
   (`0x8c79…7476`). HYPE crosses over LayerZero V2: the HyperEVM native OFT adapter `0x1e04…9670` (eid 30367) locks
   native HYPE, the Ethereum HYPE OFT `0x0762…13e2` (eid 30101) mints and burns; `OFTSent` and `OFTReceived` share a
   guid. NAV is not computed on HyperEVM from this member (it reads VAPP on Ethereum): the operator adds the HyperEVM
   holdings (native HYPE + WHYPE), the Ethereum HYPE and this member's legs, each chain read at its own pinned block.
   - **Counting rule.** A transfer is counted on its source iff sent after the source pin, and on its destination iff
     received at or before the destination pin. Exactly once is right; both is a double count, which non-simultaneous
     reads make possible and which is the one way this setup can over-report; neither is in flight. `--preflight
     SAFE --hyperevm-rpc URL --since-eth N --since-hyperevm M` fixes both pins before it reads anything, classifies
     every transfer of the Safe since the previous settlement's pins and fails on anything not counted exactly once.
     A send whose receipt went to another address is a payout: counted at the source until sent.
   - **Checked on the real path.** hype-split's 0.12 HYPE (sent at HyperEVM 51,693,622, received at Ethereum
     26,450,116, deposited as action 8651 at 26,450,176, applied at 26,450,225), replayed at pinned blocks: settle
     before the send, skip mid-bridge, settle on arrival, skip while the deposit is queued, settle once applied, and
     skip (double count) with the HyperEVM pin before the send and the Ethereum pin after the arrival.
   - **Rejected for now:** relaying the attested value to HyperEVM over LayerZero (adds trust in its verifiers and a
     contract on each side) and proving Ethereum state there (no Ethereum light client on HyperEVM is known to us).

## A HYPE price from the same batch

The NAV Calculator values a leg only for a registered token, and Chainlink has no HYPE/USD feed on Ethereum, so the
HYPE OFT leg this adapter reports was invisible until it had a price. Every Derive batch blob already carries one:
the engine's own copy of its HYPE spot. **`DeriveCelestiaSpot_CustomPriceFeed`** (`src/prices/protocols/`) reads it out of
the blob with the same share proof the adapter uses, so the calculator needs no second oracle and no new party
beyond Derive's own batch. The price is in every batch, not only in batches that carry the fund's record.
  **Nobody signed this number**: it is not one of the signed items `public/get_latest_signed_feeds` serves (measured
  on 4 batches against a tick log of those items: 0 exact matches, the blob's timestamp is never served, and it sits
  within 3.5 bp of the served items within ±3 s; inside the minute's index candle in all 70 batches).

- **What the blob holds.** Near its end, one oracle-feed entry per currency, sorted by a 16-byte name; the entry is
  the engine's own copy of its HYPE spot, stored in the layout of a signed spot item (price, confidence 1e18, the
  entry's timestamp and a deadline = timestamp + 3600). Layout, decoded from 70 consecutive real batches (3 Dec 2026, about 9 hours) and the batch of 30 Nov 2026 the fork test uses,
  from the start `o` of the 16-byte name, in bincode varints: `o-18..o` the previous entry's trailer (a constant
  that ends every table entry, not HEMIBTC's alone: `fd 004a4d220f000000 fd 00a0db215d000000`); the name (`HYPE` +
  12 zero bytes); `01` (Some); the price
  (`fe` u128 in all 70, `fd` u64 accepted), USD scaled 1e18; the confidence, always exactly 1e18; three `fc` u32
  timestamps: t1 the item's own, t2 the deadline = t1 + 3600 exactly, t3 = t1 + 180. In all 70 batches t1 is 1 to 8 s
  before the batch's proven `maxOpTimestamp`, and `maxOpTimestamp` advances 600 s per batch.
- **What is proven.** The shares holding the entry verify against `VAPP.celestiaLastCommitment()` at their blob
  indices (tree shape from the proven share count, as in decision 1). So the price is exactly the bytes of the blob
  whose commitment VAPP stores: the newest batch's, or one VAPP's owner wrote with `setCelestiaAnchor` (decision 2;
  the feed's pins do not catch that either). **What is not:** the blob is not bound to `stateRoot()` (decision 2),
  and the entry carries no signature, so none is checked: the batch is the trust, Derive's sequencer authors the
  blob, as for the records.
- **Layout dependence.** Derive publishes no layout and the entry is found by its offset, chosen by the submitter.
  A submitter cannot alter the blob, but could present real bytes misaligned. The decode therefore pins about 60
  bytes (the 18-byte trailer, the name, the Some tag, the price and confidence tags, confidence = 1e18, three `fc`
  tags, t2 = t1 + 3600), so a misread needs that many attacker-controlled contiguous bytes in a blob the attacker
  cannot write. A layout change makes `update` revert; it never stores a wrong price silently.
- **Who chooses the price.** Derive's sequencer, once per batch. The submitter chooses only when to `update`, and
  only among batches VAPP still holds: one commitment, so at most the newest batch, and a price must be newer than the
  stored one (replay and older-price refusal). Derive's sequencer, or its owner turned hostile, can post any price;
  the same trust as the records.
- **Age rules.** The price's own timestamp t1 is the only age, never the block of the submit: `t1 <= lastOpTimestamp`
  and `lastOpTimestamp - t1 <= 300 s`; the batch must be at most 30 minutes old (the adapter's limit); a zero price
  is refused (price8 = price18 / 1e10 floored). A read is `stale` once t1 is 3600 s old and still returns the price
  (ADR 0029); `latestRoundData` reports `updatedAt = t1`, never in the future, and `answer = 0` while stale. Register
  the asset with heartbeat 3600, the feed's own (ADR 0025).
- **No owner, no setter, no upgrade.** VAPP, the program key, the verifier, the asset and the currency name are
  immutable; a program or verifier rotation makes `update` revert and the stored price ages out.
- **Proof builder and checks.** `script/test/derive-celestia-price-proof.py` (offline on a recorded blob, or online
  at an Ethereum block). Unit tests on real batches (the fund's fork block and three recorded batches), the other
  currencies' real entries (KHYPE, HEMIBTC, ETH) refused as another market, and synthetic blobs breaking each rule; a
  fork test on the real calculator and the fund's real record of subaccount 123861 at Ethereum block 26,528,462
  (`test/prices/protocols/fork/`).
- **Questions for Derive.** (1) Is the oracle-feed map of the blob a stable, documented format? (2) Does the SP1
  program bind it to the state transition? (3) A share-proof endpoint, which removes the layout dependence on the
  prover's offset.

## Alternatives considered

- **Derive-signed wallet value.** Needs Derive to build and operate a signer; the trust moves to its keys.
  Kept as a fallback.
- **Proof on every read** (`getAccountNavWithProofs`). Every consumer must build proofs, the NAV Calculator needs
  an upgrade, and NAV fails when proof sources are down. The family's `previewPositions(account, data)` already
  serves live UI checks without it.
- **Time-to-live liveness alone.** A trade inside the window spends collateral while NAV still shows it:
  over-report. The epoch stays the primary rule; the 30-minute cap only adds a bound for when Derive stops posting
  batches while its sequencer keeps trading, which the epoch alone cannot see.
- **Per-batch keeper or absence proofs.** Absence proofs average 2.8 shares per newer batch, and cannot use
  neighbours when the fund's id is the highest in the section (38 of 84 batches checked).
- **Value queued withdrawals with an outbox adapter** (`derive-spike` spec §3), so a settlement can go ahead while
  one waits. The queue is shared (the global `(0,0)` bucket): an unbounded walk lets any Derive user push it past the
  gas stipend, and `AdapterGasExhausted` then reverts every `getAccountNav`; a bounded walk returns a partial sum
  that the NAV Calculator accepts silently (it reads any other adapter revert as "nothing to report"). Entries also
  stay in the bucket chosen when they were enqueued. A per-fund bucket from Derive removes most of the delay instead.

## Consequences

- No NAV Calculator change; the member follows the Merkl pattern.
- The fund's Derive account may hold options, a USDC borrow against its collateral, and calls or puts covered by
  non-cash collateral; perps must be closed at settlement. The legs are the account's equity by Derive's model,
  before closing costs (taker fees, about 0.7% of the option value on 108093, and the bid/ask spread). A fund that
  wants those reflected applies a haircut at fund level.
- **Debt shrinks the non-cash legs.** A subaccount that owes more cash than its options and cash cover has the rest
  taken from its own non-cash legs (decision 5), so its HYPE leg reads less than the HYPE it holds. That is the
  right quantity for a HYPE-denominated NAV: the debt is carried in HYPE.
- **Residuals of the equity rule.** (a) Cash is taken at $1, as Derive's `margin_watch` does, while the NAV
  Calculator prices the USDC leg at its own feed: a USDC depeg moves the two apart. (b) The record's USDC balance
  excludes interest accrued since the subaccount last changed (`margin_watch` `pending_interest`, −0.0013 USD on
  122119 after two days), so a debt is understated by its accrued interest until the next posting; `margin_watch`'s
  `subaccount_value` excludes it too. (c) The submitter may pick any signed spot item from the last 5 minutes: the
  figure moves by the collateral's 5-minute price move on the covered part only. Options are the same, except that
  one option's four items cannot come from moments more than 60 s apart (`MAX_FEED_SPREAD`); a book hedged across
  expiries can be priced from moments up to 120 s apart, each expiry within 60 s of the market's one spot item.
  (d) Equity at least 0 is not Derive's margin rule: a subaccount can be liquidatable and still read its equity.
- **More trust:** the option values and the collateral spot rest on Derive's two feed signers, the same keys Derive's
  margin engine uses. They are not on Ethereum; rotating them means deploying a new pricer and adapter. A submit with
  options, debt or covered collateral needs feeds fetched within 5 minutes.
- **No submit in the 30 minutes before an expiry the fund holds.** A live option in its settlement window is
  refused (`InSettlementWindow`, decision 5), so the guard settles outside those windows.
- **Trust that remains:** Derive's sequencer authors the blob. VAPP's owner (Safe `0x62c0…90F7`, a 4 h timelock
  or a 6-of-8 Safe) can, without a proof:
  - call `setRoot`, `setVKey`, `setVerifier`. The vkey has rotated three times (blocks 26,101,785 and 26,110,967
    directly, 26,364,645 through the timelock, installing `0x00bc954f…`). The pins turn such a rotation into a
    refusal to read, not a wrong read.
  - call `setCelestiaAnchor(height, headerHash, lastCommitment)`, which writes any anchor and leaves `stateRoot`,
    `lastOpTimestamp`, `programVKey` and `verifier` as they are. Another anchor moves the epoch, so cached entries
    read 0; the epoch also hashes `stateRoot` and `lastOpTimestamp`, so an earlier anchor written back revives an
    entry only while both equal their values at the submit (`_liveEpoch()` above). Every check the member makes on a
    submit still passes, so the records of any blob the owner commits to are accepted until the last real batch is
    30 minutes old (the audit reproduced it with a self-built record against a mock VAPP). The pins do not catch
    this; only monitoring does.
  - upgrade VAPP: it is an EIP-1967 transparent proxy whose admin (`0x2c53…3781`) the same owner holds, and the
    pins read two getters of whatever implementation runs.

  Outside Derive, `verifier()` is Succinct's `SP1VerifierGateway` (`0x3B60…185e`), which routes a proof to a
  verifier by its first four bytes; its owner (`0xCafE…6878`) can add routes. Pinning the gateway address does not
  pin the verifier that runs (today route `0x5a093a2f`, not frozen). Rotation procedure: review the new
  program with Derive, deploy a new member with the new pair, swap it on `NAVCalculator`; the Derive leg reads
  0 in between. **Monitoring** (operator, offchain): VAPP's `CelestiaHeadBootstrapped`, `VKeyRotated` and
  `RootRotated`, its proxy's `Upgraded` and `AdminChanged`, the gateway's `RouteAdded` and `RouteFrozen`, and
  `verifier()` itself, which `setVerifier` changes without an event. Proposed, not yet implemented: the settlement
  guard does not settle while one of these is unexplained.
- **The format is reverse-engineered.** A format change makes proofs fail to decode: under-report, fail loud.
- **Share positions are proven; framing is a consistency check.** Celestia's commitment fixes a share's index only
  under the true tree shape, so the member reads the share count from share 0 and checks each share at its stated
  index: the decoded bytes are exactly the posted ones, in order. Where the record starts within them comes from
  the prover; the member requires the next record's head after it, or the previous record ending at it. The
  record's own span is at most 32 shares, counted from the share it starts in; a proof framed by the next record's
  head may carry one more share for that head, and no proof carries more than one share past the record
  (`TooManyShares`). The extra share admits a record that is first in its blob section, fills exactly 32 shares and
  ends on a share boundary: it has no previous record to frame by, and its next head lies in a 33rd share. Framing
  by the previous record needs that record's shares, from the one it starts in, and it may belong to anyone and be
  large (400 options span 39 shares), so those shares have their own cap (96, the boundary share included;
  `PreviousRecordTooLarge`) apart from the record's own 32; the previous record is walked, not decoded
  (`DeriveRecord.skip`). The fund still holds two adjacent subaccount ids and touches both, so each frames the
  other with a small record. The records of one submit must occupy ascending, non-overlapping byte ranges of the
  blob (`RecordsOverlap`). Without that rule one real record could be read twice: a record whose id is between
  65,536 and 65,791 holds, eight bytes in, a valid head of a record with id 0, so the same owner and body decoded
  under two ids.
- **A submit replaces the account's whole Derive figure, a deliberate departure from 0022 §3.** The family's rule is
  a per-element upsert that never drops an omitted element. This member instead settles every token the account has
  cached again, and removes a token that comes to 0, so a later submit that leaves a subaccount out reads that
  subaccount's value as 0 instead of keeping it from an earlier valuation in the same batch (which, mixed with the
  new legs, could exceed every valuation). Replacing can only lower the figure. The cost: every subaccount holding
  value must be in one submit (decision 5), and a `SUBMITTER_ROLE` holder can zero the subaccounts it leaves out
  until the next full submit.
- Clears stay permissionless and stale-gated (0022): anyone can remove an entry that already reads 0. The only
  other removal is the role-gated submit's own verified zero (decision 5). Under-report only.
- Ethereum only, where VAPP is. A fund whose shares live on another chain combines the chains offchain (decision 7);
  the Derive leg itself is still read on Ethereum.
- Collateral assets need an Ethereum price feed, unless the fund is denominated in the same asset; for HYPE it is `DeriveCelestiaSpot_CustomPriceFeed` (above). Options need none: they are valued in USDC by the pricer. The pricer's `CollateralSpot[]` table (append-only at deployment) names the collateral assets it can price at Derive's spot. In a subaccount that is priced, a positive balance of an asset outside it is booked in its own units, adds nothing to the equity and is never shrunk; a debt in such an asset is refused (`UnmappedSpotAsset`). An option in a market the pricer does not list is refused (`UnmappedOption`).
- Celestia retention is unknown; the keeper archives the blobs it proves against.
- **A settlement can wait for in-flight value** (decision 6): while the fund's own deposit is unapplied or its
  withdrawal is queued or deferred, no NAV is struck; the longest queue wait so far was about 6.3 hours. The check
  runs before the settlement transaction, not inside it, so the guard runs it immediately before signing. A
  deposit's `fallbackRecipient` receives the funds if Derive cannot apply it, and the check clears once the action
  is consumed: the fund names its own wallet as fallback.

## Implementation

`src/balances/AttestedBalanceAdapters/DeriveCelestiaAttestedBalanceAdapter.sol` with `derive/DeriveRecordReader.sol`,
`derive/CelestiaShareProof.sol`, `derive/DeriveRecord.sol`, `derive/DeriveOptionPricer.sol` (+
`IDeriveOptionPricer.sol`) and `derive/DeriveOptionMath.sol`, and the HYPE price feed
`src/prices/protocols/DeriveCelestiaSpot_CustomPriceFeed.sol`. `DeriveRecordReader` is an external library (share
proofs, record decoding and framing) split out to keep the adapter under EIP-170, as ADR 0010 did for NAVCalculator:
the adapter is linked against it at a pinned CREATE2 address (`foundry.toml` `libraries`, `LibraryPins`,
salt `("DeriveRecordReader", 1)`), and `LibraryPinConsistency` checks both the pin and the link. No deploy script
covers the adapter yet; the one that does must CREATE2-deploy the library at that address (canonical factory
`0x4e59…956C`) before the adapter, or every submit DELEGATECALLs empty code and reverts. The pricer's constructor is `(OptionMarket[] markets, address[] signers, CollateralSpot[]
collateralSpots)` and refuses a feed contract listed twice; `values(feeds, options, spotAssets)` returns the option
values and the verified spots. The adapter's constructor refuses a non-cash Derive asset mapped to the cash token.
Payload: `abi.encode(ShareProof, SubaccountProof[], bytes feeds)` with
`feeds = abi.encode(IDeriveOptionPricer.Feeds)` (a nested `bytes`: decoding the feeds in the same tuple overflows the
stack under via-IR). Proof builder: `script/test/derive-celestia-proof.py` (about 1 s for the newest batch: one
Ethereum call, one Celestia block, and one signed-feeds call per priced currency). For records valued as equity (options
or a negative balance) it also writes the signed feed items they need, collateral spots included, and an `expected`
amount per token that mirrors the adapter's equity booking with a float reference of the pricer; a token that comes
to 0 is left out of `expected`, since the adapter removes it. It mirrors the adapter's caps and its collateral `subId`,
spot-less-collateral and negative-rate rules (a short is priced at the signed rate, a long at the rate floored at 0).
Its settlement-window check refuses an option within 1,800 s plus `MAX_FEED_AGE` (300 s) of expiry, because the
submit lands after the fetch; it runs before any feed is fetched, as no fetch can cure it. Each HTTP request makes up
to 4 tries, one curl process each, 120 s per try, with 1, 2
and 4 s pauses between them; it retries a curl failure and HTTP 408, 429 and 5xx, not another 4xx. A retried
status's `Retry-After` in seconds (as a 429 or 503 sends) sets the pause instead, up to 15 s; a longer one is raised
at once, so a request takes at most 525 s. Celestia blocks use the same request retries: a node behind answers HTTP
500, which is retried, and a 4xx error is reported at once. An error carries the curl exit code or HTTP status and
the provider's message, never the URL. Feed responses are cached per currency with their arrival time; a currency is
fetched when it is not cached. The builder values first and reports at once a refusal no refetch can cure; it
collects every refusal of a valuation that a refetch may cure and reports them together. A live item is stale when
older than the pricer's 300 s minus 60 s of headroom for inclusion. A passed expiry lacks its settlement item when its
forward item is missing or its timestamp is not the expiry. A market's live items must lie within 60 s of its spot.
Derive's feed time for a currency is the newest live forward still within its deadline, else its spot: the forward
feed publishes the settlement item, and a passed expiry's own forward stops at the expiry. The builder first reports
a stuck feed, naming its currency: a stale item, or the feed time of a currency lacking a settlement item, already
more than 240 s old when its response arrived. Next it reports a settlement item no refetch brings, naming its
currency and expiry: the currency has no feed time, or one 60 s or more past that expiry; the operator values again
later. Otherwise it refetches in one round the currencies with a stale item or lacking a settlement item, and every
needed currency when items spread: after a 3 s pause when an item is unpublished or items spread, else at once, as
stale items aged in the cache or while other currencies were fetched. A valuation makes up to 5 fetch rounds (about
12 s of pauses). Known limit: a forward feed frozen longer than its items' signature lifetime (about 1 h) while the
spot is fresh is dated by the spot, so it reads as an unpublished settlement item, not as a stuck feed.
Caps: 8 subaccounts per
submit; a subaccount record's own span of 32 shares from the one it starts in
(about 330 options), plus one share for the next record's head; up to 96 shares for a framing previous record, the
boundary share included; 8 tokens per account, 8 option markets, 32 feed items of each kind. The per-transaction gas
cap (16,777,216, EIP-7825) binds before these caps. Measured 2026-12-04/05: a share of an option-dense record the
submit values costs
about 105–118k execution gas (the record is decoded), plus about 1.6 KB of calldata; a framing previous record is
walked, not decoded (`DeriveRecord.skip`), so a submit framed by a 990-option predecessor (a 95-share proof) costs
3.36M in total (10.62M when it was decoded) and one framed by a 400-option predecessor 1.28M (4.17M). The caps' worst
case (8 × 128 shares) cannot be mined; the guard submits the fund's own few small subaccounts, each framing the other.
Gas: a submit for subaccount 117522 (8 options, 4 expiries, 2 markets) costs about 1.07M (1.02M before
`DeriveRecordReader` was split out: the DELEGATECALL copies each proof's shares across).
Tests: the family conformance kit (`DeriveConformance.t.sol`), unit tests on synthetic blobs and signed feeds (long
and short options on credit, covered calls and puts, a pure USDC borrow, deficits, rounding), real batches (including
two option books priced from Derive's real signed feeds, an expired ETH series at Derive's published settlement,
subaccount 122119 with its USDC borrow against `margin_watch`, and a fixture the proof builder wrote unedited, matched
to its reference), math vectors (`derive/DeriveOptionMath.t.sol`), the proof builder's own suite
(`script/test/test_derive_celestia_proof.py`: decoder, feed selection, its reference on the same real books, and the
in-flight preflight against a stubbed chain), and a fork test against the real VAPP at a pinned block. In-flight
preflight: `--preflight SAFE` in the same script (decision 6). Plan: `docs/plans/2026-11-27-derive-in-flight-value.md`.

## Before acceptance

1. One real `transfer_spot` confirms that it re-emits both records; record Derive's fee and minimum.
2. Roles change to let the fund Safe register a scope-12 session key (refused today, checked by simulation).
3. **Blocks acceptance.** Ask Derive whether a batch can advance `maxOpTimestamp` without posting a new blob. VAPP's
   `_consumeCelestia` raises the Celestia height at every batch but does not require
   `newLastCommitment != prevLastCommitment`. The epoch hashes the height, so a cached record reads 0 at such a batch.
   Its proof still verifies, though, since the commitment equals its value at the submit: if the guest allows such a
   batch, a `SUBMITTER_ROLE` replay of the same proof is accepted under the new epoch, with `lastOpTimestamp` moved
   forward, while the account may have traded. No onchain check closes that replay. Also ask whether the SP1 program
   binds the blob to the state transition, and to route owner functions through the timelock. Ask when
   `setCelestiaAnchor` is used in production. Also ask for a share-proof endpoint for the newest batch: it adds no
   trust (the adapter checks every proof against Ethereum) and removes the dependency on public Celestia nodes.
4. Ask Derive to confirm in writing that a subaccount's losses never reach another subaccount of the same owner
   (the per-subaccount equity rule rests on it), and that `margin_watch` `subaccount_value` (cash at 1, collateral at
   the spot index, options at the mark) is the account's equity, with borrow interest accruing outside the record.
   If recourse exists, the adapter must require the full set of the fund's subaccounts in every submit, which needs
   an onchain list of them. Ask what the fields the member skips or ignores mean: the collateral `subId` (refused
   when non-zero) and interest index (if balances are index-scaled, a debt read unscaled is understated),
   `managerId`, the perp fields and the four tail varints. Ask whether any user-chosen record field can carry 20
   arbitrary bytes: framing at a prover-chosen offset rests on no other user being able to write the fund's owner
   address into the blob. That concerns foreign bytes; reading the fund's own record a second time at another
   offset is closed by the non-overlap rule (Consequences). Ask whether Derive's mark floors a negative rate at 0.
   Pricing does not wait on it: a short is priced at the signed rate and a long at the rate floored at 0, so the
   answer only decides how conservative the figure is.
5. Audit pass, deployment config and the settlement-guard integration. The HYPE price's deploy entry is
   `custom-price-feeds/1.json` `DeriveHypeSpot`; it was `"enabled": false` until 5 and 5a close, and enabling it adds
   the `HYPE` asset to `nav-config/assets-and-price-feeds/1.json` in the same change (`src/prices/PRICE_ADAPTERS.md`);
   re-read VAPP's `programVKey()` and `verifier()` onchain before `03` runs. **Enabled on 23 Dec 2026 ahead of 5 and 5a**
   (a decision of the repository's owners, taken with the audit and Derive's answers still open) for the feed already
   deployed at `0xd5ba940da64F62074df22aD94F44375AA6B9934f`: its code equals a clean compile of this tree with every
   immutable masked, and `PINNED_VKEY` and `PINNED_VERIFIER` equal VAPP's `programVKey()` and `verifier()` that day, so
   `03` skips it and the address is recorded in `deployments/1.json`. Registering it on the NAV is a separate
   Security Council operation behind the 3-day timelock.
5a. Derive's answers on the blob's oracle-feed layout (section "A HYPE price from the same batch"); until then the
   price depends on a reverse-engineered layout.
6. One deposit and one withdrawal of the fund's dust: record the queue-to-batch time, confirm the payout in a
   `submitBatch` transaction, and see the preflight exit 1 while each is pending, then 0. Ask Derive for a per-fund
   withdrawal bucket (`setBucketLimit`) sized to the fund's flows.
