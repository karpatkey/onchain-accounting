# Immutable NAV architecture: per-fund declarations, immutable modules, NAV-checked settlement

Status: draft for review. Research branch `research/fund-infra-pocs` (PR #375). Nothing here is deployed.

## 1. Problem

Two problems share one cause.

1. **Settlement prices are not checked on-chain.** `kpkShares.processRequests(approve, reject, asset, price)` takes the
   operator's price. The only bound is ±30 % against the last settled price per asset
   (`onchain-investment-vehicles/src/kpkShares.sol` `_validatePriceDeviation`, `MAX_PRICE_DEVIATION_BPS = 3000`), and
   it has three gaps: a call with empty approve/reject lists still stores the price, so calls compound
   (1.3 → 1.69 → 2.2×); an asset's first settlement is unbounded; 30 % admits a 1.20-vs-1.00 price.
2. **The NAV cannot be read inside a transaction.** Today's `NAVCalculator.getAccountNav` scans every registered adapter
   and instance for the account. Measured on mainnet and Robinhood forks it costs 17.2–17.5M gas for the Ethereum
   funds and 6.4–30.4M for the Robinhood funds, over the 16,777,216 per-transaction cap (EIP-7825) for seven of the
   eight funds.

Both come from the same design: valuation is a global scan, so its cost tracks the registry, not the fund.

## 2. Target

Value each fund from **its own declaration**, with **immutable code**, and let settlement **refuse** a price that
does not match that value.

```mermaid
flowchart LR
  OP[operator member] -->|execTransactionWithRole| R[Roles modifier]
  R --> S[operator Safe]
  S -->|processRequests| G[SettlementGuard - immutable]
  G -->|fundNavLean| FC[FundConfig - immutable, per fund]
  FC --> M[modules - immutable, per protocol type]
  FC --> F[locked feeds]
  M --> P[(protocols)]
  G -->|within tau| K[kpkShares]
```

### 2.1 Components

| Component | Code | Mutable data | Who writes it |
|---|---|---|---|
| **FundConfig** (one per fund) | immutable | declared positions; runtime coordinates (§3.3); locked feed config per asset (§3.4); asset and wallet-token tables | positions and feeds: the fund's mandate admin behind a timelock. Coordinates: the fund's own Safe action path, plus keepers the curator lists in `coordinateSubmitter` for positions opened outside it (ADR 0030 semantics); removal permissionless on proven death |
| **Modules** (one per protocol type and version) | immutable | none | — (exception in the prototype: the ether.fi coordinate module and its action wrapper pin one FundConfig, so they serve one fund; a fund-agnostic wrapper is not built) |
| **Module registry** | immutable | which modules exist | timelocked governance (§5); this is the new upgrade key |
| **Feed registry** (the price half of today's NAV calculator) | immutable | registered primary and monitor feeds, heartbeats, divergence thresholds per asset | timelocked governance |
| **Custom price feeds** (composites, e.g. wstETH) | immutable, one contract each | none | replaced by registering a new one |
| **Merkl reward store** (one, shared) | immutable, ownerless | per (account, token): the keeper-submitted unclaimed amount, the proven cumulative and the submission time | keepers the account (the fund Safe) approved; each non-zero amount is capped by a proof against the live root minus the Distributor's `claimed`, and a zero amount needs no proof (§3.1) |
| **Attested values** (Derive) | immutable modules; proof program pinned | roots, epochs, attested amounts | proofs and keepers, under ADR 0022 and ADR 0031 (on PR #372, not yet merged); anyone may clear an entry whose live value is 0, and every epoch change makes entries stale until re-attested, so the settlement read does not use them (§3.7) |
| **SettlementGuard** (one per fund) | immutable | none | — |
| **Reporting reader** (dashboards; replaces `getAccountNav` for declared funds) | immutable | none | — |

Today's UUPS NAV calculator reduces to the two registries. Every component that values or checks a price is
immutable code.

## 3. Design

### 3.1 Declared positions

FundConfig (PR #375, `poc/fundconfig/FundConfig.sol`) already holds a fund's positions as `(moduleId, instance)`
pairs and derives the permissions of one Roles clone from them. That does **not** by itself make the declaration
complete: FundConfig does not disable other Safe modules, constrain owner transactions, or replace routes that create
exposure without recording it (for example `UniswapV3LpModule` grants raw `mint`, and its accounting finds positions
by enumeration). Completeness is therefore a cutover condition (§6), enforced by: an inventory of every effective
execution route on the fund Safe (owners, every enabled module, every Roles clone); removing or constraining routes
that can create or move exposure unrecorded; atomic recording for every permitted lifecycle action (§3.3); and a
fail-closed coverage check wherever discovery still depends on a keeper.

**Ingress: tickets the fund did not create (activation gate, §8 item 6).** Anyone can create a withdrawal ticket owned by the fund Safe: an outsider minted ether.fi requests to the Safe for 0.001 ETH, while 1e12 wei reverted (round-6 review check on the fork, not a committed test; the committed test gifts 0.1 eETH once). A read that refused to run while the Safe owned unrecorded tickets therefore let a third party freeze settlement: 257 gifts fill the 256-coordinate cap, after which nothing can be recorded and every read reverts (same review check). The read now values recorded coordinates only (`fundNavLean`; option A, chosen by the user 2026-12-04). This is safe in one direction: tickets the fund creates are recorded atomically by the action wrapper, which must be the only route its permissions allow (§3.1, §8 item 2), so an unrecorded ticket is a gift, and leaving it out can only understate NAV. Filing stays keeper-only (`submitFor` by a keeper in `coordinateSubmitter`; confirmed by the user), because permissionless filing would let a griefer fill the keeper share (224 of 256) with dust tickets and push read gas up (256 recorded tickets read for 8,281,666 gas in the same review check). Holders other than the Safe (Sickles) need the same route restriction.

The bias is one-sided but not neutral: until a gift is filed, NAV is understated by its value, so subscriptions settle slightly cheap (favouring new subscribers over existing holders) and redemptions slightly low (favouring remaining holders). Gifts are a windfall the fund did not have before, and a keeper files any worth counting. There is one coordinate counter: keeper filings stop at 224 of 256, so keeper-filed gifts can shrink the wrapper's headroom to 32 but never below; the curator's `addPosition` can also record coordinates up to 256, so the curator, not a keeper, could exhaust it. An unfiled ticket also cannot be claimed through the wrapper (`claimAndCleanup` needs a recorded ticket); a keeper files it first.

The same rule covers Compound III collateral. Comet's `supplyTo` lets anyone credit collateral to the Safe, and the fund's leaves admit only the base token, so collateral is always a gift: `CompoundV3Module` ignores it in both the read and `hasHolding` (gifted WETH collateral leaves USD Alpha's read unchanged and does not block removing an empty position, `FundConfigCompare.fork.t.sol`). A base borrow still reverts the read, and nobody can open one: an outsider cannot borrow for the Safe, and Comet turns a withdraw beyond the supplied base into a borrow against any collateral, gifted or not, so the `withdraw` leaf caps `amount` with a Roles `Custom` condition (`CompoundV3Module.check`) to the live supplied balance or `type(uint256).max` (Comet's full withdrawal). With 10 WETH gifted, an over-withdraw is refused by Roles (`ConditionViolation`) and no borrow opens (fork test).

**Merkl: unclaimed rewards are counted from keeper submissions capped by a proof, and the read reverts when they are stale (decision 2026-12-05, option F, replacing option C of 2026-12-04).** Leaving unclaimed rewards out put settlement NAV below today's NAV by 0.65 bps (BTC Alpha), 6.63 bps (USD Alpha), 12.92 bps (XAUt Yield) and 32.67 bps (cbBTC Carry) at the fork block (r9 run: unclaimed Merkl value ÷ `fundNavLean`), a gap that grows until the fund claims, and let every subscription buy a share of rewards existing holders had earned. Option C counted every amount Merkl's live root proved, through an ownerless store anyone could write. That is exploitable because unclaimed rewards are revocable: after a campaign ends, its creator or an operator the creator authorized can call `DistributionCreator.reallocateCampaignRewards` (mainnet proxy `0x8BB4C975Ff3c250e0ceEA271728547f3802B36Fd`), and Merkl's engine redirects the unclaimed rewards in a later root. The call does not check whether the source has claimed, and nothing in the contracts bounds the amount (research note of 2026-12-05 against the pinned `merkl-contracts` source and the verified implementations; not a committed test). A leaf is cumulative per token across every campaign paying the account, and anyone can fund a campaign paying the Safe, so an attacker could fund one, let settlement count it, redeem at the inflated price, then reallocate the rewards to itself, gaining its share of the fund times the campaign amount. Claimed tokens are irrevocable: `Distributor._claim` transfers the delta and no later root takes it back. The shared attested cache is no alternative: anyone may delete an entry whose live value is 0 (`AttestedValueCache.clearAttestation`), and every root activation makes entries stale until re-attested (review 8).

`MerklRewardStore` therefore records, per (account, token), an unclaimed amount submitted by a keeper the account itself approved (`setKeeper`, a Safe transaction; approvals are per account and revocable). The keeper counts only campaigns from creators on an off-chain allowlist. The store verifies a proof of the account's cumulative against `getMerkleRoot()` and refuses an amount above that cumulative minus the Distributor's `claimed`; it also refuses a cumulative above `type(uint208).max` (Merkl's `Claim.amount` width), a non-zero submission under a zero root, and a submission when `claimed` already exceeds the proven cumulative (the keeper then submits 0). A zero amount needs no proof, so a token without a leaf stays fresh. The latest submission replaces the previous one; an entry is the amount, the submission time and `claimed` at submission, in two storage slots, and a submit costs about 99,600 gas when the account has never claimed the token and 119,361 when it has (r21). For scale, the keeper's batch to the deployed adapter in the fixture transaction (`0x0dd989a1…`) used 488,255 gas for 7 pairs (its receipt, read with `cast receipt`; not like for like, since that batch also carries campaign records). `MerklRewardsModule` (lean kind 7) has an immutable `MAX_AGE` of at most 7 days, so a fund picks its age by declaring through a given module deployment (36 h is the proposed value; the suite deploys 7 days, 2 hours and 1 minute; changing it is a timelocked `replacePosition`). The read reverts `MerklRewardStale(token, submittedAt)` when the token was never submitted or the latest submission is older than `MAX_AGE`: a missing value would price shares below NAV, and a stale one can overstate after a reallocation. Otherwise it counts the submitted amount minus everything the Distributor paid the account since the submission (`claimed` now − `claimed` at submission; `claimed` never decreases, because a claim below it underflows in `Distributor._claim`). A claim therefore moves the value to the wallet pass without counting it twice, including when a later root lowered the leaf because a campaign the keeper excluded was reallocated: capping by the stored cumulative instead would keep counting tokens already paid (review 12). The live `claimed` read is a staticcall capped at 50,000 gas that copies at most two words; it counts 0 unclaimed when the read fails, burns its gas, returns less than the deployed layout, reports a claim timestamp in the future (this catches a reordered `Claim` struct only when the decoded word exceeds `block.timestamp`), or returns less than `claimed` at submission. Reading `claimed` as 0 instead would count every past claim again. Cumulatives are **not** monotonic: `docs/operations/merkl-proof-submitter.md` treats a decrease across a rotation as legitimate, and an adapter unit test names revoked or clawed-back campaigns as the cause (ADR 0007's statement that Merkl guarantees monotonic cumulatives is out of date on this point).

**Creator allowlist governance (decided 2026-12-05: approver roles and admission criteria confirmed by the user; not built).** The allowlist is a reviewed file in the repository, one list of campaign `creator` addresses (as recorded by `DistributionCreator`) per fund Safe, each with the protocol it belongs to and the campaign the fund entered. It changes only by pull request with two approvals, one from operations and one from risk; the chain does not enforce it. A creator is admitted when it is the protocol whose incentive the fund deliberately joined, the address is that protocol's documented campaign creator, and the reward token is declared and priced for the fund; an address that merely funded a campaign paying the Safe is not admitted. The keeper reads the list at a pinned commit and logs that commit with every submission, so any submitted amount can be recomputed from the commit, the root and the Merkl API. Removing a creator takes effect at the next submission, and the operator resubmits at once instead of waiting for the schedule. The rejected alternatives: an on-chain list per fund is visible on-chain but cannot be enforced either, because the filtering still happens off-chain, and costs a Safe transaction per change; two keepers co-signing would stop a single stolen key from overstating, at the price of two operators and a freeze whenever either stops. Revisit co-signing if the counted unclaimed value grows large relative to a fund's NAV.

**Reward tokens and pull wrappers (decided 2026-12-07; not enforced on-chain).** A Merkl reward token is declarable only if it is the fund's quote asset or an asset the fund already declares with an adopted feed. Disposal is then not a settlement concern: a claimed reward is a priced wallet balance, and converting it is ordinary rebalancing through the fund's swap routes (§7 item 5). At the fork block every reward in the keeper's fixture was USDC, either native or `0x4045FcF5…` "USD Coin (wrapped)", a Merkl `PullTokenWrapperAllowImmutable`. On a claim the wrapper's `_beforeTokenTransfer` pulls the underlying USDC from its `holder` into the Safe, and `_afterTokenTransfer` burns the wrapper because the Safe is not an allowed holder, so the Safe ends with USDC. A pull wrapper is declared by the token it delivers: its price source must resolve to that token. Its rewards are not prefunded, so the `holder` (or the wrapper's governor) can stop or shrink a payout by cutting the holder's allowance or balance, through the per-recipient override of the delivered amount, or through `toggleAllowance` and `setHolder`. A pull-wrapper campaign is therefore admitted to the allowlist only when its `holder` belongs to the same protocol as the admitted creator; that protocol is then trusted for the payout as well as the allocation. At the fork block this covered 17,527,321 wrapper units (17.53 USDC) unclaimed by USD Alpha.

**Trust that remains, and who bears it.** A compromised keeper key can overstate up to the proven unclaimed amount (it still needs value under the live root, for example a campaign the attacker funds) or understate down to 0, since a zero submission needs no proof. An allowlisted creator can still reallocate, and the reallocated amount stays in the read until the keeper resubmits or `MAX_AGE` passes; a pull wrapper's holder can likewise leave a counted amount unpayable until then. Merkl governance revoking a root leaves an entry proven under it counted for as long, because the store keeps no root check. Overstatement moves value from remaining holders to redeemers; understatement, and rewards accrued or filtered out since the last submission, move it from redeemers to subscribers. A keeper that stops submitting freezes settlement after `MAX_AGE` rather than mispricing it. A campaign the keeper excluded cannot move value: it is never counted, and whatever a claim pays is subtracted from the submitted amount.

Fork tests (`FundConfigCompare.fork.t.sol`) submit the proofs from the keeper's real `submitProofsBatch` to the deployed adapter (`test/integration/merkl-submit-26546506.json`, 7 (Safe, token) pairs over 5 Safes; its root is live at the fork block). With those proofs:
- a full-trust submission reads unclaimed rewards at exactly the deployed adapter's value, and a filtered one (a third of it) reads exactly the submitted amount;
- a non-keeper submission, a self-approved outsider, a revoked keeper, an amount above the proven cumulative minus `claimed`, an invalid proof, a cumulative above uint208, a zero root and a `claimed` above the proven cumulative (the last three mocked) are refused; a zero submission needs no proof and reads 0; a zero or over-7-day `MAX_AGE` and an instance with high bits set are refused;
- under a module with a 1-minute `MAX_AGE`, the read passes at exactly `MAX_AGE` and reverts `MerklRewardStale` one second later; a never-submitted declared token reverts too; a second module with another age cannot declare the same token (`DuplicateCanonicalPosition`);
- a real `Distributor.claim` through the fund's Roles clone (227,068 gas) leaves the read unchanged and the unclaimed leg at 0; a repeat claim transfers nothing and refreshes the claim timestamp; Roles refuses a claim for another user or an undeclared token, and with two reward tokens declared it claims each token on its own and refuses batches mixing the two tokens, adding another user or adding another token;
- after a filtered submission, a claim of a leaf lowered by the excluded remainder (`claimed` mocked to the post-claim value) leaves the trusted amount counted once, and a smaller payout leaves the unpaid trusted remainder counted;
- a reverting, short or future-dated `claimed` (mocked) reads 0 unclaimed; a Distributor whose code is `INVALID` (etched) leaves a 400,000-gas read succeeding with 0 unclaimed;
- a Merkl declaration and a wallet declaration of one token count the balance once.

Attested caches (kind 4) are refused at declaration.

**Scope of the rule.** The rule says state a third party pushes onto the Safe is ignored if it can only add value, or impossible to create without the fund. It holds for ether.fi tickets and Compound III collateral. Merkl rewards are counted although anyone can create a campaign paying the Safe, because a third party cannot write the store: only keepers the Safe approved submit, the keeper counts only allowlisted creators, and every amount is capped by the proof minus the live `claimed` (the residual trust is stated in §3.1). `MerklRewardsModule.hasHolding` is always false, so rewards never block removal. Once the Safe claims a stranger's campaign in a declared reward token, the tokens are wallet balance and turn on that token's price read exactly as wallet dust does, so a stale feed for it then reverts the read. The rule does not hold for state the fund's own leaves can also create: Aave aTokens (`supply(onBehalfOf=Safe)`), vault shares (`deposit(receiver=Safe)`), base supply on Comet (`supplyTo`) and wallet tokens (including a declared reward token sent directly) are counted, so an outsider can send dust that turns on a price read; if that asset's feed is stale, depegged, divergent or has no healthy monitor, the read reverts. Dust of a wallet token blocks removing the asset's last declaration (wallet coverage); dust of a receipt blocks removing the position itself (`hasHolding` in the Aave, Morpho and Compound modules), and can be sent again ahead of a timelocked removal. That case belongs to the stale-price and dust policy (§7 item 2, §8 item 5). Aave debt cannot be pushed: borrowing on the Safe's behalf needs credit delegation, which no leaf grants. A recorded ether.fi ticket that ether.fi's admin invalidates reverts the read (`InvalidOwnedRequest`) with no curator exit until it is revalidated.

### 3.2 The read: `fundNavLean`

Prototyped on branch `research/immutable-nav` (`poc/fundconfig/`, `poc/settlement/`). All bullets describe the current code.
- **Current dispatch.** Each declared position stores one leg per receipt (or per asset when there are no receipts), with a kind and an index into the fund's asset table. `fundNavLean` runs a position pass, a wallet-token pass, a price pass over the assets it needs, then a valuation pass; it has no nested loops over positions. Kinds: 0 declared for Roles and reporting only (no lean read; `fundNavLean` reverts `FundNotSettlementEligible()` while one is declared); 1 receipt-token balance is the underlying amount (e.g. Aave supply); 2 receipt-token balance is debt, subtracted from NAV; 3 ERC-4626 shares via `convertToAssets` (Morpho, Vault V2), skipped when the share balance is 0 so a vault the Safe holds nothing of cannot revert the read (`FundConfigInvariants.fork.t.sol`); 4 refused at admission, so no leg carries it (the read's dispatch reverts on any kind it does not list); 5 wallet-only, contributes through the wallet pass (wallet tokens); 6 the module's live `coordinateValue` for the Safe (`COORDINATE_KIND`, withdrawal-queue tickets); 7 the module's scalar `leanAmount` (Compound III, supply-only: the read reverts on a base borrow and ignores collateral, §3.1; Merkl unclaimed rewards from the store, with the reward token's balance in the wallet pass). Kinds above 7 are rejected at admission (`_addPosition`).
- **Current admission (`_addPosition`).** Empty asset lists are rejected. Kinds 1–3 need one nonzero receipt per asset (no fallback to the underlying, so a debt leg can never read the Safe's cash); other lean kinds take receipts that are empty or one-to-one; kind-6 and kind-7 modules have exactly one asset; kind-5 modules take no receipts. Kind 0 is exempt from receipt arity and from the duplicate-receipt rule (every Uniswap V3 pool's receipt is the one position manager; two pools sharing a token both declare, `FundConfigLpGauge.fork.t.sol`) and records its assets without receipts. Feed adoption runs whenever a priced declaration finds its asset unadopted, including when a kind-0 declaration listed the asset first.
- **Canonical identity (`_canonicalPositionKey`).** Each declaration has a key independent of module version: the module's `canonicalNamespace()` and the instance. Modules that publish one: Aave supply and variable debt per market (keyed on the PoolAddressesProvider, which outlives data-provider redeployments), vault shares (shared by `MorphoVaultModule` and `ERC4626VaultModule`, so one vault cannot be declared under both), Compound III, wallet tokens, Merkl rewards per Distributor (independent of the store and of `MAX_AGE`, so a module version, store or age can be replaced and two age variants of one token collide; `_requireLegsCovered` compares token and kind, not the store, so a replacement onto a fresh store reverts `MerklRewardStale` until the keeper submits to it, and a store migration seeds the new store first), and the ether.fi request collection. A Merkl declaration and a wallet declaration of the same token have different keys by design: the wallet pass reads the token's balance once whatever the number of declarations, and only the Merkl declaration adds unclaimed rewards (`FundConfigCompare.fork.t.sol`). `UniswapV3LpModule`, `CurvePoolModule`, `CurveGaugeModule`, `SwapModule` and `EtherFiAssistedModule` publish none and fall back to their module id, so they cannot migrate by replacement. If a module's namespace call reverts, the key silently falls back to the module id. Duplicate keys revert `DuplicateCanonicalPosition`; repeated (receipt, asset) pairs revert `DuplicateReceipt`, within one declaration and against recorded receipt legs.
- **Replacement (`replacePosition`).** The old and new keys must match, and the new declaration must read every lean leg the old one read, with the same token, underlying and kind (`_requireLegsCovered`, `ReplacementDropsLeg`); replacement skips the emptiness check, so a v2 with fewer legs or another kind would otherwise drop a live leg. Kind-0 legs are exempt from the token and kind match but not from asset coverage: every asset an LP position held must appear in the replacement, since its pool-side assets are invisible to wallet coverage (`FundConfigInvariants.fork.t.sol`). No real LP module can migrate this way today: the kind-0 modules publish no namespace, Uniswap V3 lists two assets while the module-read kinds (6, 7) accept one, and §3.3 makes LP NFTs coordinates, whose keys differ. Same-exposure v1 → v2 migration keeps the exact NAV (mock modules).
- **Aave debt is variable only.** At block 26,548,683 the Aave data provider returned the same stableDebtToken (0x102633152313C81cD80419b6EcF66d14Ad68949A) for all 68 reserves, because stable borrowing is disabled; reading it per reserve would count one shared balance repeatedly. `AaveV3BorrowModule` declares only the variable-debt leg, and its Roles leaves pin `interestRateMode` to 2 on `borrow` and `repay`, so the fund cannot create a stable-rate liability the read never subtracts (Roles refuses mode 1 with `ConditionViolation`, `FundConfig.fork.t.sol` T15).
- **Quote asset.** `fundNavLean(quoteAsset, quoteDecimals)` reverts `QuoteNotDeclared(asset)` when the quote is not a declared asset: kpkShares forwards the quote to the Safe on every approval, and an undeclared quote would be priced while its balance was never read. It scales the quote with the decimals kpkShares stored at admission and reverts `QuoteDecimalsMismatch(asset, live, stored)` when the live decimals differ (18 for native ETH). The guard passes the stored value.
- **No live pricing.** `fundNavLean` reads every feed (primary and monitors, all four registry types) at the address, type, decimals and heartbeat adopted into the fund's FundConfig (`_readStoredFeed`), following the registry's per-type rules: Custom feeds report their own staleness and may have no push timestamp; API3 dAPIs are scaled from 18 to 8 decimals. The registry's current feed set is never consulted. A NAV-sourced Custom primary (wstETH's feed multiplies a rate by the registry's WETH price) is rescaled: the read divides the registry's base price back out and multiplies by the fund's own adopted base price (`_navBasePrices`), so the registry can make such an asset unreadable but cannot move its price (`FundConfigInvariants.fork.t.sol`: with the registry's WETH price mocked 10% high on `getPriceDataNoDivergence`, the getter both the feed and the rescale read, the feed's raw answer moves by more than 9% and the fund's lean value by at most 1 USDC unit). Adoption refuses such a feed unless its own `NAV()` is this FundConfig's NAV calculator. The rescale assumes the feed is linear in its base price; the four in-repo forms that declare a base (`BaseCustomPriceFeed`, `TwoFeedChainlinkPriceFeed`, `ERC4626VaultRatePriceFeed`, `ankrETH_CustomPriceFeed`) are, per the round-6 review's trace, but nothing enforces it, so a feed form is admitted only after review (§8 item 3). Only the wstETH form is tested. NAV-sourced *monitors* are read raw; a gap between the registry's and the fund's base price then marks the asset irregular (the read refuses it) rather than mispricing it. The base must itself be priced without a NAV dependency, or the read reverts `UnsupportedLeanFeed(base)`. The sequencer-status read stays live.
- **Leg completeness per module (requirement).** Every module states all its legs (all receipts and all debt legs that exist for the protocol); an unknown kind reverts; a module with several wallet assets is supported explicitly or cannot be declared in a guarded fund. The prototype tests aggregate NAV against today's adapters and leg *coverage* (§4.1 footnote), not per-leg values, so it does not yet prove that no leg is omitted or counted twice. Compound III is supply-only: the fund's leaves cannot create collateral or a base borrow, gifted collateral is ignored, and a base borrow reverts the read. Gifted collateral worth a quote unit or more makes today's adapter report a collateral leg the module omits, so the aggregate comparison would show a residual an outsider caused.
- **Asset table hygiene.** Removal compacts the asset table (implemented), so assets a fund no longer declares add no read work. Assets still declared with zero balances continue to incur balance or conversion reads. An asset's adopted feed configuration survives compaction, so an asset declared again later prices from its first-entry configuration unless the admin resyncs it.
- **Declared zero balances.** Only assets with a non-zero balance (and the quote) are priced. Anyone can send dust of a declared wallet token or a transferable receipt, which turns on that asset's price read; if its feed is stale, the strict read reverts. The same dust blocks removing the asset's last wallet declaration (wallet coverage) or, for a receipt, the position (`hasHolding`), so the curator cannot drop a stale-feed asset to unblock the read. Per-fund declaration limits this work to declared assets; it does not eliminate it. The stale-price policy (§7 item 2) must cover both cases.

### 3.3 Runtime coordinates (replaces the assisted caches)

Withdrawal-queue tickets (ether.fi, StakeWise), staking NFTs (Nexus Mutual) and LP NFTs are created during
operations. Today the assisted family (ADR 0015, 0018, 0030) caches their coordinates in shared contracts keyed by
account, and the Uniswap V4 path uses a keeper-fed `V4PositionIndex` with a coverage guard.

In this design each such module's instances are **coordinates stored in the fund's own FundConfig**:

- **Owner path:** the module's action wrapper, delegatecalled by the fund Safe in the transaction that creates the
  position, appends the coordinate atomically with the action. The wrapper must be the only route the fund's
  permissions allow for that action (§3.1). Every lifecycle transition that creates a new coordinate records it in
  the same transaction; for example a StakeWise partial claim re-queues a new ticket, and today's assistant can fail
  to register it without reverting the claim (`StakeWiseV3ExitQueueAssistant.sol`). In the settlement design that
  registration must not be allowed to fail silently.
- **Keeper path:** `submitFor` by a keeper the curator lists in `coordinateSubmitter`, for positions opened outside the wrapper, with the same
  write-time ownership validation (ADR 0030 Decision 1). Outsiders can create positions owned by the fund (ADR 0030),
  so ownership alone does not prove the fund chose them; the keeper's admissions draw from a reserved share of the cap
  (ADR 0030's owner reserve), so they cannot exhaust the owner's capacity.
- **Removal:** permissionless, only on proven death; a reverting read never counts as dead (ADR 0030 Decision 2).
- **Read:** coordinates are valued live with ownership re-checked, so a wrong coordinate can only under-report.
- **Cap:** coordinates per fund are capped (256) to bound read gas. There is one counter: keeper admissions stop at 224, leaving 32 for the owner path, rather than two separate capacities.

### 3.4 Locked feeds per fund

A fund's feeds are part of its mandate. When an asset enters the fund, FundConfig adopts the feed registry's config
for it (primary feed, monitor feeds, heartbeat, divergence threshold, peg settings) and reads those feeds directly at
settlement, applying the registry's exact staleness, sequencer and divergence rules.

- **Every** asset the settlement read prices, including the quote asset, must have an adopted config. An asset
  without one makes the read revert; there is no fallback to the live registry, or a registry change would reach
  settlement unadopted.
- **The whole dependency chain is pinned or explicitly trusted and disclosed.** A composite feed can read a base
  price from the live NAV calculator (`wstETH_CustomPriceFeed` via `BaseCustomPriceFeed`); the read rescales that base
  to the fund's own adopted base price (§3.2), which removes its price influence but not its liveness influence.
  Sequencer settings are read from the NAV calculator. Each such dependency is pinned or listed as trusted.
- **Primary vs fallback.** The registry's selector can fall back to another healthy feed (`PriceFeedLib`); a fund
  that pins one primary stops where the registry would still price. The fund's config states whether it adopts a
  single primary or the registry's ordered fallback set.
- A change in the shared registry does not change a fund's settlement price until the fund adopts it
  (`syncFeedsFromNav`, mandate admin, timelocked). A `feedDrift(asset)` view flags differences for monitoring.
  **Required:** the read prices from the stored configuration for every feed type. Implemented for Chainlink, Redstone, API3 and Custom (§3.2); the live `getPriceData` call is not reachable from the read. The sequencer-status read is still live from the NAV calculator; that operational dependency must be pinned or explicitly trusted and disclosed. Adoption pins the registry's first price feed as the primary, while the registry's own read picks the freshest healthy feed, and `feedDrift` compares only that first feed; a fund adopting the registry's ordered fallback set (previous bullet) is not built.
- **The same policy on every path.** Initial adoption, resync and override all apply one validation: peg and
  divergence checks enabled, monitors distinct from each other and from the primary, thresholds no looser than the
  registry's, and the configuration as a whole approved by the registry (an override may not assemble a subset of
  individually registered feeds). The **read** enforces a minimum number of healthy monitors; skipping unhealthy
  monitors down to zero would let a lone primary price settlement. The prototype runs one validator
  (`_validateFeedSet`) on adoption, resync and override (non-empty monitors, non-zero divergence tolerance; an
  override's primary must be a registered primary, not a registered monitor), and the read reverts with
  `no healthy monitor` when every configured monitor fails or is stale. Adoption and resync revert when the asset has
  no registered primary, its pricing metadata cannot be read, or the validator fails; nothing is stored and no event
  is emitted (`_syncLeanPriceConfig`). An override's divergence and peg tolerances may not exceed the registry's
  (adoption and resync copy the registry's values). Not yet checked: approval of the configuration as a whole, and an
  upper bound on adopted heartbeats (an effectively infinite heartbeat would let a dead monitor count as healthy).
- **Single-feed assets cannot be declared.** An asset the registry prices with a primary and no monitor fails the
  validator, so a fund cannot declare it until a monitor is registered. At the fork block USDS and sUSDS are such
  assets; USD Alpha holds 1,050,960,918,759 USDS base units (≈ 0.000001 USDS), carried as a measured residual (§4.1).
  A fund holding a material amount of a single-feed asset cannot activate until the registry adds a monitor. This
  is not rare: on the fork, 19 Aave V3 reserves fail the validator, and DAI, LINK, GHO, sDAI, RPL and CRV were
  confirmed to have no monitor feed in the registry (§4.2).
  Registering monitors for the assets funds hold is a prerequisite of migration.
- **Feed retirement (requirement, not built).** A deprecated feed that keeps updating does not fail its heartbeat, so
  staleness alone does not retire it. The registry needs to mark retired feeds and `feedDrift` to report them, so the
  admin re-adopts; neither exists in `IPrices` or FundConfig today.

### 3.5 SettlementGuard

An immutable contract holds kpkShares' `OPERATOR` role. It is callable only by a **separately pinned settlement
caller**: the operator Safe whose Roles permission allows only `SettlementGuard.processRequests`. That is not the
portfolio Safe: on ETH Alpha `OPERATOR` is held by the manager Safe `0x933e…595d`, while `portfolioSafe()` is
`0x99b9…768b`. A separate construction check requires `FundConfig.AVATAR() == kpkShares.portfolioSafe()`, since NAV
is of the portfolio Safe.

The guard computes `refPrice = NAV_in_asset · 1e8 · 10^shareDecimals / (totalSupply · 10^quoteDecimals)` (the same formula kpk-agents uses). `quoteDecimals` is kpkShares' stored `assetDecimals(asset)`; the guard passes that same value to `fundNavLean(asset, quoteDecimals)`, so the NAV and the reference division use one scale (`SettlementGuard.sol:77–86`). `fundNavLean` reverts `QuoteDecimalsMismatch` when the quote's live decimals differ from the stored value and `QuoteNotDeclared` when the quote is not declared (§3.2), so the two scales cannot silently diverge. The guard rejects zero NAV, zero `refPrice` and zero price, and requires `|price − refPrice| ≤ τ · refPrice` before forwarding. τ is per fund, set at construction with a hard cap in code. No kpkShares upgrade is needed to deploy the guard. Only quote assets kpkShares approves are accepted. The reference includes the keeper's latest Merkl submission, which leaves out rewards accrued since (at most `MAX_AGE` of accrual, §3.1); a missing or stale submission reverts the read rather than shifting the reference.

What the guard does not change, and the policy each needs (all are **activation prerequisites**, not later work):
- **The legacy ±30 % band still applies** inside `processRequests` (`_validatePriceDeviation`, `kpkShares.sol:896–922`) before fees and requests, for every operator. Re-granting `OPERATOR` removes the NAV check, not this band. After a large legitimate move, or with an already wrong stored price, the two bands may not intersect. The band also has a dead end: a stored price of one normalized unit admits no upward step (an increase to 2 is 10,000 bps, above the 3,000 bps limit), so price 1 is frozen. Recovery therefore needs an authenticated price reset in a kpkShares upgrade (§6 step 7), an activation prerequisite for funds that need it.
- **Zero supply.** The guard rejects zero supply, so it cannot start a fund or recapitalise one at zero supply; the first settlement needs an authenticated bootstrap. kpkShares accepts any price while no price is stored (`kpkShares.sol:900–901`).
- **Reject-only batches.** Operator processing writes a price even with no approvals, so the guard checks it too;
  while NAV is unavailable, **early operator refunds** wait. Investors can still cancel their own requests after the
  request TTL. A reject-only path that stores no price belongs in the kpkShares release.
- **Fees.** The guard checks against pre-call supply; `processRequests` mints management and performance fee shares
  before handling requests. The check adopts pre-fee pricing, matching today's behaviour.
- **`OPERATOR` exclusivity and asset administration.** The same role authorises `processRequests` and `updateAsset`.
  Before the old Safe's `OPERATOR` is revoked, asset administration needs its own narrow path; after revocation, a
  test must show the old route can no longer settle (the prototype grants the guard the role but does not revoke the
  old one, so it proves reachability, not exclusivity).

Historical settlement evidence comprises 24 selected ETH Alpha and USD Alpha block-end samples: the settled price equals on-chain NAV ÷ supply at the parent block within 0.0004 bps, and the largest move between consecutive samples was 85.6 bps (read-only reproduction script, `docs/research/fund-infra/settlement-vs-nav-repro.sh`, part 3; not a committed test, and independent of the fork harness, whose expected price comes from the same FundConfig the guard reads). The script does not check every Ethereum fund, does not identify the submitted price of any individual transaction, and does not establish an inclusion-time bound. This is snapshot agreement, not an inclusion-time guarantee. That NAV is `getAccountNav`, not `fundNavLean`; the two differ by the §4.1 residuals (undeclared dust, and Merkl rewards accrued or filtered out since the keeper's last submission). **The operator therefore prices from `fundNavLean` at its target block**, the read the guard makes, so τ covers only state change between that read and inclusion, not a difference in method. τ ≈ 10 bps is a candidate; the operator's handling of inclusion-time changes, request slippage and retries must be defined before τ is fixed (§8 item 9).

### 3.6 LP principal mark

Locking the oracles does not lock LP quantities: today's V3 and V4 paths derive principal amounts from the pool's
`slot0` price and then price them with oracles, so a same-transaction swap moves the amounts. The settlement read
computes each range's principal at the **oracle-implied price** of the two assets. The prototype shows the read is
independent of the pool price: overwriting one pool's `sqrtPriceX96` by +20 % (a +44 % price) moved the spot-based
value and left the oracle-based value unchanged (`V4LinearRead.fork.t.sol`). That is a storage overwrite, not an
executed swap, and the divergence refusal below is not yet implemented or tested. Uncollected fees come from the
pool's fee-growth accounting, which a third party can raise by swapping or by `donate` in V4, so fees are not
manipulation-proof; how much fee value the read may include needs a bound. A hard veto on spot-vs-oracle divergence
would let a third party delay settlement by moving a pool; the divergence response (refuse, or value at oracle and
alert) is an open policy choice.

### 3.7 Attested values

A valid proof establishes that the submitted values are true, not that every holding was submitted, and freshness is
checked per cached token entry, not per contributing account:

- **Derive.** The verifier checks only the subaccount records in the submitted array and aggregates by token; the
  cache upserts token totals and leaves omitted tokens untouched (`DeriveCelestiaAttestedBalanceAdapter.sol`,
  `AttestedValueCache.sol`). A payload that omits a funded subaccount can leave every declared token fresh and lower
  the settlement price. ADR 0031 (`docs/decisions/0031-derive-celestia-attested-adapter.md` on onchain-accounting
  PR #372, not yet merged) accepts this for NAV reporting because omission can only lower the figure, but for
  settlement "lower" means subscriptions at a discount. ADR 0031 also states the proof binds the published blob, not
  `stateRoot`; that the omission argument assumes no cross-subaccount recourse; and that its in-flight check is an
  off-chain preflight at two pinned blocks, not an inclusion-time contract check. **Derive-bearing funds are excluded
  from guarded settlement** until (a) the settlement read requires the exact declared subaccount ids in one verified
  snapshot and prices only that snapshot, (b) a settlement-chain verifier and an inclusion-time in-flight invariant
  exist, and (c) the remaining trusted assumptions are listed.
- **Merkl.** The proof commits to per-token cumulative rewards for the leaves supplied; it does not establish a
  complete reward-token set. Unclaimed rewards enter the settlement read through `MerklRewardStore` (§3.1), not
  through an attested cache; reward tokens are declared from the deployed adapter's token list (§4.1). A campaign
  creator can reallocate unclaimed rewards at will once the campaign ends, which shows up as a lower cumulative or a
  missing leaf under a later root; the read counts the keeper's filtered amount until the next submission or
  `MAX_AGE` (§3.1). A reward paid in a token that is another declared position's receipt (for example an aToken of a supplied reserve)
  cannot be declared: admission refuses an asset that is a declared receipt (`ReceiptOverlap`), so those rewards
  stay out of the read. None of the five funds has such a reward at the fork block.
- **Strict read.** The settlement read uses no attested cache: kind 4 is refused at declaration, so no kind-4 leg exists.
  The legacy cache reader is not used for settlement either: its per-asset dispatch catches and drops failures.
  Derive returns to settlement only under the conditions above.

## 4. Evidence (measured, fork tests, `--isolate`)

Ethereum fork block 26,548,683; Robinhood block 128,900,000. Tests under `test/poc/compare/` and `test/poc/fundconfig/`
on this branch; the Robinhood V4 reader tests live in a separate prototype checkout (`v4-linear`), not on this branch.

### 4.1 Per fund

Current code, r21 run on 2026-12-05 (`FundConfigCompare.fork.t.sol`; pass count in §9).

| Fund | Today `getAccountNav` | FundConfig `fundNav` (POC, unoptimized) | FundConfig `fundNavLean`, whole-fund aggregate¹ | Residual today − lean¹ | Unclaimed Merkl (in the read) | Registry scan, cached registry |
|---|---|---|---|---|---|---|
| ETH Alpha | 17.41M | 1.34M | 0.15M (1 position) | +0.000146 WETH | none | 8.60M |
| USD Alpha | 17.50M | 3.67M | 1.16M (10 positions) | +0.081582 USDC | 2,320.231026 USDC | 10.59M |
| XAUt Yield | 17.21M | 2.83M | 0.70M (6) | −2 units | 25,211 units | 8.71M |
| BTC Alpha | 17.35M | 2.78M | 0.72M (6) | −2 units | 206,583 units | 8.81M |
| cbBTC Carry | 17.22M | 2.47M | 0.40M (4) | −1 unit | 319,307 units | 8.51M |

Exact `fundNavLean` call gas, quote decimals read before the measured window: ETH Alpha 152,176; USD Alpha 1,164,108;
XAUt Yield 703,687; BTC Alpha 724,692; cbBTC Carry 404,911. Each Merkl leg reads its two store slots and the
Distributor's `claimed`; the r12 run (option C: ownerless store and a root read) measured 1,169,345; 708,305; 735,880;
409,530 for the four Merkl funds (ETH Alpha unchanged). The run with Merkl wallet-only and `decimals()` inside the
window measured 157,667; 1,105,891; 690,130; 696,779; 391,300.

¹ **Aggregate whole-fund NAV comparison, not a per-leg reconciliation.** Every position with value above the dust that §7 item 2 leaves undeclared is declared, including Compound III (supply-only: the read reverts on a base borrow and ignores gifted collateral) and Merkl reward tokens (kind 7: the keeper's real proofs are submitted to the store at full trust before any read, so unclaimed rewards are in the read and not in the residual). The undeclared positions with value are listed below with their measured values. `ERC4626VaultModule` is registered, but none of the five funds declares a generic ERC-4626 vault, so its lean read is untested on real holdings. The test asserts the exact set of undeclared non-wallet adapters with value, values undeclared wallet tokens per token from `getAccountPositions`, and checks that each nonzero Aave, Morpho, Compound or Merkl NAV leg has a declared position on the same adapter covering that token (coverage only: `fundNavLean` returns a fund total, so per-leg values are not compared). The carry residuals are asserted absolutely: ≤ 2 units for XAUt Yield and BTC Alpha and ≤ 1 unit for cbBTC Carry. Pass counts for `FundConfigCompare` and `FundConfigLeanCostCurve` include the 24 tests they inherit from `LeanRead.fork.t.sol`.
- ETH Alpha: Kelp 49,647,052,396,692 wei and Lido 96,090,262,308,540 wei, sum 145,737,314,705,232 against a
  residual of 145,737,309,433,406 (difference 5,271,826 wei, asserted ≤ 1e7 wei). A one-off trace at the same block
  (not a committed test) attributes the difference to `getAccountNav` converting each row separately on the two
  declared WETH rows, against the lean read's per-asset aggregation: Aave +234,415 wei and wallet +5,037,411 wei.
- USD Alpha: Symbiotic, sGHO via the Aave Savings adapter, and 1 unit of USDS (single-feed, §3.4), sum 81,591 against
  a residual of 81,582 (asserted ≤ 10 units).

Merkl reward tokens are enumerated from the deployed Merkl adapter, the same source today's NAV uses, so a token
missing there is missing from both sides; there is no independent on-chain inventory. These are aggregate NAV comparisons: they show cost and agreement with today's NAV, not per-leg reconciliation, and they do not show settlement completeness (§3.1). `MorphoVaultModule` accepts only
vaults claimed by the MetaMorpho or Vault V2 factories (`InvalidInstance` otherwise), so a vault outside those
factories can be neither declared nor compared; every vault these funds hold today was accepted.

The registry-scan column is a **hybrid**: lean reads for 7 families, and the other 41 adapters through the NAV
calculator's legacy slice, whose dispatcher can return an empty result on an adapter revert. It is not an
end-to-end strict read.

Robinhood (fund list stored on-chain, oracle-priced LP; no FundConfig V4 module yet). Logged call measurements of the Robinhood lean reader, against today's `getAccountNav` of 17.97M / 6.35M / 30.42M: USD 1.76M, ETH-USD 0.69M, SPY 2.38M. The test compares spot NAV with legacy NAV; stored-oracle NAV is compared with the same calldata oracle reader, not with an independent oracle valuation.

### 4.2 Growth

One fund grown on the fork under `fundNavLean` on the current code: 25 positions (10 Aave supplies, 10 vaults, 5 Aave borrows) logged 3,143,423 gas for the whole read (`FundConfigLeanCostCurve.fork.t.sol`, 25/25 pass, 1 own test plus 24 inherited); the fund declares USDC wallet-only first, because the read refuses an undeclared quote, and the empty-fund baseline logged 129,517. Borrows stop at 5 because the reserve list is exhausted (the test asserts the loop ended at the list end or at the test's own 32-borrow limit, `MAX_BORROW_POSITIONS`, and that every visited reserve is measured or skipped under a known category; FundConfig itself has no declaration cap beyond the 256 coordinates). Skips: 36 reserves have no usable NAV price (counted once in the supply curve and once in the borrow curve); 40 `addPosition` calls fail with `invalid monitors` (19 Aave supplies, the same 19 reserves as borrows, 2 vaults); 3 supply actions and 8 borrow actions fail at the protocol. For the six checked directly, DAI, LINK, GHO, sDAI, RPL and CRV, the registry has no monitor feed. The curve figures are logged measurements; the assertions are the classification and loop-exit checks above.

**Historical measurements from an earlier, looser-validation revision, not reproduced by current tests:** 33 positions (18 supplies, 12 vaults, 3 borrows) in 4.50M gas. A 4.46M run of that earlier mix split as vault `convertToAssets` 1.62M, price reads 1.80M, `balanceOf` 0.42M, other external calls 0.03M and FundConfig's own work 0.59M. The per-added-position figures come from that revision: Aave supply ~110–130k (new asset, includes its price read); vault 55–369k (Vault V2 accrues interest over each Morpho Blue market it allocates to; ~20k + ~19k per market by a fit over 8 vaults). In the round-6 run the logged per-supply marginals range from 31,157 to 226,800, so the ~110–130k range is not current. The Aave borrow figure ~30k is from the current run (3,022,215 → 3,143,423 over borrows 1–5). The 16.78M cap was not reached; the test ran out of positions to add.

A fund declaring native ETH (wallet-only, required before coordinate opt-in) and one ether.fi withdrawal-request coordinate logged 181,569 gas for the whole read (`FundConfigLifecycle.fork.t.sol`); that is not the marginal cost of a coordinate. With 256 recorded tickets the read logged 8,281,666 gas (round-6 review check, round-5 code).

### 4.3 Roles-call gas measurements

ETH Alpha, real subscription requests, through a Roles member → the manager Safe's Roles modifier → manager Safe → SettlementGuard (approved-quote check, stored quote decimals, `fundNavLean`, τ check) → `kpkShares.processRequests` (`test/poc/compare/SettlementGuard.fork.t.sol`; 10/10 pass, including the τ hard cap at construction (`DeviationLimitTooHigh`) and a negative read (`NegativeFundNav`, lean read mocked)). The figures are **Roles-call gas deltas measured with `gasleft()`**, not transaction receipt gas and not a trace split; they exclude transaction intrinsic and calldata gas. `fundNavLean` and `processRequests` were measured in separate calls, and "Roles / Safe / guard" is the difference by subtraction. The marginal per-subscription figures (48,143 for batch 10; 49,509 for batch 50) compare the batch with a one-request probe taken from the same pending state, both reverted before the measured Roles call. Batches 10 and 50 run after batch 1 in the same block, so they may skip kpkShares' fee-mint path; that depends on the live fee rates and was not isolated.

| Subscriptions in the batch | Roles-call gas delta | `fundNavLean` call | `processRequests` call | Roles / Safe / guard (subtraction) |
|---|---|---|---|---|
| 1 | 316,957 | 154,195 | 118,738 | 44,024 |
| 10 | 762,157 | 154,206 | 563,702 | 44,249 |
| 50 | 2,756,279 | 154,269 | 2,556,564 | 45,446 |

Redemption batches were not measured. Gas headroom for redemptions and for the enforced maximum batch and portfolio limits is an activation gate (§8 item 10).

### 4.4 Why not a registry scan

A **hybrid** scan of the whole registry (lean reads for 7 families, the NAV calculator's legacy path for the other 41 adapters, which skips an unpriced supply instead of reverting) logged 7,212,754 gas for an empty account on Ethereum (5,888,132 above baseline for the 41 adapters without lean reads; measured family by family in separate calls, not a split of the one call) and 7.53–9.62M for the funds (`LeanRead.fork.t.sol`, 24/24 pass; a reverting scan now fails the test). These are logged measurements, not a strict scan, and a fully strict scan was not built. Either way it reads positions a fund never chose. Dust anyone sends forces reads; dust in an unpriced reserve either reverts (blocks settlement) or must be skipped (hides real positions). On an account dusted across 112 of 172 targets (60 seed calls revert; reasons not classified) the scan logged 16,446,838 gas against today's `getAccountNav` at 24,214,925; that is a lower bound for a fully dusted account. A per-fund declaration limits dust-triggered work to declared assets; it does not eliminate that work.

### 4.5 Why not Phylax

Enforcement depends on a participating builder marking blocks (in practice Titan), the marker is an attestation not
a proof, the assertion gas budget is unpublished, and kpkShares (UUPS) needs an upgrade anyway. The guard in §3.5
works in every block with no vendor.

## 5. Governance after the change

| Mutable piece | Risk if misused | Control |
|---|---|---|
| Module registry | a malicious module misreports value | timelock; audit per module; per-fund opt-in before a fund can declare a new module |
| Feed registry | bad feed config | timelock; funds adopt changes only by explicit sync |
| Fund positions and feeds | mandate change | the fund's admin multisig behind the fund's timelock; overrides restricted as in §3.4 |
| Coordinates | under-report (missing) or griefing | owner path is the only permitted creation path; keeper `submitFor` cannot change amounts; removal only on proven death |
| kpkShares → guard / FundConfig wiring | point at a hostile checker | `OPERATOR` grants are a kpkShares admin action; timelocked |
| Attested values and the Merkl store | stale, forged, missing or third-party-cleared values | the settlement read uses no attested cache (kind 4 refused); Merkl unclaimed rewards come from `MerklRewardStore`, written only by keepers the fund Safe approved, each amount capped by a proof against the live root minus `claimed`, and never cleared by a third party; the read reverts when a declared token's submission is missing or older than the module's `MAX_AGE` (§3.1); the keeper key and allowlisted campaign creators stay trusted up to the proven unclaimed amount; Derive needs per-protocol completeness and in-flight checks per ADR 0022 and ADR 0031 (PR #372) before it returns to settlement |
| Asset administration (`updateAsset`) | enabling an asset or fee asset that bypasses the mandate | a narrowly authorized path separate from settlement; never a general `OPERATOR` beside the guard |

## 6. Migration

1. Ship modules with lean reads for every protocol a fund holds today: Aave V3 supply and variable-debt borrow (the stable-debt leg is removed: the data provider returns one shared stableDebtToken for all 68 reserves at block 26,548,683), Morpho / Vault V2, Compound III, Merkl reward tokens (claimed balance from the wallet, unclaimed rewards from `MerklRewardStore`, §3.1), Uniswap V3 and V4 (oracle-implied principal, §3.6), and wallet tokens. Deploy `MerklRewardStore`, approve the Merkl keeper from each fund Safe (`setKeeper`), and give the keeper the campaign-creator allowlist. Derive (attested) only once §3.7 holds, since §8 excludes Derive-bearing funds until then. Kind-0 modules (Uniswap V3 LP, Curve gauge) may be declared for Roles and reporting, but are settlement-ineligible until they have lean readers. Every module passes a leg-completeness test against today's adapter. Robinhood LPs are minted by a Sickle, so the coordinate path must cover that holder.
2. Inventory every execution route on each fund Safe (owners, every enabled module, every Roles clone) and every holder that can receive exposure (Safes and Sickles). Remove or constrain routes that can create or move exposure unrecorded; switch permitted lifecycle actions to recording wrappers; restrict or check incoming transfers and third-party issuance (§3.1, §8 item 6).
3. Deploy one FundConfig per fund; declare current positions; adopt feed configs for every priced asset.
4. Run `fundNavLean` beside today's NAV in monitoring, and **reconcile by leg**, not by aggregate: at pinned blocks
   compare canonical positions, wallet balances, liabilities, approved quote assets and permissions separately.
   Equal totals can hide a missing credit offset by a missing debt, and the two reads legitimately differ on LP
   principal (spot vs oracle-implied, §3.6).
5. **Writer cutover with reseed:** pause the old writers (or dual-write) at the switch; import coordinates from the
   assisted caches and `V4PositionIndex` at that point, reconcile every holder (Safes and Sickles), and refuse to
   activate the guard until the last old-path action is accounted for (ADR 0030's reseed rule). A one-time import
   earlier leaves a gap for positions opened in between.
6. Deploy a SettlementGuard per fund with its pinned settlement caller; grant it `OPERATOR`; give asset administration its own path (§3.5); then revoke the old Safe's `OPERATOR` and change the operator's Roles permission to the guard only. Verify the Roles → Safe → guard route on a fork before revoking. The authenticated kpkShares price reset/bootstrap (step 7) is an activation prerequisite: re-granting `OPERATOR` to a recovery Safe removes the NAV check only and cannot bypass the legacy price band (§3.5).
7. Before activation, run separate fork rehearsals for (a) a zero-supply authenticated bootstrap and (b) disjoint-band recovery, including a stored price of one normalized unit, which admits no upward step under the legacy band. Both need the kpkShares upgrade's authenticated price reset and a reject-only path that stores no price. Decide whether kpkShares becomes immutable after that release.
8. Retire the global scan as the source of settlement NAV; keep it, or the reporting reader, for dashboards.

## 7. Open questions

1. **Settlement gas for redemptions and for larger funds:** subscriptions are measured for ETH Alpha as Roles-call deltas (§4.3); redemption batches and funds with larger reads are not. Gas headroom at the enforced limits is an activation gate (§8 item 10).
2. **Stale-price and dust policy:** a strict read blocks settlement while any priced asset's feed is stale (Robinhood
   equity feeds have 24 h heartbeats; weekends), and dust sent to a declared but dormant asset turns on its price read
   (§3.2). A last-good exception is not a small *economic* exposure bound, especially on debt; if allowed, it must cap
   the aggregate error it can introduce. The same trade-off governs **whether to declare dust holdings at all**:
   declaring a token to capture a few units adds a price read anyone can trigger, and a stale feed then blocks
   settlement. Until this policy is decided, dust holdings stay undeclared and are reported as a measured residual
   (ETH Alpha: 0.000146 WETH of Kelp rsETH and Lido stETH that today's NAV counts).
3. **Bug response:** `replacePosition` and module deprecation exist in the prototype (§9) but not in PR #375. With
   immutable code, a module bug means migrating positions to a fixed module through `replacePosition`.
4. **Cross-chain funds:** the hype-split fund's NAV spans Ethereum (Derive) and HyperEVM (kpkShares). A guard on
   HyperEVM cannot read the Ethereum attestation; it needs the value bridged or attested on HyperEVM.
5. **Roles derivation coverage:** FundConfig's Roles half lacks modules for CoW, the PSM, Kyber and Kelp exit (#375;
   the Merkl claim leaf is built, §3.1). Completeness of declarations depends on it, or on a CI check comparing each fund's Roles
   permissions with its declarations. Swaps have the same gap: `SwapModule` is kind 0, so a fund declaring it is not
   settlement-eligible, and a guarded fund cannot swap through FundConfig today. The proposed fix is a lean kind that
   counts nothing for route-only modules, keeping swaps pinned to canonical pairs with the Safe as recipient; the minimum
   output stays unchecked, so a compromised manager can still swap at a bad price, as today. Reward tokens no longer
   depend on this (§3.1).
6. **Vault read cost:** a Vault V2 spread over many Morpho Blue markets costs ~19k per market to read; there is no
   bound from our side.
7. **Inclusion-time policy:** the tolerated change between the operator's read and inclusion, request slippage and retry behaviour determine the τ bound (§3.5; §8 item 9).
8. **LP valuation policy:** the bound on included uncollected-fee value and the spot/oracle divergence response are open (§3.6; §8 item 8).

## 8. Activation criteria

Guarded settlement is switched on for a fund only when all of these hold:

1. Every position the fund holds is declared, with a module that passes the leg-completeness test (§3.2, §6 step 1), except holdings the decided dust policy (§7 item 2) leaves undeclared; those are listed with their measured value and the policy's aggregate bound.
2. The execution-route inventory is done and unrecorded routes are removed or constrained (§3.1).
3. Every priced asset has an adopted feed configuration read from storage for its feed types (Chainlink, Redstone, API3, Custom). Every NAV-sourced Custom primary is bound to the fund's NAV calculator (checked at adoption) and is of a reviewed form that is linear in its base price, so the rescale of §3.2 removes the registry's price influence; linearity is not enforced in code. Adopted heartbeats are bounded. The sequencer-status read is still live and must be pinned or explicitly trusted and disclosed (§3.4).
4. Derive-bearing funds are excluded until the §3.7 conditions hold; attested caches (kind 4) stay undeclarable.
5. The stale-price and dust policy is decided (§7 item 2).
6. Ingress is restricted: the only routes the fund's permissions allow for creating tickets, NFTs or other coordinates record them atomically, for every holder that can receive a position (the fund Safe, Sickles, and any other holder). The read values recorded coordinates only (§3.1), so a position the fund created without recording would understate NAV; third-party gifts are left out until a keeper files them. A test must show that the fund's permissions admit no unrecorded creation route.
7. The authenticated kpkShares price reset/bootstrap is in place (a kpkShares upgrade; §3.5, §6 step 7). Zero-supply bootstrap and disjoint-band recovery (including the stored price of one normalized unit) are rehearsed on a fork as separate rehearsals. Re-granting `OPERATOR` alone is insufficient.
8. LP valuation: a bound on included uncollected-fee value is set, and the spot/oracle divergence response (refuse, or value at oracle and alert) is decided and tested (§3.6).
9. The inclusion-time policy is decided: the tolerated change between the operator's read and inclusion, request slippage and retry behaviour, and the τ bound they support (§3.5, §7 item 7).
10. A portfolio declaration limit is enforced (FundConfig has none today beyond the 256-coordinate cap), and measured gas headroom exists for both subscriptions and redemptions at the enforced maximum batch size and that limit (§7 item 1).
11. Asset administration has its own path, `OPERATOR` exclusivity is tested after revocation, and the recovery path is rehearsed on a fork (§3.5, §6 step 6).
12. Coordinates are reseeded at the writer cutover and reconciled by leg (§6 steps 4–5).
13. Merkl: the keeper submits every declared reward token to `MerklRewardStore` well within the shortest declared `MAX_AGE` (for example every 12 h against 36 h), counting only campaigns from allowlisted creators; the allowlist file, its two-approval change rule, the admission criteria (including the pull-wrapper holder rule) and the commit logging of §3.1 are in place (not met: the policy is decided, nothing is built). A failed submission alerts before `MAX_AGE` expires. The same proofs go to the reporting adapter, and `docs/operations/merkl-proof-submitter.md` is extended to feed the store with the filter (it covers only the adapter today). A store migration seeds the new store before `replacePosition`. The fund's claim leaf stays pinned to `claim(users=[Safe], tokens=[declared token])` (already built, §3.1) and grants none of `claimWithRecipient`, `setClaimRecipient` or `toggleOperator`. Every declared reward token is the quote asset or an already declared asset with an adopted feed, and a pull wrapper's price source resolves to the token it delivers (§3.1; checked at review, not on-chain).

## 9. Implementation status (prototype)

Current code on 2026-12-05, Ethereum fork block 26,548,683 unless noted (`FundConfigLpGauge.fork.t.sol` runs at 26,500,000). After the Merkl rework (option F, §3.1) and the review-12 fix, all twelve FundConfig suites, the guard suite and the deployed Merkl adapter's own suites (101 unit, 16 conformance with 1 skipped, 8 + 4 fork) were rerun and pass (r21); the adapter's suites still pass with its proof check in the shared `MerklProof` library that `MerklRewardStore` uses.

| Requirement | Status in the prototype |
|---|---|
| `fundNavLean` strict read, one price per asset, no nested loops | implemented (`FundConfigCompare.fork.t.sol`, 48/48 pass, 24 of them inherited from `LeanRead`) |
| Asset table compaction on removal | implemented and asserted with exact NAV before removal, the freed quote refused afterwards (`QuoteNotDeclared`), reuse of a freed slot, and replacement (`FundConfigInvariants.fork.t.sol`, 30/30 pass) |
| Wallet coverage on every removal path; canonical identity per economic exposure | implemented: removal and replacement check the assets cached at declaration; a funded wallet declaration cannot be removed (`WalletAssetNotEmpty`, asserted in `FundConfigDebtSwap.fork.t.sol`), nor one a ticket module still needs (`WalletDeclarationRequired`, `FundConfigInvariants.fork.t.sol`); duplicate exposures and repeated receipts are refused; equal ids in different collections are admitted; replacement requires the same key and every old lean leg (dropped leg and changed kind refused; a kind-0 position may change kind only if every asset it held is listed in the new module's assets, and dropping one is refused), and same-exposure replacement keeps the exact NAV (`FundConfigInvariants.fork.t.sol`). Aave, vault, Compound, wallet, Merkl and ether.fi modules publish namespaces; five kind-0 modules do not (§3.2); replacement of a real (non-mock) module is not tested |
| Leg completeness (all receipts and debt legs, unknown kind reverts, multi-asset modules) | implemented in part: kinds above 7 rejected; kinds 1–3 need nonzero one-to-one receipts; kinds 6–7 single-asset; kind 5 receiptless; debt is read from the debt receipt, never the Safe's cash (exact test); Aave variable debt only, with Roles pinning mode 2 (`FundConfig.fork.t.sol` T15, 15/15 pass); Compound III supply-only: base supply, partial and full (`max`) withdraw work through Roles; an over-withdraw is refused by Roles even with gifted collateral, so no borrow opens; gifted collateral (real `supplyTo`) leaves the read unchanged and does not block removal; a base borrow (mocked `borrowBalanceOf`) reverts (`FundConfigCompare.fork.t.sol`). Per-leg values are not reconciled (§3.2) |
| Kind 0 (LP, gauge) declarable but settlement-ineligible | implemented: Uniswap V3 and Curve positions declare, including two pools sharing a token (`FundConfigLpGauge.fork.t.sol`, 18/18 pass); `fundNavLean` reverts `FundNotSettlementEligible()` while one is declared and returns the exact prior value after removal (`FundConfigInvariants.fork.t.sol`) |
| Compound III, Merkl, Derive modules | Compound III implemented and in the aggregate whole-fund comparisons; Merkl implemented as kind 7 over `MerklRewardStore` (§3.1): the keeper's real proofs submitted at full trust read unclaimed rewards at the deployed adapter's value, and a filtered submission reads exactly the submitted amount; the adapter is not consulted; non-keeper, self-approved, revoked-keeper, over-cap, invalid-proof, over-uint208, zero-root and claimed-above-cumulative submissions are refused (the last three mocked); missing and stale submissions revert `MerklRewardStale` (1-minute `MAX_AGE` module: passes at exactly `MAX_AGE`, reverts one second later); age variants of one token collide; a real `Distributor.claim` through Roles leaves the read unchanged; a claim of a lowered leaf after a filtered submission counts the trusted amount once (`claimed` mocked); the cbBTC Carry Safe's real USDC claim at block 26,560,601, under a later root that grew its leaf from 177,825,955 to 180,638,287, reads 0 beside the payout (fork rolled forward, no mocks); a failing, gas-burning or short `claimed` read and a future claim timestamp read 0; the claim leaf is built (users = Safe, tokens = declared token; another user, an undeclared token and, with two tokens declared, mixed batches refused by Roles); a real later root lowering the leaf and a pull-wrapper claim are not exercised; the reward-token declaration rule is not checked by code (§3.1); attested kind 4 refused at declaration; Derive not started |
| Feed config priced from storage for every feed type | implemented for Chainlink, Redstone, API3 and Custom; a NAV-sourced Custom primary is rescaled to the fund's own base price and must be bound to the same NAV calculator (wstETH test, registry base price mocked +10%: the raw feed moves >9% and the lean value ≤ 1 USDC unit); registry getters reverting leaves the lean value unchanged; sequencer read live; heartbeat bound and feed-form allowlist not built |
| One validation on adoption, resync and override; healthy-monitor minimum in the read | implemented in part (§3.4): one validator on all three paths; adoption and resync revert on failure, and adoption runs even when a kind-0 declaration listed the asset first (tested on DAI, which has no monitor, and an unregistered token); `no healthy monitor` when every monitor is stale (mocked); whole-configuration approval not checked |
| Runtime coordinates, keeper reserve, removal on proven death, `replacePosition`, deprecation, ingress | implemented for ether.fi withdrawal requests (`FundConfigLifecycle.fork.t.sol`, 12/12 pass; kind 6): opt-in requires a wallet-only declaration of the module's asset so the last ticket stays claimable; a real ticket gifted to the Safe by an outsider is neither counted nor blocking until a keeper files it; an owned invalidated ticket reverts until revalidated (mocked `isValid`); a disabled module keeps its claim permission until its last ticket is removed, then it is uninstalled (permission set asserted, Roles state not); claim-and-cleanup and reopen through Roles on a real finalized ticket (that test mocks the NAV contract, which no assertion reads). The suite's Safe is a mock whose `execTransactionFromModule` does not check the calling module. The keeper reserve and replacement are exercised only on mock modules. Other assisted families not migrated |
| SettlementGuard with pinned caller, zero checks, approved quote, stored decimals, Roles path | implemented and measured (§4.3; `SettlementGuard.fork.t.sol`, 10/10 pass): the expected price is computed by the test from the same `fundNavLean`, so the tests check the guard's arithmetic and tolerance boundary (both sides), not the NAV itself; a stored-decimals mismatch is refused (`QuoteDecimalsMismatch`, mocked `assetDecimals`); τ above the hard cap is refused at construction (`DeviationLimitTooHigh`) and a negative read is refused (`NegativeFundNav`, mocked read). The guard suite's fund declares Aave WETH only: no guard test settles a fund with a Merkl declaration |
| `OPERATOR` exclusivity, asset-admin path, recovery procedure | **not implemented** |
| LP oracle-implied principal | implemented in the Robinhood lean reader (`v4-linear`), not in FundConfig; divergence response not implemented |
