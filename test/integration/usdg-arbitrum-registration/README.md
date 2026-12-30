# USDG Alpha NAV registration, Arbitrum (PENDING REVIEW: do not sign yet)

One NAV timelock operation of 5 calls on NAVCalculator `0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214` and AssetKindRegistry
`0xf60467a88C2b4d0f46C0c41C3Ba0C74da3d3CCD0`. Arbitrum only, so it cannot be batched with a mainnet round.

| File | What |
|---|---|
| `42161-usdg-nav-inner.json` | The 5 calls as the timelock makes them. Review aid: not for any Safe. |
| `42161-usdg-nav-schedule.json` | Security Council `0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537`: `scheduleBatch` on `0xAB92EA75D07792915eB1f29259354866B880dFC2`. |
| `42161-usdg-nav-execute.json` | Any account, 72h after the schedule executed. |

Calls, in order:

1. `registerAsset(USDG 0x004B...9bbC, 0xE9Bd...0B3c, Chainlink, 86400, None, ["Paxos","Stablecoin"])`
2. `setPegTolerance(USDG, 100)`
3. `registerAsset(ARB 0x912C...6548, 0xb2A8...48D6, Chainlink, 86400, None, ["Arbitrum","Governance"])`
4. `registerAsset(wARB 0x4187...7D25, 0xb2A8...48D6, Chainlink, 86400, None, ["Arbitrum","Governance","Merkl wrapper"])`
5. `addMetaInstances(MorphoVaultsMeta, [0x390c...BCfa, 0xbeeF...016a])`

Not in the operation: `grantRole(SUBMITTER_ROLE, <keeper>)` on the Merkl adapter `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF`.
It is a direct Council call and the keeper EOA is not decided.

Checks: `test/nav/fork/UsdgAlphaArbitrumNav.fork.t.sol` reads these two Safe files, and
`script/deploy/preflight/timelock_wrap.py rehearse` runs them through the Council Safe on a local fork.
