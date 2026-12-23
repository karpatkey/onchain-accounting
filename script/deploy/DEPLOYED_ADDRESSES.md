# Onchain Accounting System (NAV) — Deployed Addresses

Canonical deployed-address reference for the Onchain Accounting System (NAV). The machine source of truth is `script/config/deployments/<chainId>.json` per chain (written by the deploy scripts); this file mirrors those records. The one exception is `UUPSPlaceholder` — a transient CREATE2 address used only during the atomic proxy deploy, identical everywhere and not persisted in the per-chain JSON; it is listed here for completeness.

Deployed across **25 chains**: 8 fully configured (custom price feeds + balance adapters) + 17 with the NAV implementation + proxy only (Avalanche also has 3 balance adapters deployed, not registered yet).

- **Roles (current, re-read 2026-12-15; PR #338 timelock handoff completed 2026-10-09):** `DEFAULT_ADMIN_ROLE` + `MANAGER` on the NAV are held by the `TimelockController` `0xAB92EA75D07792915eB1f29259354866B880dFC2` (`minDelay` 259200, 72 h); the security-council Safe `0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537` (5-of-8 on every chain) is the timelock's proposer and canceller and holds no NAV role directly (read onchain 2026-12-15 on chains 1, 143, 196, 204, 5042, 16661, 43111 and 43114); `AssetKindRegistry` holds `MANAGER` only, by design. The deployer EOA `0xAa5A7C7Ea51F276301f881F9CCB501a1dFeF4F72` holds no role. The Merkl rewards adapter `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` is administered by the security-council Safe only. The PR #338 step list and per-transaction log were removed after the migration completed (last present at commit `40ab9caf`).
- **Bridge:** deployed-but-dormant — only the `BridgeEscrow` implementation is deployed (no proxy, adapters, or wiring).
- **Polygon zkEVM is intentionally excluded** — the network is being sunset by Polygon, so the system is not deployed there.

---

## Canonical layer (CREATE2 — identical on every chain)

Deployed via the canonical CREATE2 deployer (`0x4e59b44847b379578588920cA78FbF26c0B4956C`), so each address is the same on all 25 chains.

**Redeployed 2026-08-18 — every address below changed.** The previous generation is listed under
*Superseded* at the end of this section; it is **abandoned in place**, still answering but no longer
maintained, so it will drift from the funds' true NAV as new assets and feeds land only on the new
stack. Consumers must move to `0x54EaD2A1…`.

**Upgraded in place 2026-09-29/30 (PR #338).** The proxy did not move; the implementation, both libraries and
every meta balance adapter did (the shared `MetaBalanceAdapter` base changed), and 17 wallet-yield meta adapters
were added. Superseded (still on-chain, unused): implementation `0x40e4134849308d53F85A8B685324E2189b13ff7D`,
PriceFeedLib `0x713e69954e11c2eD19dBB84950674D6a68DBfebc`, NAVRegistryLib
`0x55b6AA29D296Eb2Ee0e7b76686eaA2e479CA3511`; the old meta-adapter addresses were in
the `script/config/deployments/<chainId>.pre-swap.json` sidecars, removed after the migration (last present at commit `40ab9caf`).
The throwaway 1/1 ops Safe `0xEEd8dC3c034Be12ff66646cCaAf07D35C43E8AA1` that executed the swaps holds no role.

| Contract | Address |
| --- | --- |
| **NAVCalculator proxy** | `0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214` — the address every consumer should call |
| NAVCalculator implementation | `0x1D7a950730620795434216827B8D15B6Fc37e79a` (ADR 0029, deployed 2026-10-28 on all 25 + Robinhood; becomes live on each chain when its Council batch executes `upgradeToAndCall` — until then the proxy still runs the previous `0xA7243DCDF7e4D6f8FA20A9F022186C0d0778C2b6`. Tx list: `script/deploy/ADR0029_DEPLOY_LOG.md`) |
| PriceFeedLib | `0xaBCC2526a6ebCFE637EB2B660410adff60eCFB73` (linked into the implementation above; previous `0x0f913658d70BB19b7B42eF9926c3df7c70fafCf2`) |
| NAVRegistryLib | `0x3D5369B0b2044d62a8f643bf9a2b8CC03775934D` |
| ERC20Default balance adapter | `0x4Bc39Dce61245F5A63189d1FA03E6D76646f1EE6` (created inside `NAVCalculator.initialize`; identical everywhere) |
| UUPSPlaceholder | `0x85Ee38b0385D042918a59C01dB319b6eDdF7A8Cf` (temporary impl during atomic proxy deploy) |
| TimelockController | `0xAB92EA75D07792915eB1f29259354866B880dFC2` — OpenZeppelin `TimelockController` (CREATE2, identical on all 25 chains). `minDelay` 259200 (72 h), proposer + canceller = the security-council Safe, open executor, self-administered. Holds `DEFAULT_ADMIN_ROLE` + `MANAGER` on the NAV (PR #338) |
| BridgeEscrow implementation | `0xe2237d9776041514b1AC66856407Ed344b480De0` (dormant; recorded on 23 chains — no record on HyperEVM (999) or Arc (5042), the two in-scope chains brought up without the bridge layer) |

**Superseded 2026-08-18** (do not call): proxy `0x80eD5cc6cEbAe4fEE1eD8687279aa492A50afa8d`,
implementation `0x07bd077cFB40bBDa8A67d0D33ce41b974aB0F8a8`, PriceFeedLib
`0x450421a334DE63F75e1d47399d9713f755aaEfF2`, NAVRegistryLib
`0x549f6fB0EC34E18A82A320b79C968a9Ca6e7b96b`, ERC20Default
`0x41967559D0a20Ad102F6e27b7723b1963390aD75`.

### `AssetKindRegistry` — same address on every chain

| Contract | Address |
| --- | --- |
| `AssetKindRegistry` | `0xf60467a88C2b4d0f46C0c41C3Ba0C74da3d3CCD0` (all 25 chains) |

Deployed via the canonical CREATE2 deployer (`0x4e59b44847b379578588920cA78FbF26c0B4956C`) with salt
version `DeploySalts.ASSET_KIND_REGISTRY = 2`. Its only constructor argument is the NAV proxy, which is
itself CREATE2-identical fleet-wide, so the init-code hash is the same on every chain and the salt
yields one address everywhere. It holds `MANAGER` on the NAV and is the path through which assets are
registered, classified and labelled in one transaction.

**Superseded generation 1** (deployed 2026-08-18 with plain `CREATE`, so the address followed the
deployer's nonce and came out as **14 distinct addresses across the 24 chains**, several colliding only
because their nonces happened to match). Those contracts are still on-chain but are wired to nothing:
`setAssetKindRegistry` was repointed at the CREATE2 address and their `MANAGER` role on the NAV was
revoked. Do not read them, and do not carry a per-chain registry address out of an old record —
`.AssetKindRegistry` in `script/config/deployments/<chainId>.json` now holds the same value for every
chain. The salt is version `2`, not `1`, precisely so a gen-1 address can never be mistaken for it.

### NAV-only balance adapters — also one address on every chain

These adapters take the NAV proxy as their **only** constructor argument. The NAV proxy is itself
CREATE2-identical fleet-wide, so each has the same init-code hash everywhere and one salt yields one address:

| Adapter | Address | Chains |
| --- | --- | --- |
| `AaveV3InstancesMeta` | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` | 1, 10, 100, 8453, 42161; 43114 deployed, not registered yet |
| `AaveV4SpokesMeta` | `0xAd5b905ad5BB13909aE658a1910bC4cdFcD81dE3` | 1; 43114 deployed, not registered yet |
| `AaveV3SafetyModule` | `0xa356717027B5d4010a7449904545E5aFb355Bdc9` | 1 |
| `BalancerV3PoolsMeta` | `0x8AE70624CB7729B0408C8f0ce8ffdac9974FE33A` | 1, 8453, 42161 |
| `CurvePoolsMeta` | `0x4c25B00401d28d5F6FC65a7Af8386b239FA5e735` | 1 |
| `EulerVaultsMeta` | `0x331566e8F7b48Fa683fE865403Cf4311b50A7710` | 1 |
| `FluidFTokensMeta` | `0xb1a03cDD28cAA91f409C417C9f56ab53bc9d7ae9` | 1, 137, 8453, 42161 |
| `GearboxV3MarketsMeta` | `0xE338E5d4F7adF34107239D59828DEAD2fa2cfD86` | 1 |
| `MorphoVaultsMeta` | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` | 1, 42161 |
| `OriginARMsMeta` | `0xc99CbDdbd5f02CA6f678B730DD3905A04E53A179` | 1 |
| `SymbioticVaultsMeta` | `0x320699dE0693d71C28f5559a68635495AdA0826c` | 1 |
| `YieldBasisMarketsMeta` | `0x8A301651eD393029E75eDC8383A90bF79332c2d3` | 1 |
| `YoVaultsMeta` | `0x64Fb8b1d04b28B0389beEB76E844e2935E25f4b3` | 1 |
| `AaveSavingsWalletMeta` | `0x36A3F6424FB9AA5B1a3cDD33B2cE09C0c5035D8F` | 1 |
| `AnkrStakedEthWalletMeta` | `0xc157f1dF063b161Ec9a89aE25aeBc6fB95b6E90e` | 1 |
| `CoinbaseStakedEthWalletMeta` | `0x91d437752463B60103d515c16680d0a17C1c91F9` | 8453 |
| `EthenaSavingsWalletMeta` | `0x51970009da25B52048ACBBB850B11aa198bdC64B` | 1 |
| `EtherFiStakedEthWalletMeta` | `0x8a6fde256DD9B262596A22BC4a6c8292Fc3a5D65` | 1, 8453, 42161 |
| `KelpRestakedEthWalletMeta` | `0xc0A8E9FA22F28bDE931624c6A454DE649a790273` | 1, 42161 |
| `LidoStakedEthWalletMeta` | `0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90` | 1, 10, 100, 8453, 42161 |
| `LiquidCollectiveStakedEthWalletMeta` | `0x1473445103673F89Af909387eB905B4328D522D3` | 1 |
| `MapleSavingsWalletMeta` | `0xDeE2BcC847DFc113ec70296C5D31e055a6cd902b` | 1, 42161 |
| `NexusMutualVaultsWalletMeta` | `0xeA71c3af5127f7fC0F791FE0bFfF9826Ea589060` | 1 |
| `ReserveBasketsWalletMeta` | `0x11e68edfBc0449b1c863e11b866B7aF4290F8469` | 1 |
| `RocketPoolStakedEthWalletMeta` | `0x75D1cB3040Dc0322C3f747807360A1Ec03A80eB4` | 1 |
| `SkySavingsWalletMeta` | `0xb967b206445ca58445d09b6CE9878add5Bb14dd4` | 1, 100 |
| `SparkSavingsWalletMeta` | `0xd848BE8B5f580C7F8a7f93256DD218cf06CAcd3f` | 1 |
| `StaderStakedEthWalletMeta` | `0x30c6A35827E3dC294f410073C305C8b3f91f1a4a` | 1 |
| `StakeWiseV3OsTokenWalletMeta` | `0x818dD183121641B09752891bB7E971b0FE29e101` | 1, 100 |

Each is registered at this address on every chain listed, with two exceptions on chain 1, deployed but **not yet registered** on the NAV Calculator: `OriginARMsMeta` and `YieldBasisMarketsMeta` (deployed 2026-12-15 for ETH Alpha v2; the assisted `OriginARMWithdrawalQueueAssisted`, which is plain CREATE, is likewise unregistered). Their registration is pending a Security Council batch through the NAV timelock; until then they are marked † in the Ethereum table below. On Avalanche (43114), `AaveV3InstancesMeta` and `AaveV4SpokesMeta` (and `MerklRewards`, listed further down) are deployed (2026-12-18) but not registered yet, see the Avalanche section below. The address is a pure function
of (creation code, NAV proxy, salt version), so it can be re-derived rather than trusted — see
`test/nav/Create2FleetWideAddresses.t.sol`, which pins the original ten and asserts they do not vary by chain. The 17
wallet-yield adapters (added 2026-09-29 by PR #338; Renzo's has since been removed from the NAV and is no longer listed) are NAV-only too, and are confirmed identical across every chain
that deploys them by `published_addresses_guard.py` against the records.

**Every other balance adapter and all custom price feeds remain plain CREATE, and correctly so:** their
constructors take chain-specific protocol addresses, so their init code genuinely differs per chain and CREATE2
could not give them a shared address. Read those per-chain from the deployment records.

> **Deployments-JSON keys** (for `jq` lookups in `script/config/deployments/<chainId>.json`): `NAVCalculatorProxy`, `NAVCalculatorImplementation`, `PriceFeedLib`, `NavRegistryLib` (mixed case — deliberate, to keep the library's CREATE2 salt stable), `BridgeEscrowImplementation`; the default adapter is at `.balanceAdapters.ERC20Default`.

---

## Chains (25)

| Chain | Chain ID | Scope | Custom price feeds | Balance adapters (excl. ERC20Default, incl. † not registered) |
| --- | --- | --- | --- | --- |
| Ethereum | 1 | full | 32 | 50 |
| Optimism | 10 | full | 0 | 5 |
| Arbitrum | 42161 | full | 5 | 13 |
| Base | 8453 | full | 4 | 10 |
| Gnosis | 100 | full | 3 | 8 |
| BSC | 56 | full | 0 | 2 |
| Polygon | 137 | full | 0 | 3 |
| Berachain | 80094 | impl + proxy | — | — |
| Ink | 57073 | impl + proxy | — | — |
| Linea | 59144 | impl + proxy | — | — |
| opBNB | 204 | impl + proxy | — | — |
| Sonic | 146 | impl + proxy | — | — |
| Unichain | 130 | impl + proxy | — | — |
| Scroll | 534352 | impl + proxy | — | — |
| X Layer | 196 | impl + proxy | — | — |
| Celo | 42220 | impl + proxy | — | — |
| Avalanche | 43114 | impl + proxy; 3 adapters deployed 2026-12-18, not registered yet; AVAX feed, USDt, USAT, Merkl-wrapped USAT pending | — | 3 (not registered) |
| Mantle | 5000 | impl + proxy | — | — |
| World Chain | 480 | impl + proxy | — | — |
| Monad | 143 | impl + proxy | — | — |
| Plasma | 9745 | impl + proxy | — | — |
| Hemi | 43111 | impl + proxy | — | — |
| 0G | 16661 | impl + proxy | — | — |
| HyperEVM | 999 | impl + proxy | — | — |
| Arc | 5042 | impl + proxy + assets | 1 | 1 |

The 17 impl+proxy chains run the canonical layer only (Avalanche also has 3 adapters deployed, not registered yet); custom price feeds and balance adapters are registered as assets land on each.

---

## Balance adapters (per chain)

Entries marked † are **deployed but NOT registered on the NAV Calculator**. The contract exists at its CREATE2
address and is verified, but the NAV does not call it, so it contributes nothing to any reading and costs nothing
on the read path. They are pre-provisioned so that onboarding a pool or market later is a single
`addMetaBalanceAdapter` transaction instead of a deploy plus a registration. They are deliberately absent from
`nav-config/`, which is the tree `06_Configure` reads — adding them there is what activates one.


Generated from `script/config/deployments/<chainId>.json`, the only place deployed addresses live. Entries
marked ★ are the CREATE2 adapters listed above, identical on every chain; the rest are plain `CREATE` and
unique per chain because their constructors take chain-specific protocol addresses. `ERC20Default` is
omitted: it is minted inside `initialize()` and appears in the canonical layer above.

Entries marked ☆ are CREATE2 too, but with a **weaker** guarantee than ★: they take one chain-specific
protocol address alongside the NAV, so they share a single address across the chains that share that protocol
address, and take a different — still deterministic — address where it differs.

`Deployed on` is where the adapter actually exists today; `would reuse` is where a future deployment would land
on the same address. They are different claims and are kept in separate columns — CREATE2 fixes *where* a contract
lands, not *whether* it exists, and an adapter is deployed on a chain only when the funds hold that protocol's
positions there.

| Adapter | Address | Deployed on | Would reuse this address on | Because |
| --- | --- | --- | --- | --- |
| UniswapV3PoolsMeta ☆ | `0x2F7e8f78FD8EE977F6D53752b03A79c77012Ba52` | 1 | 10, 137, 42161 | those chains host the canonical NonfungiblePositionManager at `0xC36442…FE88` |
| UniswapV3PoolsMeta ☆ | `0xaC47D9Cbe8B3EDc9c9d1a6c8092054299bBC1adE` | 100 | — | Gnosis hosts its OWN Uniswap V3: NPM `0xAE8fbE…9FA3`, factory `0xe32F7d…89B1`. A different constructor arg, so a different address — it is not part of the row above |
| MorphoMarketsMeta ☆ | `0x08e590BcFc753fC6383aFE327253558C962D3EB6` | **1, 8453** | — | both host Morpho at `0xBBBB…FFCb`, so both already answer at this one address |
| MorphoMarketsMeta ☆ | `0xCFf47e28B51a7f4599150f73c348E1a155A93437` | 42161 | — | Arbitrum's Morpho is a separate deployment at `0x6c247b1F…8F5e` |
| OriginARMWithdrawalQueueAssisted ☆ | `0x87fEECcF22B9CE436E71c3921d6124957abc119F` | 1 | — | its constructor takes the Origin WETH ARM `0x68025A4615407993A680102b08a23A61D11C657C`, WETH and the admin (the Security Council Safe `0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537`) alongside the NAV; that ARM exists on Ethereum only |
| FluidVaultsMeta ☆ | `0x161EB6952Ffc4319a05bd8FEBB1B90283F267005` | 1 | 56, 137, 8453, 9745, 42161 | Fluid deploys its VaultResolver deterministically at `0xA5C3E165…95cC` on all six |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` | **1, 10, 56, 100, 137, 8453, 42161**; 43114 deployed, not registered yet | — | Merkl deploys its Distributor deterministically at `0x3Ef3D8bA…D9Ae` on all eight, so all three constructor args (distributor, NAV, admin) are fleet-identical and one salt yields one address. **The admin is a constructor arg**, so changing it would move this address on every chain at once — hand admin over with `grantRole`/`renounceRole`, never by redeploying |
| UniswapV3PositionVaultsMeta ☆ | `0x6Cc532887D47F0B9E2C4224694B2F0CF2213041a` | 4663, deployed 2026-12-23, not registered yet | — | binds Robinhood Chain's own NonfungiblePositionManager `0x73991a25…E0D3`. Chain 1's config binds the canonical `0xC36442…FE88` instead, which gives `0xcFdD18dEC07EcB4D957Bf9DCAfC80E95B5AEae53` (not deployed) |

Membership of the Uniswap V3 list is decided by **calling** `name()`/`factory()` on the candidate chain, never
by checking that the address has code: several chains carry unrelated code at `0xC36442…FE88`, and Base's real
position manager is at a different address entirely.

**Robinhood Chain (4663) has no chain config or deployment record in this repo (issue #352)**, so its
`UniswapV3PositionVaultsMeta` is recorded only in the table above, not under a chain heading. Script `04` cannot
run there, so the deployer EOA `0xAa5A7C7Ea51F276301f881F9CCB501a1dFeF4F72` called the canonical CREATE2 deployer
directly with the salt and init code `04` would use (tx
`0x3f1bec8779fce1fb9ce69d294aa673492e53586f6056b9651bd2bb6af513fc89`). Its address equals the pin in
`test/nav/Create2FleetWideAddresses.t.sol`. Verified on Sourcify (exact match), robin.etherscan.io and Tenderly.
**Not registered on the NAV yet.** Registration is one `addMetaBalanceAdapter(0x6Cc5…041a, instances)` call from the
Robinhood Safe `0x2F0d561B9a8CD981e6E73069592BDeA4e48A8bec`, which holds `MANAGER`. There is no timelock on 4663.
The instances are the four kpk WETH/USDG vaults, each address widened to `bytes32`:
`0x4019362Bf5cf0f6F480C1Ba8Da6ce1A62A89F984` (0.01%), `0xbE824E6f4c5058a9B934f6EFbC79feb919045783` (0.05%),
`0x7CFf9c855A2cEED2cCF4bD722B6CDc4AB6EF2f32` (0.3%) and `0xbEe663555820d2770DA6a1604C518903C09a8d7D` (1%).

### Ethereum (1)

| Adapter | Address |
| --- | --- |
| AaveSavingsWalletMeta ★ | `0x36A3F6424FB9AA5B1a3cDD33B2cE09C0c5035D8F` |
| AaveUmbrella | `0x7299757E188000ca576c4197E1Ed1c53A04AC995` |
| AaveV3InstancesMeta ★ | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` |
| AaveV3SafetyModule ★ | `0xa356717027B5d4010a7449904545E5aFb355Bdc9` |
| AaveV4SpokesMeta ★ | `0xAd5b905ad5BB13909aE658a1910bC4cdFcD81dE3` |
| AnkrStakedEthWalletMeta ★ | `0xc157f1dF063b161Ec9a89aE25aeBc6fB95b6E90e` |
| BalancerV3GaugesMeta | `0x1EE1b9dA14225B8a6Dd8D87d1052eC4D37A6E362` |
| BalancerV3PoolsMeta ★ | `0x8AE70624CB7729B0408C8f0ce8ffdac9974FE33A` |
| CapSavings | `0xEc605FC2521792f2018dF92Bb5aDBf85EB417cb6` |
| CapStablecoin | `0x121583E21C671e9B1193FE478ec9dc9D73D73a3F` |
| CompoundV3CometsMeta | `0xDf85833a69B74e86e38160405a12bA7356AcdCdf` |
| ConvexCurveLPStakingMeta | `0xB41E5A6F34FdD511716Ee455cb6047D1Fcc171F6` |
| CurveGaugesMeta | `0xC0c22b89E9cC80a3891dF0ceF1e81b78b865F646` |
| CurvePoolsMeta ★ | `0x4c25B00401d28d5F6FC65a7Af8386b239FA5e735` |
| EthenaCooldown | `0x3F12f2baf245eeF00F6b0C5C2173Df990FFBa796` |
| EthenaSavingsWalletMeta ★ | `0x51970009da25B52048ACBBB850B11aa198bdC64B` |
| EtherFiStakedEthWalletMeta ★ | `0x8a6fde256DD9B262596A22BC4a6c8292Fc3a5D65` |
| EtherFiWithdrawalQueueAssisted | `0xd074FAf8D8f2909BE3E6D51c219916065c5d870A` |
| EulerVaultsMeta ★ | `0x331566e8F7b48Fa683fE865403Cf4311b50A7710` |
| FluidFTokensMeta ★ | `0xb1a03cDD28cAA91f409C417C9f56ab53bc9d7ae9` |
| FluidVaultsMeta ☆ | `0x161EB6952Ffc4319a05bd8FEBB1B90283F267005` |
| GearboxV3MarketsMeta ★ | `0xE338E5d4F7adF34107239D59828DEAD2fa2cfD86` |
| KelpRestakedEthWalletMeta ★ | `0xc0A8E9FA22F28bDE931624c6A454DE649a790273` |
| KelpWithdrawalQueue | `0x136439b0CA2Ff5e9Ec8dC472222248E3A57CeF43` |
| LidoStakedEthWalletMeta ★ | `0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90` |
| LidoWithdrawalQueue | `0xD32d7db9c94E0A08ef354D73d618B86b8215A2cF` |
| LiquidCollectiveStakedEthWalletMeta ★ | `0x1473445103673F89Af909387eB905B4328D522D3` |
| MapleSavingsWalletMeta ★ | `0xDeE2BcC847DFc113ec70296C5D31e055a6cd902b` |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| MorphoMarketsMeta ☆ | `0x08e590BcFc753fC6383aFE327253558C962D3EB6` |
| MorphoVaultsMeta ★ | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` |
| NexusMutualStakingPoolsAssisted | `0x535861D4f3AE8eC84d0aEd11134fF5F992b47F8D` |
| NexusMutualVaultsWalletMeta ★ | `0xeA71c3af5127f7fC0F791FE0bFfF9826Ea589060` |
| OriginARMsMeta ★ † | `0xc99CbDdbd5f02CA6f678B730DD3905A04E53A179` |
| OriginARMWithdrawalQueueAssisted ☆ † | `0x87fEECcF22B9CE436E71c3921d6124957abc119F` |
| PolygonStakingMeta | `0x905c04819dd4DB75590663658B7cd635aD67B151` |
| ReserveBasketsWalletMeta ★ | `0x11e68edfBc0449b1c863e11b866B7aF4290F8469` |
| RocketPoolStakedEthWalletMeta ★ | `0x75D1cB3040Dc0322C3f747807360A1Ec03A80eB4` |
| SkySavingsWalletMeta ★ | `0xb967b206445ca58445d09b6CE9878add5Bb14dd4` |
| SparkLend | `0x9ad8dDaAD5166f2f0Fe4e883aFe78902f8BF0CAE` |
| SparkSavingsWalletMeta ★ | `0xd848BE8B5f580C7F8a7f93256DD218cf06CAcd3f` |
| StaderStakedEthWalletMeta ★ | `0x30c6A35827E3dC294f410073C305C8b3f91f1a4a` |
| StaderWithdrawalQueue | `0xCB975897AfA295C8fAEB0C33B333C77B95195094` |
| StakeWiseV3ExitQueueAssisted | `0x662F43D46b10D57C5F1970684BD0e35CD3e5DFa7` |
| StakeWiseV3OsTokenWalletMeta ★ | `0x818dD183121641B09752891bB7E971b0FE29e101` |
| StakeWiseV3VaultsMeta | `0xE97bE4B11EE8D65A123dD99bDdec7a4fDcA6359E` |
| SymbioticVaultsMeta ★ | `0x320699dE0693d71C28f5559a68635495AdA0826c` |
| UniswapV3PoolsMeta ☆ | `0x2F7e8f78FD8EE977F6D53752b03A79c77012Ba52` |
| YieldBasisMarketsMeta ★ † | `0x8A301651eD393029E75eDC8383A90bF79332c2d3` |
| YoVaultsMeta ★ | `0x64Fb8b1d04b28B0389beEB76E844e2935E25f4b3` |

### Optimism (10)

| Adapter | Address |
| --- | --- |
| AaveV3InstancesMeta ★ | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` |
| CompoundV3CometsMeta | `0xc4422B74ddb9057fcFc9DB64EF7ce166eD6862CA` |
| LidoStakedEthWalletMeta ★ | `0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90` |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| UniswapV3PoolsMeta ☆ † | `0x2F7e8f78FD8EE977F6D53752b03A79c77012Ba52` |

### Arbitrum (42161)

| Adapter | Address |
| --- | --- |
| AaveV3InstancesMeta ★ | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` |
| BalancerV3GaugesMeta | `0xDe49FB1096Bb3B2A631183779482441c5505dAf8` |
| BalancerV3PoolsMeta ★ | `0x8AE70624CB7729B0408C8f0ce8ffdac9974FE33A` |
| CompoundV3CometsMeta | `0x84e2a1205e0bB6F4ECe35c5383948c4607eceEB0` |
| EtherFiStakedEthWalletMeta ★ | `0x8a6fde256DD9B262596A22BC4a6c8292Fc3a5D65` |
| FluidFTokensMeta ★ | `0xb1a03cDD28cAA91f409C417C9f56ab53bc9d7ae9` |
| KelpRestakedEthWalletMeta ★ | `0xc0A8E9FA22F28bDE931624c6A454DE649a790273` |
| LidoStakedEthWalletMeta ★ | `0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90` |
| MapleSavingsWalletMeta ★ | `0xDeE2BcC847DFc113ec70296C5D31e055a6cd902b` |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| MorphoMarketsMeta ☆ | `0xCFf47e28B51a7f4599150f73c348E1a155A93437` |
| MorphoVaultsMeta ★ | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` |
| UniswapV3PoolsMeta ☆ † | `0x2F7e8f78FD8EE977F6D53752b03A79c77012Ba52` |

### Base (8453)

| Adapter | Address |
| --- | --- |
| AaveV3InstancesMeta ★ | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` |
| BalancerV3GaugesMeta | `0xb9210b8311EA6Cee6cc9D1f8D4c29371fDA23495` |
| BalancerV3PoolsMeta ★ | `0x8AE70624CB7729B0408C8f0ce8ffdac9974FE33A` |
| CoinbaseStakedEthWalletMeta ★ | `0x91d437752463B60103d515c16680d0a17C1c91F9` |
| CompoundV3CometsMeta | `0xcf359A24511f6CEBE19125FE733338FCAe28Fc2E` |
| EtherFiStakedEthWalletMeta ★ | `0x8a6fde256DD9B262596A22BC4a6c8292Fc3a5D65` |
| FluidFTokensMeta ★ | `0xb1a03cDD28cAA91f409C417C9f56ab53bc9d7ae9` |
| LidoStakedEthWalletMeta ★ | `0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90` |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| MorphoMarketsMeta ☆ | `0x08e590BcFc753fC6383aFE327253558C962D3EB6` |

### Gnosis (100)

| Adapter | Address |
| --- | --- |
| AaveV3InstancesMeta ★ | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` |
| LidoStakedEthWalletMeta ★ | `0x7ED4F12798ea3f26AE02a6521eE84702CE5f8f90` |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| SkySavingsWalletMeta ★ | `0xb967b206445ca58445d09b6CE9878add5Bb14dd4` |
| StakeWiseV3ExitQueueAssisted † | `0x6E23b1f1447c95E50e06c0F40C64F3f7ff717Eea` |
| StakeWiseV3OsTokenWalletMeta ★ | `0x818dD183121641B09752891bB7E971b0FE29e101` |
| StakeWiseV3VaultsMeta | `0x04f7a5Faaa9da0a163814e8C30ED7435F159A8eC` |
| UniswapV3PoolsMeta ☆ | `0xaC47D9Cbe8B3EDc9c9d1a6c8092054299bBC1adE` |

† `StakeWiseV3ExitQueueAssisted` replaces `0xE1e163663961237C0955b665188864f0fD281020`, which stays registered on the Gnosis NAV until the pending swap goes through the NAV timelock.

### Polygon (137)

| Adapter | Address |
| --- | --- |
| FluidFTokensMeta ★ | `0xb1a03cDD28cAA91f409C417C9f56ab53bc9d7ae9` |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| UniswapV3PoolsMeta ☆ † | `0x2F7e8f78FD8EE977F6D53752b03A79c77012Ba52` |

### BNB Chain (56)

| Adapter | Address |
| --- | --- |
| MerklRewards ☆ | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |
| MorphoMarketsMeta ☆ † | `0x08e590BcFc753fC6383aFE327253558C962D3EB6` |

### Arc (5042)

| Adapter | Address |
| --- | --- |
| MorphoVaultsMeta ★ | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` |

### Avalanche (43114)

| Adapter | Address |
| --- | --- |
| AaveV3InstancesMeta ★ † | `0xa1b3c695A768A6Ce571fF699F463224CB32260C1` |
| AaveV4SpokesMeta ★ † | `0xAd5b905ad5BB13909aE658a1910bC4cdFcD81dE3` |
| MerklRewards ☆ † | `0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF` |

Deployed 2026-12-18 by `04_DeployBalanceAdapters` from the deployer EOA `0xAa5A7C7Ea51F276301f881F9CCB501a1dFeF4F72`
(txs `0xc68055a9e55e12fcc936809f048506596137fe96cee3c40fa36dc3b9aca5e5e8`,
`0x07b4a7a2a412f586ea5cb910628193016ef088b9970c452b5d2c4581b4052bc3`,
`0x08f7d2723a19e7f495d4dc791149618928b3a0b75f789dd7ac280eb1213f01fd`); the runtime code of each is identical to chain 1.
**None is registered on the NAV yet.** Registration, with USDt, USAT, the Chainlink AVAX/USD feed and classification for
native AVAX (pre-registered by `initialize()` with no feed), the instances in `nav-config/meta-balance-adapters/43114.json`
(the Aave V3 data provider and the V4 Main and Forex spokes) and Merkl's "Tether America USD (wrapped)"
`0x2CD993C00326778fE7613c76917cb623FE58533C` (`USAT_MerklWrapped`, priced like USAT, the token the Avalanche Merkl
campaigns pay in), is a Security Council `scheduleBatch` through the NAV timelock.

`MerklRewards` admin: the deployer granted `DEFAULT_ADMIN_ROLE` to the security-council Safe
`0x8b884f80B3B839F52b6cE168f133e7a5D1f0A537` (tx `0x0824734440fc6154b5dbb4a50944fd25941549b711682cf774976779c918b553`)
and renounced its own (tx `0x303dc7efdd328482c8a1464ecbd65de58ae9ebc7ba4c3239a5afeb55d4e5e435`). No `SUBMITTER_ROLE`
holder yet; the Security Council grants it directly (no timelock).

## Assisted-adapter assistants (per chain, plain CREATE)

Delegatecall action modules for the assisted adapters. They are **not** registered on the NAV Calculator —
the owner Safe delegatecalls them, so the adapter sees `msg.sender = Safe`. Recorded at the top level of
`script/config/deployments/<chainId>.json`, not under `balanceAdapters`.

**ADR 0030 redeploy (2026-11-04):** the assisted adapters and these Assistants were redeployed with the keeper path
(`submitFor` / `removeFor` / `evict` / `previewPositions`). The NAV reads a new adapter only once the ADR 0030 swap (one
timelocked Council operation: remove old + add new) has executed on that chain:

- **Ethereum: executed 2026-11-30** (tx `0x81de23c328ce224ecb41512d9f150bf90cfbe80c55332297262befd193f35760`). Open
  positions only through the new Assistants below.
- **Gnosis: pending.** The NAV still reads the previous StakeWise adapter, so keep using the previous Assistant.

The previous addresses are recorded under `retiredAssistedAdapters` in `deployments/{1,100}.json`.

### Ethereum (1)

| Assistant | Address |
| --- | --- |
| EtherFiWithdrawalQueueAssistant | `0xD2EA372e6c1bA08cE3d20F4Ce69d68f13E1F92c4` |
| NexusMutualStakingPoolsAssistant | `0x35cd6EA4e28001FCA5E718De1D1c70Ac3A79E3DE` |
| OriginARMWithdrawalQueueAssistant | `0xfb700f422Aeea701B721983d515c4D4B7dE1cD5E` |
| StakeWiseV3ExitQueueAssistant | `0xc020E93CA7BFB23E63aDeE13b2bB97ABc78db13d` |

`OriginARMWithdrawalQueueAssistant` is the one exception to plain CREATE: it is CREATE2
(`DeploySalts.ORIGIN_ARM_WITHDRAWAL_QUEUE_ASSISTANT`), so the Roles that delegatecall it can name it before the deploy.

### Gnosis (100)

| Assistant | Address |
| --- | --- |
| StakeWiseV3ExitQueueAssistant | `0xF044b3C75DA32b3D5C6e31a911E420CBC97A546a` |

## Custom price feeds (per chain)

Plain `CREATE`, so unique per chain — each feed's constructor takes chain-specific token and oracle
addresses. Chains not listed have no custom feeds; their assets use direct feeds registered on the NAV.

### Ethereum (1)

| Token | Feed address |
| --- | --- |
| ETHx | `0x1e5c8c1CD602E9aF8E32C8F0Db6df12BFf07ef39` |
| ETHxCrossRate | `0x2471FC16CAdd1DEA6448080a6A0be7F9987a8626` |
| LBTC | `0x676bcb3CA68769B00b1A7FB8e70928De7a6652BA` |
| LBTCCrossRateMarket | `0x04FBB733112300c09125E91cC500FE4033df7842` |
| WBTCCrossRate | `0xEA2a1DAEe93626d2F8f06dCB74F808b77a13513D` |
| WBTCCrossRateRedstone | `0x2B6b43852Cf181e04C620FEB55B602D3b1Da8663` |
| LDO | `0xa215bb87448d69F5389BBD58FE87F47f05CbB880` |
| NXM | `0x5481f435dd6DDE913CA0fBEA4F1B3BdA883DF44c` |
| RWIV | `0x9f754fc5611b20978cD971c0EEeF53bB258972D6` |
| ankrETH | `0xb24353A022BC964601D93B31e7b4AA4ba5411fA6` |
| eETH | `0x9925829882B1b562E5c527c2F519f63B1136E7bd` |
| lsETH | `0xA60F3F3F992062B0d3A4C06169e4998F1A21bB5c` |
| osETH | `0x51Da3d0E890A63C9C960B21d19FcD3F81ea4D75E` |
| rETH | `0x9307dbff0EDca57541D21B2383fb5a778F0FFf21` |
| rETHCrossRate | `0xb0C579815a3888a47dC3346e151e80f893D758D9` |
| rsETH | `0xb5A6993335B046C373a637b4200446613302D9fF` |
| sDAI | `0x4a1e7c2F32Dbb348E197eADBfFe5b82F7597F632` |
| sGHO | `0x6E51baaC4Cd0bd3B0134596Ffe9fAD91eA12458f` |
| sUSDS | `0x49722F676dc72274c78F1F188a5347b84636647D` |
| sUSDe | `0x234B2C5a02860E2fA67b4aAA018794583c04DE4b` |
| stETHCrossRate | `0x3Aec270a31A05F497714a963564b22cC39E007ee` |
| stETHFundamental | `0x73F88DC4aC4D66752430F481778863E9D8D28C1b` |
| spETH | `0x64c77D734Ad06D007536C31B2Ff78f11C6AE9FD1` |
| spUSDC | `0x7F3ceBdeCf9eA0e3ef98e4c47247B0e898cA0e2a` |
| spUSDT | `0x95DbbaC54fD9f24Bc7D470e7af28FE9Cbb518D9f` |
| syrupUSDC | `0x7Bc96E9455426dC88E467bC065eea8Abe99A7bFB` |
| syrupUSDG | `0x61e39bFdB1274b939836177A4F4236F7280D8a88` |
| syrupUSDT | `0x25b10769a991cEdD1DAf522ff36AaFBE2510a827` |
| wARS | `0x11618048a0746967C31d103A52985bF59EDbB6aA` |
| wNXM | `0xb716d5B601F2979201bcb2dDEcF241d836d9E7eb` |
| weETH | `0xA564909D2815ebc6f3449F3F6105cD8B07C29373` |
| wstETH | `0xe2a290E65af7288c2fec0a37078B3F95c135141A` |

### Arbitrum (42161)

| Token | Feed address |
| --- | --- |
| rsETH_L2 | `0x1682f4DC1d22E3E8Ee25F80E1823F433f7518d7b` |
| syrupUSDC_L2 | `0x9675780D906203f7dF6A8e98FC27F11F8c4294a6` |
| weETHCrossRate | `0x2105d9F888Bc05512660050b8f8EF844f15f1e05` |
| weETH_L2 | `0xF9A11fd76d76de5F5b2c85b33b9741bD9177409b` |
| wstETH_L2 | `0x7fff8527DfCB5D4E00cfa81c2af702D15b1c0521` |

### Base (8453)

| Token | Feed address |
| --- | --- |
| cbETH_L2 | `0xaa3E29e95E8e573A6b07640a0EE2b597B21c7774` |
| weETHCrossRate | `0x4BC85b1f615258D0a35F01DDfa44Df5CE8cF8764` |
| weETH_L2 | `0x92bDA9Ff899f2e37832943E72fE2d5Ed9F5Fa7FD` |
| wstETH_L2 | `0x1f6fB1969B79E3A43e63103C39E13457a5340a64` |

### Gnosis (100)

| Token | Feed address |
| --- | --- |
| osGNO | `0xC3b09C9a8B7c7bCe3442c22A834069dF737713Ad` |
| sXDAI | `0xBEF120B82415F113F8997Ff1C17360c678359187` |
| wstETH_L2 | `0x8b9f7493100fbd1D2B70f873cE270c586D49FE45` |

### Arc (5042)

| Token | Feed address |
| --- | --- |
| wARS | `0x3edc5A9B0DB866779aca1710B4F27179E160920E` |
