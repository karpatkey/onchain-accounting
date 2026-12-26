# Pending redeploys

Contracts whose code on `main` no longer matches the code at their recorded address, and which therefore have to be redeployed and swapped into the NAV Calculator. Adapters are immutable, so a merged fix changes nothing on chain until this happens.

**This file is the human checklist.** Its machine-enforced counterpart is `script/deploy/preflight/accepted-bytecode-drift.json`: every adapter row below has an entry there, and the daily `Bytecode drift` workflow checks those entries both ways. Until the redeploy, the old address reads STALE and is accepted. After it, the deployment record names the new address, the old entry is no longer audited, and the job fails until the entry is deleted. That failure is the reminder to delete the row here too.

Assistants have no drift entry. Their own code is unchanged; only their `ADAPTER` immutable is stale, and the audit masks immutables, so the assistant rows here are the only record that they must move. Their pointer check (`bytecode_audit.py check_immutable_pointers`) flags a recorded Assistant whose paired adapter is not registered on the NAV: once a successor Assistant is recorded and until the swap executes, it reads `CURRENT_CODE_ORPHAN_POINTER`, which needs a temporary drift entry declaring `"status": "CURRENT_CODE_ORPHAN_POINTER"` for that window (as `100:0xf044…` does). An entry accepts only the status it declares (default `STALE`), and that is the only pointer verdict one can declare: a pointer at an unrecorded adapter or at another assistant's adapter, or an unread `ADAPTER()` or registration, reads `CURRENT_CODE_STALE_POINTER` and fails even at a baselined address.

## Rules

- A PR that changes the code of a deployed contract adds its rows here and its drift entries in the same PR, and re-pins every CREATE2 address a test asserts: `test/nav/Create2FleetWideAddresses.t.sol`, plus any fork test that deploys at a pinned address (for example `YoVaultsMetaBalanceAdapter.fork.t.sol`).
- The audit stops auditing an old adapter address the moment the deployment record names its successor, so delete the old address's drift entry **in the same commit that records the successor** (otherwise it is dangling and the job fails). For an assisted row, add the temporary orphan-pointer entry (`"status": "CURRENT_CODE_ORPHAN_POINTER"`) for the new Assistant in that commit too, and delete it once the swap has executed.
- A retired custom price feed is the exception: `retire_custom_feeds.py` moves it to `retiredCustomPriceFeeds`, which the audit still checks. While the live NAV still lists it the audit reports `RETIRED_BUT_REGISTERED`, which no baseline entry can accept, so **merge the record change that retires it only after the swap has executed**. Delete the old address's drift entry in that same commit: once the address is only a retired feed its drift is exempt, and the audit fails a leftover entry as redundant.
- When a row is done (swapped on the NAV and recorded): update `script/deploy/DEPLOYED_ADDRESSES.md` and delete the row. Delete a wave's section when it is empty.

## Wave 1 — security-report fixes (issue #384)

| Item | Change | Contracts whose code changed |
|---|---|---|
| 1A | Nested gas guards classify against the frame, not the forwarded stipend | `ERC4626RedeemLib` → MorphoVaultsMeta, SymbioticVaultsMeta, YoVaultsMeta, OriginARMsMeta, YieldBasisMarketsMeta, AaveUmbrella. `FluidVaultLib` → FluidVaultsMeta. `AssistedCoordCache` → all four assisted adapters |
| 1B | EtherFi / StakeWise valuation reads no longer swallow their own out-of-gas | EtherFiWithdrawalQueueAssisted, StakeWiseV3ExitQueueAssisted |
| 2 | Lido / Stader pending requests: 0 on a failed live read (was the request-time upper bound), revert on starvation | LidoWithdrawalQueue, StaderWithdrawalQueue |
| 2 (review) | Kelp pending requests: capped at the live conversion of their rsETH (was the request-time upper bound, with no live read at all), 0 on a failed read, revert on starvation, 0 while Kelp's oracle is paused | KelpWithdrawalQueue |
| 2 (review, price) | Wallet rsETH: the feed reports itself stale while Kelp's oracle is paused (its rate is frozen then); the price is kept, per ADR 0029 | `rsETH_CustomPriceFeed` (Ethereum `customPriceFeeds.rsETH`) |
| 3 | Gearbox credit accounts: starved reads revert | GearboxV3CreditAccountsMeta — **not deployed, nothing to do** |
| 4 | Bridge v1: CCIP / Across refuse native (CCIP and Stargate also on the MANAGER `completeBridge` path), CCIP `setRouter` moves the fee allowance and can bridge its own fee token; Across stays closed until fee- and decimals-aware routing lands | CcipBridgeAdapter, AcrossBridgeAdapter, StargateBridgeAdapter — **not deployed, nothing to do** (`BridgeEscrowImplementation` is unchanged) |

"Registered" was read from the live NAV (`getAllAdapters`, `getMetaInstances`) on 2026-12-25. Arc (5042) was not reachable from the triage machine, so its status is the deployment record's.

### Ethereum (1)

| Deployments key | Kind | Live address | Registered | Deploy | Successor address |
|---|---|---|---|---|---|
| `balanceAdapters.MorphoVaultsMeta` | meta, 13 instances | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` | yes | CREATE2, NAV-only | `0x9E0B211cd81f0119E4faA08e345B7fc18fdAFBDc` |
| `balanceAdapters.SymbioticVaultsMeta` | meta, 1 instance | `0x320699dE0693d71C28f5559a68635495AdA0826c` | yes | CREATE2, NAV-only | `0xF736fCE59B83B3aD2f5BD8930e88d71125017CC9` |
| `balanceAdapters.YoVaultsMeta` | meta, 1 instance | `0x64Fb8b1d04b28B0389beEB76E844e2935E25f4b3` | yes | CREATE2, NAV-only | `0x3225007768075497497F858a6634b7533D743536` |
| `balanceAdapters.OriginARMsMeta` | meta, 1 instance | `0xc99CbDdbd5f02CA6f678B730DD3905A04E53A179` | yes | CREATE2, NAV-only | `0x8A1Fbc52FC6E5D0BCc828F8dfb00536A73E36220` |
| `balanceAdapters.YieldBasisMarketsMeta` | meta, 1 instance | `0x8A301651eD393029E75eDC8383A90bF79332c2d3` | yes | CREATE2, NAV-only | `0x9255AD908b0bd1966183EdE1E9e60Be9C6293f1b` |
| `balanceAdapters.FluidVaultsMeta` | meta, 3 instances | `0x161EB6952Ffc4319a05bd8FEBB1B90283F267005` | yes | CREATE2, `(vaultResolver, NAV)` | `0x7c7658E2F43809b9C05FA4FeF483E81B67023a41` |
| `balanceAdapters.AaveUmbrella` | plain | `0x7299757E188000ca576c4197E1Ed1c53A04AC995` | yes | CREATE | assigned at deploy |
| `balanceAdapters.LidoWithdrawalQueue` | plain | `0xD32d7db9c94E0A08ef354D73d618B86b8215A2cF` | yes | CREATE | assigned at deploy |
| `balanceAdapters.StaderWithdrawalQueue` | plain | `0xCB975897AfA295C8fAEB0C33B333C77B95195094` | yes | CREATE | assigned at deploy |
| `balanceAdapters.KelpWithdrawalQueue` | plain | `0x136439b0CA2Ff5e9Ec8dC472222248E3A57CeF43` | yes | CREATE | assigned at deploy |
| `balanceAdapters.EtherFiWithdrawalQueueAssisted` | assisted | `0xd074FAf8D8f2909BE3E6D51c219916065c5d870A` | yes | CREATE | assigned at deploy |
| `balanceAdapters.NexusMutualStakingPoolsAssisted` | assisted | `0x535861D4f3AE8eC84d0aEd11134fF5F992b47F8D` | yes | CREATE | assigned at deploy |
| `balanceAdapters.StakeWiseV3ExitQueueAssisted` | assisted | `0x662F43D46b10D57C5F1970684BD0e35CD3e5DFa7` | yes | CREATE | assigned at deploy |
| `balanceAdapters.OriginARMWithdrawalQueueAssisted` | assisted | `0x87fEECcF22B9CE436E71c3921d6124957abc119F` | yes | CREATE2, `(arm, underlying, NAV, council)` | `0xe715caDE30924b7DA7D0252358E67a2407Ad8f21` |
| `customPriceFeeds.rsETH` | custom price feed (rsETH's only feed) | `0xb5A6993335B046C373a637b4200446613302D9fF` | yes | CREATE (`03`) | assigned at deploy |

Assistants (not registered on the NAV; they pin `ADAPTER` as an immutable, so each moves with its adapter):

| Deployments key | Live address | Deploy | Successor address |
|---|---|---|---|
| `EtherFiWithdrawalQueueAssistant` | `0xD2EA372e6c1bA08cE3d20F4Ce69d68f13E1F92c4` | CREATE | assigned at deploy |
| `NexusMutualStakingPoolsAssistant` | `0x35cd6EA4e28001FCA5E718De1D1c70Ac3A79E3DE` | CREATE | assigned at deploy |
| `StakeWiseV3ExitQueueAssistant` | `0xc020E93CA7BFB23E63aDeE13b2bB97ABc78db13d` | CREATE | assigned at deploy |
| `OriginARMWithdrawalQueueAssistant` | `0xfb700f422Aeea701B721983d515c4D4B7dE1cD5E` | CREATE2, `(adapter)` | `0x0544DA1A7d29F186C9b9755d8Ab9d53b033615e4` |

### Gnosis (100)

| Deployments key | Kind | Live address | Registered | Deploy | Successor address |
|---|---|---|---|---|---|
| `balanceAdapters.StakeWiseV3ExitQueueAssisted` | assisted | `0x6E23b1f1447c95E50e06c0F40C64F3f7ff717Eea` | **no** | CREATE | assigned at deploy |
| `StakeWiseV3ExitQueueAssistant` | assistant | `0xF044b3C75DA32b3D5C6e31a911E420CBC97A546a` | n/a | CREATE | assigned at deploy |

**The ADR 0030 swap has not executed on Gnosis.** The NAV still reads the previous generation, `retiredAssistedAdapters.StakeWiseV3ExitQueueAssisted` = `0xE1e163663961237C0955b665188864f0fD281020`, and the recorded adapter above was never registered. Do not execute the pending swap to `0x6E23…`: if that operation is already scheduled on the NAV timelock, `cancel` it (the Council holds the canceller role; the executor role is open, so anyone could otherwise run it). Then deploy the fixed adapter and Assistant and swap `0xE1e1…` straight to the new one: `0xE1e1…` is what `removeBalanceAdapters` and `seed_assisted.py --old` take, so leave its `retiredAssistedAdapters` key untouched. The temporary drift entry for `100:0xf044b3c75da32b3d5c6e31a911e420cbc97a546a` (the ADR 0030 Assistant) is deleted together with this row.

If the pending ADR 0030 operation executes before the cancel lands, `0x6E23…` becomes the registered adapter and the new batch's `removeBalanceAdapters([0xE1e1…])` reverts (no double count): rebuild the batch, and seed, with `0x6E23…` as old. Either way, seed a second time with `--old 0x6E23… --allow-empty-migration`, so anything the Assistant `0xF044…` filed into that never-registered cache reaches the new one.

### Arbitrum (42161) and Arc (5042)

| Chain | Deployments key | Kind | Live address | Registered | Deploy | Successor address |
|---|---|---|---|---|---|---|
| 42161 | `balanceAdapters.MorphoVaultsMeta` | meta, 2 instances | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` | yes | CREATE2, NAV-only | `0x9E0B211cd81f0119E4faA08e345B7fc18fdAFBDc` |
| 5042 | `balanceAdapters.MorphoVaultsMeta` | meta | `0x72a012B30b240458C3f79fd20E5c2A907d77e54f` | per record | CREATE2, NAV-only | `0x9E0B211cd81f0119E4faA08e345B7fc18fdAFBDc` |

No other chain records any contract this wave changed.

### Procedure per chain

1. **Free the record keys BEFORE deploying.** `04_DeployBalanceAdapters` skips any adapter whose `balanceAdapters.<key>` is recorded, and any Assistant whose top-level `<Name>Assistant` key is recorded, so a run over an unchanged record deploys nothing.
   - First copy the whole record to `deployments/<chainId>.pre-swap.json`: `SwapMetaAdapter.plan()` reads the OLD meta addresses from it.
   - Then blank only this wave's keys. Do not use `snapshot_and_clear_meta.py --apply`: it clears every enabled meta key on the chain, and `04` would then redeploy adapters this wave did not change.
   - Move each outgoing assisted adapter and Assistant to `retiredAssistedAdapters` under a dated key (`<Key>@<swap date>`, the `retiredCustomPriceFeeds.rsETHCrossRate@2026-12-15` convention). The undated keys already hold the ADR 0030 predecessors, and on Gnosis that predecessor is still the registered adapter.
   - Ethereum `customPriceFeeds.rsETH`: free it with `python3 script/deploy/preflight/retire_custom_feeds.py --chain 1 --keys rsETH --reason "<why>" --apply`, not by hand. It moves the live feed to `retiredCustomPriceFeeds.rsETH` and re-keys the predecessor already there (retired 2026-10-28) to a dated key. Keep this record change off `main` until the swap executes (see Rules).
   - `04` also deploys every adapter that is enabled in config but has no record, not only this wave's. On Ethereum today that is `UniswapV3PositionVaultsMeta` (enabled with 4 instances since 077114aa, never deployed). Decide before running `04`: register it in this wave (add `addMetaBalanceAdapter(new, set)` to the swap operation), or disable it in both `contracts-deployment-config/meta-balance-adapters/1.json` (what `04` reads) and `nav-config/meta-balance-adapters/1.json` (what the step 3 post-check reads; it fails on an enabled meta adapter with no record). Otherwise it is deployed, recorded and left unregistered, and the post-check fails on it.
2. **Deploy** with `04` (and, on Ethereum, `03_DeployPriceFeeds`, which deploys only the blanked rsETH feed; constructor arguments unchanged), run with `PERSIST_DEPLOYMENTS=1`. Adapter addresses are written to the record on every run, but the Assistants go through `saveDeployedAddress`, which only logs without the flag; an unflagged run leaves their keys empty, so a rerun deploys duplicate Assistants. CREATE2 adapters must land at the successor address above; the pin test asserts it. For CREATE adapters, record the address the run prints.
3. **Swap on the NAV in one operation by the NAV's `MANAGER`: remove, then add.** The `MANAGER` is the `TimelockController` recorded in `deployments/<chainId>.json` once the ADR 0029 handover has run on that chain. Removing first leaves an under-report window; having both registered at once double-counts.
   - Meta adapters: `SwapMetaAdapter.plan()` pairs OLD (`.pre-swap.json`) with NEW (the record) by config key and emits `removeMetaInstances` + `removeBalanceAdapters([old])` + `addMetaBalanceAdapter(new, set)` per moved adapter, reading each set live from `getMetaInstances(old)`. Unchanged keys are skipped. Do not use `run()`: it broadcasts from the deployer EOA, which holds no NAV role after ADR 0029. The counts above must hold after the swap.
   - From `plan()` to execution, no `addMetaInstances` / `removeMetaInstances` may execute on a wave meta adapter: `plan()` fixes each set when it runs, and `removeBalanceAdapters` silently drops an instance added after that, so the new adapter would start without it. That covers operations scheduled earlier too: the executor role is open, so anyone can run a pending one inside the window. Before `plan()`, have the Council `cancel` every such pending operation, and schedule none until the swap has executed.
   - Plain and assisted adapters: `removeBalanceAdapters([old…])`, then `addBalanceAdapters([new…])`, never split (a split leaves both registered, a double count, or neither). No tool emits these calls: build them for the Council in the Safe Transaction Builder (method form is fine) and stamp the file with `adr0029_batch.py import --chain <id> --in <file> --out <plain part>`. It encodes method-form calls and refuses zero or mis-checksummed addresses, value, DELEGATECALL, another chain and a Safe other than the Council.
   - Ethereum rsETH feed: `script/manage/SwapCustomPriceFeeds.s.sol --sender <TimelockController> --rpc-url <RPC>` writes `addOrModifyPriceFeed(rsETH, new, Custom, 3600)` then `removePriceFeed(rsETH, old)`, reading the old feed live from the NAV. It swaps every asset whose configured Custom feed is not the registered one, so check that its batch holds only the rsETH pair, then stamp it as a third part. On Ethereum this part is **required**: it writes no file at all if the new feed is not in the record yet, and step 1.8 below does not look at price feeds, so a missing part would pass the rehearsal and leave the old, unflagged feed on the NAV.
   - **One operation per chain.** Stamp `plan()`'s batch the same way (`import --in <plan batch> --out <meta part>`; run `plan()` with `OPS_SAFE` unset so the batch is made for the Council), then `adr0029_batch.py assemble --chain <id> --parts <the chain's parts> --out <swap>`. The parts are the ones the chain's tables above call for: Ethereum needs the meta, plain and rsETH feed parts, plus a part carrying `addMetaBalanceAdapter(<UniswapV3PositionVaultsMeta record address>, <its instances in nav-config/meta-balance-adapters/1.json>)` if step 1 registers it this wave (`plan()` skips a key with no old address, so its batch never carries it; build it like the plain part); Arbitrum and Arc only the meta part; Gnosis only the plain part (it has no meta row, and `plan()` reverts `NoMetaAdaptersToSwap` there). Wrap that single file with `script/deploy/preflight/timelock_wrap.py` (Council `scheduleBatch`, then `executeBatch` after the delay), planned as the timelock (`--sender <TimelockController>`). Two operations would leave the NAV half-swapped between their executions, and neither could be checked on its own (below).
   - **Rehearse before the Council signs** (`ADR0029_ROLLOUT.md`, "wrap" steps 2-3): `timelock_wrap.py rehearse --chain <id> --rpc-url <fork> --schedule <file> --execute <file> --post-check 'python3 script/deploy/preflight/verify_step.py 1.8 <id> --rpc-url $ADR0029_FORK_RPC'` (single quotes: the post-check runs under `bash -c` with `ADR0029_FORK_RPC` set). Step 1.8 compares the NAV's whole registered adapter set with the whole record, which already names every successor, so it passes only once the chain's entire adapter swap has executed: that is why the swap must be one operation. It then fails if the batch missed an old address; caught only after execution, that double count lasts at least the timelock delay. It does not check price feeds: on Ethereum, append `&& F=$(cast call --rpc-url $ADR0029_FORK_RPC <NAV> 'getPriceFeeds(address)((address,uint8,uint8,uint256)[])' <rsETH>) && echo "$F" | grep -qi <new rsETH feed> && ! echo "$F" | grep -qi 0xb5A6993335B046C373a637b4200446613302D9fF` to the post-check, inside the same single quotes (`getPriceFeeds` returns `IPrices.PriceFeedConfig[]`: feed, decimals, type, heartbeat).
4. **Assisted only — the ADR 0030 rollout order** (`docs/decisions/0030-assisted-adapters-keeper-submit-and-preview.md`, "Rollout"; `REDEPLOY_RUNBOOK.md` §2.1). Each Assistant feeds only its own immutable adapter, so the order decides what the NAV can miss:
   1. When the swap is scheduled, the Council also sends `grantRole(SUBMITTER_ROLE, keeper)` on each new adapter, as its own Safe transaction (`timelock_wrap.py rehearse` requires the schedule file to hold exactly one): `04` grants no submitter.
   2. Seed the new caches (`seed_assisted.py --chain <id> --member etherfi|nexus|stakewise --old <live> --new <successor> --out <file>`; the keeper sends each `submitForBatch` chunk) and re-seed right before the timelock delay ends. Origin ARM has no seeder: its owners, or the keeper via `submitFor`, submit request ids directly. The old Assistants keep feeding the old, still-registered adapters meanwhile.
   3. After the swap executes, re-seed at once: that carries over whatever the old Assistants filed during the delay.
   4. Only then move the Safes' Roles allow-list to the new Assistants, and seed once more for anything filed in between.
5. **Records and checks.** Drift entries change with the record, per the Rules above. After the swap:
   - Prove the swap itself, which the drift job cannot see once the record has moved (it stops auditing the old address the moment the record names the successor): `python3 script/deploy/preflight/verify_step.py 1.8 <chainId>` (the NAV's registered set equals the record) and, per meta pair, `OLD_ADAPTER=… NEW_ADAPTER=… EXPECTED_INSTANCES=<n> forge script script/manage/SwapMetaAdapter.s.sol --sig 'verify()' --rpc-url <that chain's RPC>` (instances carried, none left on the old address). Take `<n>` from `getMetaInstances(old)` read right before execution, not from the table above (Arc's is unread). Always pass `--rpc-url`: the NAV and both Morpho addresses are the same on 1, 42161 and 5042, so a default `ETH_RPC_URL` would verify another chain's swap.
   - Update `DEPLOYED_ADDRESSES.md`, delete the temporary orphan-pointer entries and this wave's rows, verify the new contracts on the explorers, then after a clean build run `python3 script/deploy/preflight/bytecode_audit.py <chainId> --baseline script/deploy/preflight/accepted-bytecode-drift.json --require-current`. Without `--require-current` a STALE result does not fail.
