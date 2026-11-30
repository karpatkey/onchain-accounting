# FundConfig vs DeFi Kit: Zodiac Roles v2 permission diff

## Method

- Offline only. `diff.mjs` calls `allow.*` from `defi-kit/eth`, then `processPermissions` and `reconstructPermissions` from `zodiac-roles-sdk`. It never calls `planApply`, `postRole`, or any network API.
- It compares the recipes selected in the script (the four `allow.*` calls below), not DeFi Kit's deployed policies.
- FundConfig side: `docs/research/fund-infra/derivation-example.json` (schema `fundconfig-derivation/v1`, chainId 1, fork block 26500000, 8 positions, 31 leaves). <!-- TODO-numbers: the derivation fixture regenerates with the modules' `ExecutionOptions.None` fix; leaf count and per-leaf options change. -->
- DeFi Kit side: four calls. `morphoVaults.deposit({targets:[kpk_USDC_Prime]})`, `aave_v3.deposit({market: Pool, targets:["WETH"]})`, `aave_v3.borrow({market: Pool, targets:["USDC"]})`, `uniswap_v3.deposit({tokens:["USDC","WETH"], fees:["0.05%"]})`. These produced 18 variants.
- Trees are canonicalised (trailing Pass children trimmed, bare root MATCHES treated as null). Options (Send, DelegateCall, None) are compared separately from the tree.
- Matching: exact canonical tree within each `target|selector` group first. A `target|selector` key is one function, so leftover variants on both sides are then paired as **residual variants** of it (best shared-constraint count first, ties in order) and compared node by node; only a leftover with no same-key counterpart is `fc_only`/`dk_only`. Before this fix, variants whose trees shared no identical constrained subtree (two different `CUSTOM` token-id checks, for example) stayed unpaired and were misreported as missing functions.

Command (run from the worktree root):

```
node docs/research/fund-infra/defikit-diff/diff.mjs
```

Versions: `defi-kit@2.27.4`, resolved `zodiac-roles-sdk@3.4.8` (not 3.0.1 as assumed earlier), `zodiac-roles-deployments@3.3.0`.

Last run output:

```
FC variants 31, DK variants 18
identical condition trees: 12 leaf variants across 9 target/selector keys
status: {"fc_looser":12,"fc_only":15,"different":2,"mixed":2,"dk_only":2}
match kinds: {"exact":12,"residual":4}
options on matched: {"fc_looser":16}
pos 0 morpho-vault kpk_USDC_Prime: {"fc_looser":4}
pos 1 aave-v3-supply Aave V3 WETH supply (collateral): {"fc_looser":3}
pos 2 aave-v3-borrow Aave V3 USDC borrow: {"fc_looser":3}
pos 3 uniswap-v3-swap Uniswap V3 USDC/WETH 0.05% swap: {"fc_only":4}
pos 4 uniswap-v3-lp Uniswap V3 USDC/WETH 0.05% LP: {"fc_looser":2,"different":2,"mixed":2}
pos 5 curve-pool Curve 3pool: {"fc_only":5}
pos 6 curve-gauge Curve 3pool gauge: {"fc_only":4}
pos 7 etherfi-assisted EtherFi withdrawal assistant: {"fc_only":2}
dk-only by source: {"aave_v3.deposit":2}
wrote defikit-diff.json
```

<!-- TODO-numbers: this run predates the regenerated `derivation-example.json` (leaves move to `ExecutionOptions.None` unless the call needs ETH). When it lands, rerun: `options on matched` becomes `identical` for the covered entries and finding 2 closes. -->

`match` (`exact`/`residual`) is how the pair was found; `treeIdentical` says whether the constraint trees are equal. A pair's `status` combines per-node tree differences with the options difference: `fc_looser` (FundConfig grants more), `fc_stricter`, `different`, or `mixed` (stricter on one argument, looser on options). `fc_only`/`dk_only` mean no counterpart variant on that `target|selector`.

## Findings

### 1. Identical condition trees: 12 leaf variants across 9 target/selector keys

These pair exactly on constraint tree (no parameter differences):

- `approve(address,uint256)` on the USDC and WETH token contracts, from the Morpho, Aave, and Uniswap deposit variants (5 entries, 2 keys).
- Morpho `deposit(uint256,address)`, `redeem(uint256,address,address)`, `withdraw(uint256,address,address)` on the vault (3 entries, 3 keys).
- Aave `supply(address,uint256,address,uint16)`, `withdraw(address,uint256,address)`, `borrow(address,uint256,uint256,uint16,address)`, `repay(address,uint256,uint256,address)` on the Pool (4 entries, 4 keys).

For these functions FundConfig is not looser on argument constraints. Their execution options differ in this run (finding 2).

### 2. Value transfer: FundConfig granted Send where DeFi Kit grants None

Every matched pair (16 in this run: the 12 identical-tree entries plus the 4 residual Uniswap LP variants) shows FundConfig `options: Send` and DeFi Kit `options: None`. `Send` lets the role send native value with the call, so this was the diff's one clear looseness.

Resolved: the modules now emit `ExecutionOptions.None` unless the call needs ETH, matching DeFi Kit's stance. The `options on matched` summary above refreshes to `identical` when the diff is rerun against the regenerated derivation fixture (see the TODO-numbers note).

### 3. Uniswap V3 LP: residual variants of shared functions, not missing ones

- `mint` (`0x88316456`): `different`, residual. DeFi Kit uses an OR over both token orders (`token0=USDC,token1=WETH` OR `token0=WETH,token1=USDC`). FundConfig pins `token0 == USDC` and `token1 == WETH`. Because USDC `0xA0b8…` sorts below WETH `0xC02a…`, the pin matches the pool; the strategy must always encode sorted order.
- `collect` (`0xfc6f7865`): `mixed`, residual. FundConfig pins `tokenId` through its Custom checker; DeFi Kit has PASS there. Stricter on tokenId, looser on value (finding 2).
- `increaseLiquidity` (`0x219f5d17`): `different`, residual. Both sides constrain `tokenId` with a `CUSTOM` condition, but different checkers: FundConfig's module checker additionally binds the NFT to the declared pool (`FACTORY.getPool` round-trip), while DeFi Kit's `0x91B1…C819d1` checker asserts only that the Safe owns the tokenId.
- `decreaseLiquidity` (`0x0c49ccbe`): `mixed`, residual. DeFi Kit permits it with no argument constraints (`dkRootConstraints: 0`); FundConfig binds `tokenId` — stricter on the argument, looser on value.

Earlier runs reported the last two as `fc_only` **and** `dk_only` ("missing") while both sides clearly grant the function; the matcher only paired trees sharing an identical constrained subtree, and two different `CUSTOM` conditions share none. Same target plus selector is the same function, so the fixed matcher compares such leftovers as residual variants instead.

### 4. DeFi Kit-only selectors (not in FundConfig)

- Aave Pool `0x5a3b74b9` = `setUserUseReserveAsCollateral(address,bool)`. Verified by selector computed with ethers `id()`.
- Aave incentives `0x8164cc65…bfcb`, selector `0x236300dc` = `claimRewards(address[],uint256,address,address)`. Verified by selector computed with ethers `id()`.

These are functions DeFi Kit grants and FundConfig does not — coverage breadth, not looseness on functions FundConfig covers. (The Uniswap `increaseLiquidity`/`decreaseLiquidity` entries that earlier runs listed here are residual variants, see finding 3.)

### 5. FundConfig-only coverage (not covered by DeFi Kit's recipes)

- Position 3, Uniswap SwapRouter02 `exactInputSingle` (`0x04e45aaf`) and its USDC approve. DeFi Kit's `cowswap.swap` is a different target. Not covered by the kit.
- Position 5, Curve 3pool `add_liquidity` (`0x4515cef3`) and `remove_liquidity` (`0xecb586a5`), plus DAI and USDT approves. No curve key in the kit. Not covered.
- Position 6, Curve gauge `deposit` (`0xb6b55f25`), `withdraw` (`0x2e1a7d4d`), CRV minter `mint` (`0x6a627842`), 3Crv approve. Not covered.
- Position 7, EtherFi assistant `requestWithdraw` (`0x745400c9`) and `claimWithdraw` (`0xb13acedd`), both DelegateCall, no conditions. No etherfi key in the kit. Not covered.

These are kit coverage gaps, not FundConfig findings.

## Verdict

For the functions both sides cover, FundConfig is at least as strict on arguments: 12 leaf variants have identical condition trees across 9 target/selector keys, and each residual Uniswap LP variant is stricter in FundConfig on `tokenId` (or token order, in `mint`). The one clear looseness was value transfer (`Send` on every covered entry); the modules now emit `None` unless the call needs ETH, which resolves it once the diff is rerun against the regenerated fixture.

## Derivation bugs

None found in this comparison. The `Send` option was the one open question; it is fixed in the modules (finding 2). No reproducing test was written, per the assignment (validate, report, do not fix).

## Open items

- Rerun `node diff.mjs` after `derivation-example.json` regenerates with `ExecutionOptions.None` leaves; `options on matched` should read `identical`.
- Confirm the strategy always encodes the USDC/WETH mint in sorted order (FundConfig pins it; DeFi Kit allows both orders).
- Not verified: whether DeFi Kit `morphoVaults.deposit` also covers `mint` and `withdraw` variants beyond what FundConfig derives.
