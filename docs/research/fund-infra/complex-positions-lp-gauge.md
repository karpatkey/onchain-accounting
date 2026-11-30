# Complex positions: Uniswap V3 LP NFT and Curve 3pool + gauge

Slice B of `local://complex-modules-spec.md`, on the FundConfig POC (mainnet fork, block 26,500,000).
Files: `poc/fundconfig/modules/{UniswapV3LpModule,CurvePoolModule,CurveGaugeModule}.sol`,
`test/poc/fundconfig/FundConfigLpGauge.fork.t.sol`. Frozen core unchanged.

## Verdict

| Type | Expressible in current interface | Notes |
|---|---|---|
| Uniswap V3 LP NFT | Yes | Custom condition on `tokenId`; module is its own checker. Pool bound via `extra`. |
| Curve 3pool + gauge | Yes, as two positions | Accounting is single-valued (frozen), so one module per leg. Wallet-LP leg is invisible to NAV (upstream gap). |

## Uniswap V3 LP (`UniswapV3LpModule`, instance = pool)

- Leaves: `approve(token0|token1, NPM)` pinned to NPM; `mint` (11-field tuple, token0/token1/fee EqualTo, recipient EqualToAvatar); `increaseLiquidity` and `decreaseLiquidity` with `tokenId` Custom; `collect` with `tokenId` Custom and recipient EqualToAvatar. Execution options are `None` unless the call needs ETH (earlier drafts granted `Send` on all of them).
- Custom `compValue = abi.encodePacked(module, bytes12(uint96(uint160(pool))))`. Roles passes `extra = bytes12(uint96(uint160(pool)))`, which is only the low 96 bits of the pool. The checker recovers the full pool from `NPM.positions(tokenId)` and `factory.getPool(token0, token1, fee)`, then requires it to equal the bound pool. An undeclared pool, or a Safe-owned NFT from another pool, reverts.
- Gas (`execTransactionWithRole`, Custom check included, via `vm.lastCallGas().gasTotalUsed`, fresh transactions via `forge test --isolate`): increaseLiquidity 287,090; decreaseLiquidity 252,659; collect 223,801. Custom check direct (approximate, includes external call overhead): 48,355 in a fresh transaction, ≈9,650 warm (the earlier default-run figure). `mint` gas is not measured in this slice.
- Tests (all passing): `test_UNI_lifecycleAllowed`, `test_UNI_mintOtherPoolReverts`, `test_UNI_otherOwnerTokenIdReverts`, `test_UNI_safeOwnedUndeclaredPoolReverts`.

(The Custom checker ABI is the 7-argument form, selector `0xb0acb980`, that the deployed mastercopy calls — recorded in `zodiac-roles-v2.md` Q4; the module implements it.)

## Curve 3pool + gauge (`CurvePoolModule`, `CurveGaugeModule`)

- `CurvePoolModule` (instance = pool, `CurvePoolsMeta`): `approve(coin_i, pool)`, `add_liquidity(uint256[N],uint256)`, `remove_liquidity(uint256,uint256[N])`. Unconstrained leaves use empty conditions (allow-function).
- `CurveGaugeModule` (instance = gauge, `CurveGaugesMeta`): `approve(lp, gauge)`, `deposit(uint256)`, `withdraw(uint256)`, and `mint(address)` on the CRV Minter with `Cond.t1(Cond.equalTo(gauge))`.
- Gas (`execTransactionWithRole`, fresh transactions via `forge test --isolate`): add_liquidity 224,875; gauge deposit 524,622 (enter/exit and claim tests); gauge withdraw 392,459; remove_liquidity 225,616; Minter `mint(gauge)` 474,007.
- Tests: `test_CRV_enterExitBothLegsCounted` (NAV stays within 1% of pre-entry while LP is staked and after exit), `test_CRV_claimViaMinter`, `test_CRV_removalGuard`.

### CRV claim: gauge `claim_rewards()` does not exist on this gauge
- The 3pool gauge `0xbFcF63294aD7105dEa65aA58F8AE5BE2D9d0952A` reverts on `claim_rewards()` (921 gas, no subcall). The adapter and tests therefore use the Minter path: `CRV_MINTER.mint(gauge)` (`0xd061D61a4d941c39E5453435B6345Dc261C2fcE0`). It minted CRV to the Safe after a 1-day warp. The leaf sits on a different target, which the frozen `PositionLeaf` shape allows.
- Extra gauge reward tokens are not declared. `reward_tokens(0)` reverts on this legacy gauge, and `CurveGaugesMetaBalanceAdapter` handles that fail-open. Limitation: any non-CRV gauge reward would be unclaimable through this module.

### Wallet-LP gap (upstream, out of scope): NAV still does not see 3pool wallet LP
- `src/balances/MetaBalanceAdapters/curve/CurvePoolLib.sol` `getLpToken` falls through to "pool is the LP token" when `lp_token()` reverts. 3pool's `lp_token()` reverts, so the logic is wrong for classic 3pool.
- `CurvePoolsMetaBalanceAdapter._instancePositions` then returns `[]`. The wallet LP is invisible to NAV — that upstream `src/` gap remains open.
- FundConfig-side removal is no longer exposed to it: `CurvePoolModule.hasHolding` resolves the registry LP token (3Crv) and reads the Safe's balance of it strictly, so `removePosition` reverts while 3Crv is held. 3Crv is not a declared wallet asset (`assets()` returns the pool's coins), so the wallet-asset guard plays no part here, and held 3Crv is still not counted in `fundNav`.
- Options for Main: (a) fix `CurvePoolLib` in a separate upstream PR; (b) switch to a StableSwap-NG pool that exposes `lp_token()`. The spec keeps 3pool, so this is open.

### Single-Accounting limitation
- `Accounting` (frozen) is single-valued. A Curve position is therefore two positions (pool module and gauge module), each with its own coordinate and removal guard. A combined per-product guard is not expressible in the current interface.

## NAV staleness with CRV held (confirmed test artifact: the time warp)

- `fundNav` reported `stale = true` after the CRV claim: `calculateValue([CRV], …)` on NAV proxy `0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214` returns `(0, true)`.
- Cause confirmed by the control run in `test/poc/fundconfig/FundConfigNavGas.fork.t.sol` ([findings-curve-crv.md](findings-curve-crv.md) §2, [nav-read-gas.md](nav-read-gas.md)): with CRV held and no warp, `fundNav` is not stale; after `+1 days` it is, and a USDC-only fund stales identically. The warp ages the 24h-heartbeat feeds past their heartbeat with no new round on the fork — nothing CRV-specific.
- `test_CRV_claimViaMinter` warps `+1 days` (line 444) to accrue CRV; CRV/USD was 636 s old at the fork block. A test that needs a fresh price after warping must mock a new round (`vm.mockCall` on `latestRoundData`) or roll the fork forward instead of warping.

## Test status

- Command: `FOUNDRY_PROFILE=slow forge test --match-path test/poc/fundconfig/FundConfigLpGauge.fork.t.sol -vv`
- Result: 7 passed, 0 failed.
- Gas logs captured in the same run (values above).
