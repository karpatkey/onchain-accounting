# 0033 — Morpho Midnight positions: debt at face value

**Status:** proposed (2026-12-27). Giel agreed the method for the pilot on 2026-12-27; it becomes accepted when the
adapter is turned on. Look again before large loans of 90 to 120 days: at 5% a year the cap below limits those to about a fifth of the NAV or
less, and adding the unearned interest back when shares are priced is then the option to weigh first.

## Context

Morpho Midnight is Morpho's fixed-rate, fixed-term lending contract (Ethereum
`0x471686c42792F93528B000beF54bC10E3aa2045f`). A market has one loan token, one or more collateral tokens and a
maturity. A borrower sells **units** at a discount and owes one loan token per unit at maturity: selling 10,000
units at 98.77% of face pays out 9,877 now for a debt of 10,000. The difference is the interest of the whole term.

What the contract gives a balance adapter to work with:

- **The debt is stored in units**, so at face. It does not grow with time and carries no late interest.
- **The entry price is not stored.** It exists only in the `Take` event, which a view cannot read.
- **`repay` takes one loan token per unit on any day**, before or after maturity. It uses no oracle and needs no
  counterparty. The other way out is to buy units back from a lender's offer. That costs at most face plus
  Midnight's settlement fee (0 on these markets today, capped at 0.5%) and only works while somebody is offering.
- **There is no on-chain market price for units.** Offers live off-chain and only reach Midnight when taken.

The variable-rate debts this repo reports accrue over time, so what is owed today is also what closing costs today. A
fixed-term debt has two figures, its face and its value before maturity, and the adapter has to pick one.

## Decision

`MorphoMidnightMarketsMetaBalanceAdapter` reports a borrower's debt at **face value**: `position(id, account).debt`,
unchanged from the borrow to the repayment.

1. **It is the cost of the exit that is always open.** Paying the reported amount closes the position in any block.
2. **It needs no trusted input.** No rate, no price and no record of the entry: one storage read.
3. **It errs low.** Repaying at par is always possible, so while the loan runs the debt is never understated.
4. **DeBank reports it the same way** (checked against a live Midnight borrower on 2026-12-27). KPK's settlement
   automations compare the NAV with DeBank and stop at a difference above 2%.

The other rows:

- **Collateral:** one row per collateral the account holds, at the full amount. One that is not a registered asset is
  left out, which understates. If the **loan token** is not registered and there is debt, the whole position is left
  out, so that collateral never stands alone (the same guard as `MorphoMarketsMeta`).
- **Credit:** `updatePositionView(...)`, the contract's own figure after losses and accrued fees (the stored `credit`
  still includes losses taken since the account's last update), and **at most `withdrawable(id)`**: the units borrowers
  have repaid, which any lender can take out at par. The rest is a claim that may have been bought below par, so it is
  left out. `isLocked` is false ([ADR 0016](0016-islocked-position-status.md)).

**The adapter is meant for borrowers.** A loan made by the account is worth less than par until it matures, and this
adapter shows it as nothing until borrowers repay. No KPK fund should lend on Midnight before that has its own
valuation decision. The adapter does not prevent it, so the fund's permissions have to: **`take` only on buy offers
(`offer.buy == true`)**, with exits through `repay`. Buying debt back and lending are the same call, so a buyback larger
than the debt makes the account a lender, and the NAV drops by what the extra units cost.

## Consequences

**The NAV steps down when a loan is opened**, by the interest of the whole term, and does not move for interest again.
At 5% a year, for a loan of half the fund's NAV:

| Term | Discount on face | Step in the fund's NAV |
|---|---|---|
| 28 days | 0.38% | 0.19% |
| 91 days | 1.23% | 0.62% |
| 182 days | 2.43% | 1.22% |
| 365 days | 4.76% | 2.38% |

(discount = `1 - 1 / (1 + 5% × days / 365)`; the step scales with the size of the loan)

**Repaying early at par does not move the NAV.** The interest was booked at the start, and paying par gives none of it
back. Buying units back below face raises the NAV by the discount obtained.

**It moves value between depositors.** After the step the NAV carries interest for days that have not passed yet. Who
subscribes then buys in too cheaply and gains as those days go by; who redeems then is paid too little. The amount is
the unearned interest times the newcomer's share of the fund: if a subscription doubles the fund right after the
91-day loan above, the newcomer gains 0.31% of the old NAV from the existing depositors. It is largest on the day of
the borrow and zero at maturity, and every new loan starts it again.

Settling pending subscriptions and redemptions **before** opening or rolling a loan avoids it for those requests
only. One that arrives during the term still moves value: in the example, a subscription that doubles the fund on day
10 gains 0.27% of the old NAV instead of 0.31%. So the proposal is to also cap the **unearned interest of all open
loans together at 0.25% of the fund's NAV**, checked before each opening and before a redemption is settled:

> sum over open loans of (face − cash received) × days left / days of the term ≤ 0.25% × NAV

A subscriber then gains, and a redeemer loses, at most 0.25% of the money they bring or take out. For a single loan at
5% a year, the cap allows:

| Term | Largest loan, as a share of NAV |
|---|---|
| 28 days | 65% |
| 91 days | 20% |
| 182 days | 10% |
| 365 days | 5% |

Nothing in this repo enforces either rule: the process that opens the loan has to. **Accepting this ADR means accepting
what is left under the cap.**

**Fees.** The step is a loss on the day of the borrow, and the carry that follows shows as a gain. The Funds are to use
`ExactWatermarkFee` (karpatkey/onchain-investment-vehicles), which charges only above its watermark and does not lower
the watermark when the price falls. So the step only defers the performance fee, and the recovery is not charged. The
watermark is set by the module's first call: **switch a Fund to it before its first Midnight loan**, because a
watermark set while a loan is open sits on the lowered NAV, and the recovery is then charged once.

**After maturity the debt still shows at face, but the position is at risk.** From the first second past maturity
anyone can liquidate it, healthy or not, for a bonus that grows over 60 minutes to 7.41% of the amount repaid on the
XAUt/USDT markets (LLTV 77%). The adapter reports what is owed and held; it does not price that loss in advance. Repay
or roll before maturity. To roll, the next maturity has to be registered, so start its timelock well over 3 days ahead.

### Register every maturity before the first borrow in it

A market id includes the maturity, so each roll is a **new** id that `NAVCalculator` does not know. Until it is added,
the collateral and the debt are both missing from the NAV while the borrowed cash in the wallet is counted. Nothing
reverts and nothing is flagged.

Order of work for each maturity:

1. Make sure the market exists: `touchMarket(market)` creates it, and anyone can call it. Its label can then be read.
2. Add the id to `instancesRaw` of `MorphoMidnightMarketsMeta` in `script/config/nav-config/meta-balance-adapters/`.
3. Execute `addMetaInstances(adapter, [id])` (`addMetaBalanceAdapter(adapter, ids)` the first time). On Ethereum the
   MANAGER is a timelock with a 3-day delay.
4. Check `getMetaInstances(adapter)` lists the id, that the id is the one of the market in the borrow transaction, and
   that `positionLabels(abi.encode(id))` names the expected pair and date. A mistyped id looks the same as a market
   that does not exist yet: no rows, no revert.
5. Post the collateral and check that its row appears in the NAV.
6. Only then borrow.

An id whose market does not exist yet returns no rows and does not revert. Remove an id only once the position in it is
closed.

### Turning the adapter on

It is disabled in both Ethereum config files until this ADR is accepted. In one PR:

1. Set this ADR to accepted, and `enabled` to `true` in `contracts-deployment-config` and `nav-config`.
2. Declare `MorphoMidnightMarketsMeta` in `test/integration/undispatched-adapters.json` and in the chain-1 list of
   `UndispatchedAdapterGuard.t.sol`: Midnight has no code at the integration fork block (25,735,412). Once that block
   is moved past Midnight's deployment, add a dispatch branch instead.
3. Deploy with script 04 and register in the same wave (`script/deploy/PENDING_REDEPLOYS.md`): an adapter that is
   recorded but not registered fails the wave's post-check.

## Alternatives rejected

- **Present value (discount the debt at a market rate).** The most accurate figure while the loan runs, but the rate
  has to come from somewhere, and Midnight has no on-chain one. An off-chain rate would be a trusted input that moves
  the share price, and a rate taken from trades could be set by anyone willing to make a small one. An early
  repayment at par would also drop the NAV by the unearned interest, on a day the fund chooses.
- **Book value (debt at the cash received).** No step at the start, but the entry price is not in storage. It also
  overstates the NAV more each day, up to the whole interest at maturity.
- **Amortised cost (from the cash received up to face, day by day).** The usual accounting treatment: no step at the
  start and no transfer between depositors while the loan runs. Repaying early at par does step the NAV down. It needs the
  entry price of every borrow, so an assisted adapter ([ADR 0015](0015-assisted-balance-adapter-family.md)) that also
  caches an amount, which that family avoids. A design that falls back to face when an entry is missing would not
  overstate; the cost is keeping entries right through second borrows, partial repayments and buybacks. Worth its own
  ADR if the cap above becomes a limit.
- **Face value here, with the unearned interest added back when shares are priced.** The adapter stays as it is, and the
  process that sets the share price adds the interest not yet earned, computed from the fund's own `Take` events. That
  removes the transfer between depositors without an on-chain entry price, but the share price then no longer equals
  the on-chain NAV. Also an option if the cap becomes a limit.
