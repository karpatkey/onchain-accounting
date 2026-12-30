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

Signing order: all deploys, then Robinhood's Safe and the Council's 25 schedules, then the 25 executes.

1. **Deploy** the library, then the implementation, with `01_2_DeployNAVImplementation.s.sol` (`$DEPLOYER`; 5.16M and 5.00M
   gas). Both must have code before anyone signs. Two chains differ:
   - **HyperEVM:** its normal blocks hold 3M gas. Switch the deployer to big blocks first and use `--legacy`, as in
     [the ADR 0029 log](ADR0029_DEPLOY_LOG.md#eoa-deploys--01_2-2026-10-28).
   - **Robinhood** has no config here. Replay the two CREATE2 transactions of another chain as in
     [the ADR 0029 rollout](ADR0029_ROLLOUT.md#robinhood-4663). Their bytes are the same on every chain.
2. **Build and rehearse** the files, on a fresh block, with `preflight/rehearse_nav_upgrade.py` (`build`, then `rehearse`).
   `build` reads the live chain and refuses if the timelock, its delay, the Council's role or the operation is not as
   expected. The files go to `safe-transactions/`, which git ignores:
   - `<chain>-bounded-feed-reads-schedule.json`: the Council signs this one.
   - `<chain>-bounded-feed-reads-execute.json`: any account sends it after the delay.
   - `<chain>-bounded-feed-reads-upgrade.json`: input of the wrapper. **Never sign it**, it reverts for the Council.
   - `4663-bounded-feed-reads.json`: the Robinhood Safe signs this one.
3. **Security Council (5 of 8) signs the schedule.** After 3 days any account executes. On Robinhood the Safe (2 of 6) upgrades
   directly, with no delay.
4. **Record** the new addresses in `script/config/deployments/<chain>.json` and `DEPLOYED_ADDRESSES.md`. Until then
   `verify_step.py` fails on that chain: the pin is the new library, the record is the old one.

Order: the ten chains with registered feeds first (Ethereum, Gnosis, Base, Arbitrum, Optimism, BNB Chain, Arc, Polygon,
HyperEVM, Robinhood). HyperEVM prices HYPE and WHYPE, which this branch's config doesn't list. The other 16 price nothing yet
and can follow. The backup monitors of 2026-12-25 must wait for this upgrade on their chain.

**Before executing,** run `rehearse` again if a feed was registered since 2026-12-30. It fails when a limit changes a feed's
answer. The limits are 500,000 gas for a Chainlink, Redstone, API3 or sequencer feed and 3,000,000 for a Custom one. On that
day the feeds needing the most were a RedStone one (21,000) and NXM's (483,400).

**Pending on Ethereum:** operation `0xdeb58c9b6b0d4ff8918e9823f6b439120b5ae958d6b5cb52bd902608eff8b288` removes ETHx's monitor
and can execute from 2027-01-02 13:40 UTC. It is independent of this upgrade and may run before or after it.

Rollback is `upgradeToAndCall` back to the previous implementation, through the same path.

## Measured

- **Same results for working feeds:** every price and the full `getAccountNav` of seven accounts are byte-identical before and
  after, on Ethereum, Gnosis, Arbitrum and Base (`test/nav/fork/BoundedFeedReads.fork.t.sol`).
- **Gas:** `getAccountNav` costs 0.1% to 0.8% more (ENS endowment: 10,841,557 to 10,882,177 on warm storage).
- **Size:** `PriceFeedLib` 23,553 bytes (was 23,546; limit 24,576). NAV implementation 22,707, unchanged.
- **A feed that burns gas** now costs a read at most its limit per call to it (500,000, or 3,000,000 for a Custom feed),
  instead of 63/64 of everything left. A burning direct feed of a base asset costs that limit again in every read of an asset
  priced from it.
- **Addresses:** two independent clean builds on 2026-12-30 gave the pinned library and implementation addresses above.
- **Same code otherwise:** on all 26 chains the live implementation has one code, and it equals the new one byte for byte
  except for the library's address and its own. So the storage layout can't differ.

## Rehearsed on 2026-12-30

All 26 chains passed, on forks, with the files of step 2: deploy, schedule through the Council Safe, refused before the
delay, executed after 3 days by an unrelated account. On Robinhood the Safe upgraded directly. The upgrade transaction changed
one storage slot of the proxy, the implementation.

Every price, feed, tolerance, flag, adapter, instance, role and account NAV was read with both implementations in the same
block, before the schedule and again after the upgrade. **Nothing differed on any chain.** After the 3 days the NAVs do move
from their first reading, because interest accrues and rates move with time, by the same amount under both implementations.

On the ten chains with feeds, a feed that answers nothing made the old `getPriceData` revert and not the new one. The 16
others have no feed for their native token, so their price reads revert with `PriceFeedNotSet` before and after.

**Robinhood's equity feeds** pass all their gas on: no inner call has its own limit. The 26 need at most 30,800 gas, also
after 4, 6 and 8 days without a new print.

**Rollback** was rehearsed on Optimism, through the timelock.

| Chain | Fork block | Reads compared | Feeds measured | Timelock operation |
|---|---|---|---|---|
| Ethereum (1) | 26744426 | 593 | 71 | `0xfade785572fa558eba35d4cd73ef6cb6d257308fdd06bb539f7bcafc7f56567b` |
| Gnosis (100) | 50057971 | 135 | 10 | `0xeed99357a8e08825b1bc1cb69912acb39ef65d3958bc4b48f44071fc988578ba` |
| Base (8453) | 77299881 | 139 | 17 | `0xf11c205820f7be62644bf9655fc9ab88544dd7ec4297848da460679d22b50c4f` |
| Arbitrum (42161) | 538108495 | 135 | 15 | `0xdae82b05808ecbb248a957ee7783a93c5c3126596e84ad3fd756e69267bb4b4c` |
| Optimism (10) | 161525818 | 87 | 9 | `0x2afded75c8cb9420f0705aa21a2edec6cdad090285986c8db7003bab5b474d4f` |
| BNB Chain (56) | 142404937 | 73 | 10 | `0xe2d5e927f7c760ec50060589305632275d47ba3fd67753f2d54df4cd2e104c40` |
| Arc (5042) | 39114618 | 43 | 2 | `0x768aed99937001062c493f11daa7be2caf2818db4fd3beec84d8d0d2bdca17c0` |
| Polygon (137) | 99963284 | 67 | 4 | `0x075666429fcd4d9e3723e02e832ddeb0ad38887d118ffd2634bcca4a6dc15492` |
| HyperEVM (999) | 55299729 | 39 | 1 | `0xc3c464eb5fa25537e0cebe78424a4baa6308524bee6e239ce1cd779247f3dcfd` |
| Robinhood (4663) | 149920018 | 265 | 28 | none: the Safe upgrades directly |
| Unichain (130) | 67901123 | 31 | none | `0x416f11c78193aeee9d8ad4036c29cb4a6de423a38c4fd7de66bce6035b943ed4` |
| Monad (143) | 135359917 | 31 | none | `0xdd155ef6676f4553130876fca77a9083adb4ad9da1448aa302d7c8ba5f1c9c08` |
| Sonic (146) | 84838616 | 31 | none | `0xa7e37f19cf4204a9565eb8d0ffcce021cfef9434e359b1995999f03de58e89dc` |
| X Layer (196) | 79881489 | 31 | none | `0xc410995d055d65bf3d93908721bea4eec2d5bbd12fcf934046197da299dceef2` |
| opBNB (204) | 222134434 | 31 | none | `0x67ccc7cb5bd5d570f697d5e54e910d26dd4db87006067692a57a59f8654d79e1` |
| World Chain (480) | 39657459 | 31 | none | `0xecab29ad49853a19435e7a4da8932080cb856c5fbe50cc21dfd2aa34dbfbf738` |
| Mantle (5000) | 105260127 | 31 | none | `0x0ccab3a4d8d9e53568706dfe2b41f29fec2cb5eba8e3c9f51c89f6203dda19ce` |
| Plasma (9745) | 41674048 | 31 | none | `0xc1f997079292958dd9f8f3a0808a8a0af06a2473d1daa985d490d3180702665a` |
| 0G (16661) | 54268156 | 31 | none | `0x0495f909a2bc3d5ed23ba89fabbc476b87f24eaaf7cfb61e77df58a215aacd0b` |
| Celo (42220) | 86749841 | 31 | none | `0x4cd828ec9753b365fe20779a4473a1a3371e2c8ff2c4943296b99f4e6f8a22b0` |
| Hemi (43111) | 6065324 | 31 | none | `0xf7d19c840ce66f12ba0159ef75ff28ad750973278f6fbb314ebd2a2103f05ae4` |
| Avalanche (43114) | 104468318 | 31 | none | `0xdc0ca1c17b68553903cf6ec6fa84e59c4f6c47ba542cdc73dcc0349f74abb4cf` |
| Ink (57073) | 65152220 | 31 | none | `0xbe07b2af75ab204d00486902c276016c97dc1e8ff8866f494fd53997cdbdeb22` |
| Linea (59144) | 33039745 | 31 | none | `0xa5ea1d2c9ea6882d4689e3a78bed605ce407cbf8eb4811edfda47a50b92ea367` |
| Berachain (80094) | 30817965 | 31 | none | `0xbb113be33942d5efd68217ec844539ce2dfc18190e8c67ead14170c43306fc52` |
| Scroll (534352) | 37412140 | 31 | none | `0x05b55e8ce140531d21791010e4cd005ddb4eeefa47a2d1ec426ce560e1e4e502` |

An operation id covers the calls and the label (`bounded price-feed reads, chain <id>`), so building again gives the same id.
