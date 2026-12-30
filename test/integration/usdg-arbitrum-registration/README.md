# USDG Alpha NAV registration, Arbitrum (PENDING REVIEW: do not sign yet)

| Step | File | Who |
|---|---|---|
| 1 | `42161-usdg-nav-0-deploy-feed.json` | Any sender. CREATE2 deploy of `syrupUSDG_L2_CustomPriceFeed` at `0xC15F6ea0468a5D497cfCf7e4529F7374A571080d`. Verify it on Arbiscan before step 2. |
| 2 | `42161-usdg-nav-schedule.json` | Security Council `0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537`, two transactions (below). |
| 3 | `42161-usdg-nav-execute.json` | Any account, 72h after step 2. Step 1 must have been sent. |
| - | `42161-usdg-nav-inner.json` | The 8 calls as the timelock makes them. Review aid: not for any Safe. |

The deploy is kept out of the timelock operation on purpose: inside it, anyone deploying the same bytecode first would
make `executeBatch` revert.

## Step 2, the Council batch
1. `scheduleBatch` on the NAV timelock `0xAB92EA75D07792915eB1f29259354866B880dFC2` (72h).
2. `grantRole(SUBMITTER_ROLE, 0x9922B19e1d625D74026c8b824CDC5e00fd044dD2)` on the Merkl adapter
   `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF`. **Not timelocked.** **The keeper address is pending Sisyphos's
   confirmation**: it holds the same role on mainnet; who runs its key has not been verified. A different keeper means
   regenerating this file. The role only lets the holder submit proofs that are checked against Merkl's root.

## The 8 timelocked calls
1. `registerAsset(USDG 0x004B506865409877C9fA29bfb1ebA929984B9bbC, 0xE9Bd4Ca2CDacb56cd06c9C4C5231e69c33340B3c, Chainlink, 86400)`
2. `setPegTolerance(USDG, 100)`
3. `registerAsset(ARB 0x912CE59144191C1204E64559FE8253a0e49E6548, 0xb2A824043730FE05F3DA2efaFa1CBbe83fa548D6, Chainlink, 86400)`
4. `registerAsset(wARB 0x418716F477ac68e23A8AD74CA8e318a6D0DD7D25, same feed as ARB, Chainlink, 86400)`
5. `registerAsset(syrupUSDG 0xE1B0dC5A21b10f1634fBfbE9976fBA2Ee2e1c762, 0xC15F6ea0468a5D497cfCf7e4529F7374A571080d, Custom, 86400)`
6. `addMetaInstances(MorphoVaultsMeta, [0x390c1bb01F3F627144a40617e287d4cE3D5aBCfa, 0xbeeFf72B77e7584a450E887125F25E8D8819016a])`
7. `addMetaInstances(MorphoMarketsMeta, [0xfc2a80cb390c45e7e79ad24792123fbf5a96d4653db44e29646fa7af159dda7c])` (syrupUSDG/USDG)
8. `addMetaInstances(MapleSavingsWalletMeta, [syrupUSDG])`

## Heartbeats
No margin, per ADR 0025 (registered = provider's declared value, enforced by `declared_heartbeat_guard.py`). Cost: the
USDG/USD feed lands every 86401-86427 s, so USDG reads stale for up to 27 s a day, and the SYRUPUSDG/USDG rate feed every
86400-86472 s, so syrupUSDG can for up to about 72 s a day. Consumers refuse and retry. Mainnet USDG is registered the
same way. Adding margin would let a dead feed read fresh, and would need the ADR changed.

## Checks
`test/nav/fork/UsdgAlphaArbitrumNav.fork.t.sol` reads these files.
