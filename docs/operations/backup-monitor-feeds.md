# Backup monitor feeds (2026-12-25)

**Do not sign these batches until both are true, or the owner has accepted the risk in writing:**

1. The bounded price read (branch `fix/bounded-price-read`) is live on that chain. Until then a monitor that loses its code
   or sends a malformed reply stops the NAV of every account holding the asset, for at least 3 days.
2. kpk-agents #1647 is merged. Until then a monitor that disagrees pauses every fund holding the asset, even as dust.

A fund mandate only accepts an asset that has a primary feed and a healthy monitor on the live NAVCalculator. This page
records which assets get a monitor, which can't, and how the change reaches the NAV. Nothing here has been sent.

Live state on 2026-12-25 matched the nav-config on all six configured chains. Robinhood (4663) has no config in this
repo (issue #352).

## Is adding a monitor safe for the funds already on this NAV?

**The value can't change. The funds' operations can.**

| Situation | Price and NAV value | What else happens |
|---|---|---|
| Monitor stale, reverting or zero | Unchanged | Not counted. With no healthy monitor left, the asset is in `monitorsUnhealthyPriceAssets`. kpk-agents warns and carries on. A mandate's price read reverts |
| Monitor differs by more than the tolerance | Unchanged | The asset is in `irregularPriceAssets`. kpk-agents then pauses subscriptions and redemptions of every fund holding it (condition 2), and a mandate can't settle |
| Monitor has no code, or its reply is malformed | **The read reverts** | `getPriceData`, `latestPrice` and `getAccountNav` revert for every account holding the asset (condition 1) |
| Monitor healthy | Unchanged | `getAccountNav` of the ENS endowment costs 20.45M gas instead of 20.37M |

**The third row has no quick way out.** Removing the monitor goes through the same timelock: a Security Council signing
round (5 of 8), then 3 days, during which the NAV of every holder can't be read. The bounded read is itself a timelocked
upgrade, so it has to be live first. On Robinhood the Safe (2 of 6) can remove the monitor at once.

API3 and RedStone feeds are upgradeable proxies, so each new monitor adds a party that could cause this. The row was
reproduced on 2026-12-25 by overriding the code of the live RedStone ETH monitor in an `eth_call`. Primaries and today's
monitors carry the same risk.

## Tolerance

Each tolerance is above the largest gap the two feeds had in any block of the 45 days to 2026-12-25, with margin. In a fast
market both feeds are right but one is late, and a flag at that moment would stop funds and mandates.

| Chain | Asset | Monitor | Heartbeat | Tolerance (bps) | Largest gap in any block | When | Live since |
|---|---|---|---|---|---|---|---|
| 1 | COMP | API3 `0xeBD595af56BeC336aA0F5233E82965c692B9599d` | 86400 | 500 | 392 | 2026-12-05 | Over a year |
| 1 | UNI | API3 `0x9871FB53FFB5a7d38ef094390E450b90d705C83B` | 86400 | 700 | 577 | 2026-12-04 | 2026-10-19 |
| 1 | USDS | API3 `0x6C3C2A615Ea3c592487b3e06ecAF01D9a3181f47` | 86400 | 150 | 5 | 2026-12-24 | 2026-06-10 |
| 1 | frxUSD | API3 `0x8BF42811876e1B692d0E70F61b80e1fbc68Ef1bf` | 86400 | 100 | 6 | 2026-12-07 | 2026-11-24 |
| 1 | syrupUSDC | RedStone `0xDFc8f9406E3a5CBe22Fa59B415125852bB9CF9e8` | 21600 | 100 | 3 (every 30 min) | | 2026-11-17 |
| 100 | xDAI, WXDAI | API3 DAI/USD `0x85b6dD270538325A9E0140bd6052Da4ecc18A85c` | 86400 | 100 | 8 | 2026-11-15 | Over a year |
| 100 | WETH | API3 `0x5b0cf2b36a65a6BB085D501B971e4c102B9Cd473` | 86400 | 400 | 307 | 2026-12-20 | Over a year |
| 100 | GNO | API3 `0x1D296b93a9679AEE6e6C307AAC537cCf0b2cC77c` | 86400 | 900 | 785 | 2026-12-19 | Over a year |
| 8453 | MORPHO | API3 `0x79F8622D4E4773Fab6f5d4C98779D97baA1e906e` | 86400 | 500 | 405 | 2026-12-04 | 2026-07-30 |
| 42161 | COMP | API3 `0xeBD595af56BeC336aA0F5233E82965c692B9599d` | 86400 | 600 | 475 | 2026-12-05 | Over a year |
| 4663 | USDG | API3 `0xCCd6CF334E7eA7DeE4c0c61bffd7410C1F82CEa1` | 86400 | 100 | 3 | 2026-12-08 | 2026-09-03 |
| 5042 | USDC | RedStone `0xBC00346ef584737ED7E56ae72C0004080e9F2977` | 86400 | 100 | 2 (every 30 min) | | 2026-07-24 |

The gaps were read at every block where either feed updated, found from the feeds' own events, so no block is missed. The
two RedStone feeds were read every 30 minutes instead. frxUSD and syrupUSDC are measured since they went live.

**Is a tolerance this wide worth having?** Yes, for what it is: it catches a frozen feed, a wrong feed and a unit error. It
doesn't catch a price that is wrong by less than the tolerance, and nothing else here does. GNO is the extreme: its price
jumped 21% in 35 seconds, and the two feeds were more than 400 bps apart for 85 seconds in the whole 45 days. 900 bps
means a mandate could settle GNO at a price up to 9% away from the second source. A lower value trades that for a short
stop: at 400 bps, those 85 seconds.

**Mandates accept these values.** A mandate copies the NAV's tolerance when it adopts an asset, and only requires it to be
above zero. A curator can set a tighter one for that fund, never a wider one.

## API3 feeds stop when nobody pays

Eleven of the thirteen assets rely on API3. A dAPI is updated while someone holds a paid subscription on
[market.api3.org](https://market.api3.org). Read from `Api3MarketV2` on 2026-12-25:

| Ends | Feeds |
|---|---|
| 2027-02-21 | Ethereum frxUSD |
| 2027-03-05 | Ethereum USDS |
| 2027-03-16 | Ethereum COMP and UNI, Gnosis ETH, DAI and GNO, Base MORPHO, Arbitrum COMP |
| 2027-03-21 | Robinhood USDG |

After that the NAV only loses the check, but a mandate stops: with no healthy monitor its price read reverts. Many API3
proxies on these chains stopped years or months ago this way, and API3 was removed from this config in July 2026. Someone
must own the renewals. Current prices are roughly 0.0004 to 0.0025 ETH a day per feed on Ethereum, 0.05 xDAI on Gnosis and
under 0.0004 ETH on Arbitrum, Base and Robinhood. Who pays today is not known.

## Assets that stay without a monitor

Held value is the gross value in the kpk Safes found in client-configs and vaults-indexer, read 2026-12-25. On Robinhood some positions are counted twice, once per linked Safe.
"API3, not paid" means API3 lists the pair but it has no live data on that chain; buying a subscription would cover it.

### Ethereum (33 of 55)

| Asset | Held | Why |
|---|---|---|
| rsETH | $7.5M | Rate asset. Option B below. API3's rate feed isn't live here |
| GHO | $4.6M | No API3 or RedStone feed. Pyth is pushed by third parties, with gaps of up to 67 h |
| sGHO | $4.6M | Rate asset, and its base GHO has no monitor either |
| NXM, wNXM | $3.4M | No second feed found |
| syrupUSDT | $3.1M | Rate asset. Option C |
| EURC | $2.4M | API3, not paid |
| sUSDS | $2.2M | Rate asset. API3 rate not paid. Option C |
| AAVE | $2.0M | API3, not paid. Chainlink's second AAVE feed is the same network |
| RWIV | $0.5M | Rate asset. Option C |
| BAL | $0.4M | **Rejected:** API3 marks BAL/USD deprecated, its subscription ended 2026-12-20, and it was up to 4,246 bps off |
| LsETH | $0.2M | Rate asset. Option B |
| osETH | $0.1M | RedStone's osETH/ETH still reverts. API3 rate not paid. Option C |
| ENS | $17k | API3 retired it |
| LDO | $12k | API3, not paid |
| RPL | $125 | API3 retired it |
| DAI | $69 | API3, not paid |
| RLUSD | $17 | No second feed found |
| ETH+ | $1 | No second feed. The repo's `ETHPlus_CustomPriceFeed` could check it, after a deployment |
| CRV, CVX, crvUSD, POL, USDG | Dust or none | API3, not paid |
| LINK | None | API3 retired it. The other Chainlink LINK feeds are the same network |
| eETH, ankrETH, sDAI | Dust or none | Rate assets. Option C |
| spUSDC, spUSDT, spETH, syrupUSDG | None | Rate assets. Option C |
| wARS | None | No second ARS feed found |

### Other chains

| Chain | Asset | Held | Why |
|---|---|---|---|
| 10 | wstETH | None | RedStone has no wstETH here. Option B |
| 10 | COMP | Dust | API3, not paid |
| 100 | sDAI | $6.4M | Rate asset. Option C. **API3's live sDAI/DAI is mainnet sDAI (1.18), not this vault (1.27): don't use it** |
| 100 | USDC.e | $1.0M | API3 USDC/USD stopped in June 2026 |
| 100 | wstETH | $0.3M | Rate asset. Option B, with API3 ETH/USD |
| 100 | EURe | $1.6k | API3 EUR/USD, not paid |
| 100 | USDT | $50 | API3 stopped in May 2025 |
| 100 | GHO, osGNO | Dust | GHO: no second feed. osGNO: Option C |
| 8453 | USDT | None | API3 stopped in January 2026 |
| 8453 | GHO, COMP | Dust or none | GHO: no second feed. COMP: API3, not paid |
| 42161 | rsETH | None | API3's rate feed is live. Option B with RedStone ETH/USD would avoid Chainlink on both legs |
| 42161 | GHO | $14 | No second feed |
| 42161 | syrupUSDC | $6 | Option B with RedStone USDC/USD |
| 4663 | ETH, WETH | $59k | API3 ETH/USD, not paid |
| 4663 | 26 stock and ETF tokens | $0.15M | RedStone doesn't publish on Robinhood, API3 retired its stock feeds, and Pyth has no data for the six tested |
| 5042 | wARS | None | No second ARS feed found |

Other networks checked: Chronicle's contracts only answer whitelisted readers, and every mandate would need to be added.
Pyth prices on these chains are mostly months old because nobody pushes them. eOracle's Ethereum addresses were not found.
There is no feed type for either Pyth or eOracle.

## Liquid staking tokens and vault shares

These are priced as a redemption rate times a base price.

- **A market price is the wrong backup for a mandate.** A normal market discount would flag a correct price. It is a useful
  depeg alarm with a wide tolerance (wstETH and rETH use 250 bps).
- **The same rate times a base price from another network is the better one.** It checks the base price and the arithmetic.
  It can't show that the protocol's own rate is wrong, since both sides start from it, and it doesn't detect a depeg.
- **syrupUSDC's monitor is weaker still.** RedStone repeats the vault's own rate, up to 6 hours late and in USDC. It only
  flags a sudden jump of the rate until RedStone follows, a unit error, or USDC moving more than 1% from $1. It satisfies a
  mandate without being an independent check. It is also unhealthy for about one block every 6 hours, because RedStone
  pushes about 12 seconds after its declared heartbeat; a mandate can't settle in that block.
- **Option B:** deploy the existing `ChainlinkCrossRateCustomPriceFeed` with Chainlink's exchange-rate feed and RedStone's
  or API3's base price. On 2026-12-25 this gave rsETH 1,704.07 against 1,708.18, and LsETH 1,763.14 against 1,767.39.
- **Option C:** no rate feed exists, so it needs a new contract: the vault's own rate times a second base feed. It only
  checks the base price.

**ETHx.** #393 removes its monitor because Chainlink shuts the ETHx/ETH feed down on 2027-01-06, not because the market
price disagreed. #392 says RedStone retired its ETHx feeds, but RedStone's ETHx/USD
`0xFaBEb1474C2Ab34838081BFdDcE4132f640E7D2d` was live on every day sampled over the last year, 78 bps apart at the 99th
percentile and 284 at most. It could replace the monitor. It isn't configured here: funds hold only dust and ETHx is due to
leave the NAV.

## Sending it

Built with `MigrateToMonitorFeeds` (planned as the timelock) and `timelock_wrap.py`; see
[the timelock procedure](../../script/deploy/ADR0029_ROLLOUT.md#after-the-handover-making-a-nav-change-through-the-timelock).
The files are in `test/integration/backup-monitor-feeds/`, where the fork test
runs them. `safe-transactions/`, where the tools write, is ignored by git.

| Chain | Import this file | Who signs | Then | Operation |
|---|---|---|---|---|
| 1 | `1-backup-monitor-feeds-schedule.json` | Security Council, 5 of 8 | Anyone sends `1-…-execute.json` after 3 days | `0xe9b39d9679dde9f0788fd6193cf1381e7be63c393fff2b7482a7a9833df2f2fd` |
| 100 | `100-…-schedule.json` | Security Council | Same | `0x8247e6caedb786ddea85f567aca0cb084fd83778ea72a26771f1861c0673a786` |
| 8453 | `8453-…-schedule.json` | Security Council | Same | `0x6c8ce37e8fbad156c2c5d8698b6f847ffec432371e45ebb63308d576b01d443c` |
| 42161 | `42161-…-schedule.json` | Security Council | Same | `0x6f91f954bd55c8945bdf5354e7cf3e039295f895004e894fc3dff54c2099bfdf` |
| 5042 | `5042-…-schedule.json` | Security Council | Same | `0x2108429b2383efef9c433caaa692c560f798e21f8f39ee11f2cbeb663cd45578` |
| 4663 | `4663-backup-monitor-feeds.json` | Robinhood Safe `0x2F0d561B9a8CD981e6E73069592BDeA4e48A8bec`, 2 of 6 | Takes effect at once, no timelock | None |

Never import a `*-migrate-monitor-feeds.json` file from `safe-transactions/`: it is the input of the wrapper and reverts for
the Council. Batches with other operation ids are from an earlier draft with lower tolerances: discard them.

For each asset the batch calls `setDivergenceTolerance(asset, tolerance)` and then
`addMonitorFeed(asset, feed, type, heartbeat)` on `0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214` with the values of the first
table (type 1 is RedStone, 2 is API3).

**Check that every feed is fresh right before executing.** Admission only refuses a feed that reverts or has no positive
price. An API3 feed that stopped updating is accepted, and the asset then has a monitor that never works. RedStone's feeds
revert once they are too old (seen on Arc after 3 days), which reverts the whole operation of that chain.

Merge the config after execution, so `main` keeps matching the live NAV. To undo one asset:
`removeMonitorFeed(asset, feed)`, through the same path.
