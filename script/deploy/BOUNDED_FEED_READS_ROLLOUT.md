# Rollout: bounded price-feed reads

`PriceFeedLib` now treats a feed without code, with a malformed reply or that burns its gas as a failed feed. Before, one such
feed, primary or monitor, reverted `getPriceData`, `latestPrice` and `getAccountNav` for every account holding its asset
(ADR 0029, "A failed read"). It also stops a caller who sends too little gas from getting a price of 0 or a skipped monitor.
**Nothing here is deployed yet.**

**Deploy first, merge after**, as in [the ADR 0029 rollout](ADR0029_ROLLOUT.md#decisions-2026-10-22). The rollout runs from
the PR branch, and the PR merges only once the live contracts match the tree. Merging earlier turns the bytecode-drift gate
(`.github/workflows/bytecode-drift.yml`, which runs on every push to `main` that touches `src/**`) red on `PriceFeedLib` and
the NAV implementation of every chain with a deployment record. Until the merge the nightly run audits `main`'s records
against `main`'s tree and stays green; it does not watch the new contracts. Audit them from the branch
(`bytecode_audit.py <chainId>`) after each chain's deploy.

## What changes on chain

| Contract | Change | Who |
|---|---|---|
| `PriceFeedLib` | New deployment at `0x9DBc979924016F2C5B0e38FA052bEC28798AECcB`, the same on every chain (CREATE2) | Any funded account, no role needed |
| NAV implementation | New deployment at `0xa6400F6A88E360040d298728D019D265CFA357e0` (CREATE2), linked to that library. Its own code is otherwise identical to the live one | Same |
| NAV proxy `0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214` | `upgradeToAndCall(new implementation, "")` | The holder of `DEFAULT_ADMIN_ROLE`: the timelock on 25 chains, the Robinhood Safe on 4663 |
| `NAVRegistryLib`, price feeds, balance adapters, `AssetKindRegistry` | Nothing | |

ABI: one new error, `IPrices.FeedReadOutOfGas(address)`. Storage: unchanged.

## Steps, per chain

1. **Deploy** the library and the implementation with `01_2_DeployNAVImplementation.s.sol` (`$DEPLOYER`). On Robinhood, which
   has no config here, replay the two CREATE2 transactions of another chain as in
   [the ADR 0029 rollout](ADR0029_ROLLOUT.md#robinhood-4663).
2. **Build the upgrade batch** and wrap it with `preflight/timelock_wrap.py`
   ([procedure](ADR0029_ROLLOUT.md#after-the-handover-making-a-nav-change-through-the-timelock)). Rehearse it on a fork.
3. **Security Council (5 of 8) signs the schedule.** After 3 days any account executes. On Robinhood the Safe (2 of 6) upgrades
   directly.
4. **Record** the new addresses in `script/config/deployments/<chain>.json` and `DEPLOYED_ADDRESSES.md`. Until then
   `verify_step.py` fails on that chain: the pin is the new library, the record is the old one.

Order: the nine chains with registered feeds first (Ethereum, Gnosis, Base, Arbitrum, Optimism, BNB Chain, Arc, Polygon,
Robinhood). The others price nothing yet and can follow. The backup monitors of 2026-12-25 must wait for this upgrade on their
chain.

**Before executing,** measure any feed registered since 2026-12-28: it must answer in full and well under its limit,
500,000 gas for a Chainlink, Redstone, API3 or sequencer feed and 3,000,000 for a Custom one. On that day the most expensive
registered on those nine chains used 33k and 486k.

Rollback is `upgradeToAndCall` back to the previous implementation, through the same path.

## Measured

- **Same results for working feeds:** every price and the full `getAccountNav` of seven accounts are byte-identical before and
  after, on Ethereum, Gnosis, Arbitrum and Base (`test/nav/fork/BoundedFeedReads.fork.t.sol`).
- **Gas:** `getAccountNav` costs 0.1% to 0.8% more (ENS endowment: 10,841,557 to 10,882,177 on warm storage).
- **Size:** `PriceFeedLib` 23,553 bytes (was 23,546; limit 24,576). NAV implementation 22,707, unchanged.
- **A feed that burns gas** now costs a read at most its limit per call to it (500,000, or 3,000,000 for a Custom feed),
  instead of 63/64 of everything left. A burning direct feed of a base asset costs that limit again in every read of an asset
  priced from it.
- **Upgrade path:** rehearsed on an Ethereum fork on 2026-12-25 with an earlier build of this library and a test salt for the
  implementation: Council schedule,
  refused before the delay, executed after 3 days by an unrelated account. The ENS endowment's NAV was then the same with the
  RedStone ETH monitor's code removed. The other chains and Robinhood are not rehearsed.
