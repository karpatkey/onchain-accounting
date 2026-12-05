#!/usr/bin/env bash
# Read-only reproduction of the kpkShares on-chain-NAV measurements (FundConfig-style read).
# Only eth_call / eth_estimateGas / eth_getStorage-type reads via cast. Nothing is sent or written.
# Requires: foundry `cast`, python3, ALCHEMY_API_KEY in ~/karpatkey/code/onchain-accounting/.env (archive access).
# PRINT_CALLDATA=1 additionally dumps the full Multicall3 calldata.
set -uo pipefail
set -a; . ~/karpatkey/code/onchain-accounting/.env; set +a
: "${ALCHEMY_API_KEY:?ALCHEMY_API_KEY not set}"
export ETH_RPC_URL="https://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
redact() { sed -E "s#${ALCHEMY_API_KEY}#[REDACTED]#g"; }

B=26548683; BH=$(cast to-hex $B)
NAV=0x54EaD2A1dB7456cA917675Ea8908ec8A997c6214          # NAVCalculator proxy
MC=0xcA11bde05977b3631167028862bE2a173976CA11           # Multicall3
Z=0x0000000000000000000000000000000000000000
WETH=0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2
USDC=0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48
USDT=0xdAC17F958D2ee523a2206206994597C13D831ec7
USDS=0xdC035D45d973E3EC169d2276DDab16f1e407384F
SUSDS=0xa3931d71877C0E7a3148CB7Eb4463524FEc27fbD
WUSDC=0x4045FcF533C84578e754be939821d26A087FC7C9        # "USD Coin (wrapped)" Merkl reward token
ETH_SAFE=0x99b9F5F24205Cb88E33b1CC72008f644Fc23768b; ETH_SHARES=0xED01a1Fe4e020Ca901F43E17B6203A7e0cEa818C
USD_SAFE=0x38F6a1B46144fAEe6a6D9F79D8dE264C18e23848; USD_SHARES=0x6D1a4C0878aD24793b1655ae1f78Cfa4522Ba765
A_WALLET=0x4Bc39Dce61245F5A63189d1FA03E6D76646f1EE6
A_AAVE=0xa1b3c695A768A6Ce571fF699F463224CB32260C1       # AaveV3InstancesMeta
A_MORPHO=0x72a012B30b240458C3f79fd20E5c2A907d77e54f     # MorphoVaultsMeta
A_COMP=0xDf85833a69B74e86e38160405a12bA7356AcdCdf       # Compound V3 meta
A_MERKL=0xFf2D5A8bf801191eD1292E6DD6792F5D03c5aFBF      # Merkl attested
AAVE_DP=0x7b4eb56e7cd4b454ba8ff71e4518426369a138a3      # Aave V3 Core data provider (instance coordinate)

# eth_estimateGas pinned at block B: est <to> <calldata> -> decimal gas
est() { local r; r=$(cast rpc eth_estimateGas "{\"to\":\"$1\",\"data\":\"$2\"}" "$BH" 2>&1 | tr -d '"'); [[ "$r" == 0x* ]] && cast to-dec "$r" || echo "ERR:${r:0:200}"; }
b32() { echo "0x000000000000000000000000${1:2}"; }

main() {
echo "# pinned block $B"

# ---------------------------------------------------------------------------------------------
# (1) USD Alpha: adapter-level slice, getAccountNavForAdapters(safe, USDC, [Wallet,Aave,MorphoVaults,Compound,Merkl])
# ---------------------------------------------------------------------------------------------
d=$(cast calldata 'getAccountNavForAdapters(address,address,address[])' $USD_SAFE $USDC "[$A_WALLET,$A_AAVE,$A_MORPHO,$A_COMP,$A_MERKL]")
echo "(1) USD Alpha getAccountNavForAdapters 5-adapter slice estimateGas (expect 9206286): $(est $NAV $d)"

# ---------------------------------------------------------------------------------------------
# (2) Multicall3 emulation of FundConfig.fundNav's read path (declared positions only).
#     Per declared position: adapter.getAdapterPositionsForInstances(safe,[coord],assetFilter)
#     Per priced leg / held wallet token: NAV.getPriceFeedCount + NAV.calculateValue + NAV.latestPrice
#     Leg amounts are the on-chain amounts at block B (they only feed calculateValue).
# ---------------------------------------------------------------------------------------------
CALLS=""; SAFE=""
add()   { CALLS="${CALLS:+$CALLS,}($1,false,$2)"; }
bal()   { add $1 $(cast calldata 'balanceOf(address)' $SAFE); }
price() { add $NAV $(cast calldata 'getPriceFeedCount(address)' $1)
          add $NAV $(cast calldata 'calculateValue(address[],uint256[],address)' "[$1]" "[$2]" $3)
          add $NAV $(cast calldata 'latestPrice(address)' $1); }
inst()  { add $1 $(cast calldata 'getAdapterPositionsForInstances(address,bytes32[],address)' $SAFE "[$(b32 $2)]" $3); }
run()   { local d n; d=$(cast calldata 'aggregate3((address,bool,bytes)[])' "[$CALLS]"); n=$(echo "$CALLS" | tr -cd '(' | wc -c | tr -d ' ')
          echo "$1: $(est $MC $d)   [subcalls=$n calldataBytes=$(( (${#d}-2)/2 )) keccak=$(cast keccak $d)]"
          if [ "${PRINT_CALLDATA:-0}" = "1" ]; then echo "    to=$MC data=$d"; fi; }

# ETH Alpha: wallet WETH + Aave V3 Core WETH supply  (8 subcalls)
SAFE=$ETH_SAFE; CALLS=""
bal $WETH; price $WETH 1763062759118282124 $WETH
inst $A_AAVE $AAVE_DP $WETH; price $WETH 339631216143542903265 $WETH
run "(2a) ETH Alpha declared-positions emulation estimateGas (expect 1354432)"

# USD Alpha: 4 wallet tokens, 2 Aave reserves, 5 Morpho vaults (1 empty), 1 Compound comet, Merkl rewards  (46 subcalls)
SAFE=$USD_SAFE; CALLS=""
bal $USDC; bal $USDT; bal $USDS; price $USDS 1050960918759 $USDC; bal $SUSDS
inst $A_AAVE $AAVE_DP $USDC; price $USDC 50010445112 $USDC
inst $A_AAVE $AAVE_DP $USDT; price $USDT 27735719622 $USDC
inst $A_MORPHO 0x4Ef53d2cAa51C447fdFEEedee8F07FD1962C9ee6 $Z; price $USDC 50036480309 $USDC      # KPK USDC Prime
inst $A_MORPHO 0xD5cCe260E7a755DDf0Fb9cdF06443d593AaeaA13 $Z; price $USDC 1002532116499 $USDC    # KPK USDC Yield
inst $A_MORPHO 0x7a72bcd2c3f7f7e4d6679170a0625bab15d7dda1 $Z; price $USDC 1121306373435 $USDC    # KPK USDC Yield RWA
inst $A_MORPHO 0x355a1c6a3f1946d4dbd7ce932492925ab9f261a7 $Z; price $USDC 740944329552 $USDC     # yoEcoVault
inst $A_MORPHO 0x870F0BF29A25A40E7CC087cD5C53e70C11F2C8A8 $Z                                     # KPK USDT Prime (declared, empty)
inst $A_COMP   0x207158a267cbd2598bb3d611d8cbdee2709f2f8c $Z; price $USDC 507255971542 $USDC     # ciUSDCv3
run "(2b) USD Alpha declared-positions emulation, material positions only (expect 3269526)"
add $A_MERKL $(cast calldata 'getAdapterPositions(address,address)' $SAFE $Z)
price $USDC 2302703708 $USDC; price $WUSDC 14963956 $USDC; price $WUSDC 2563365 $USDC
run "(2c) USD Alpha declared-positions emulation incl. Merkl rewards (expect 3606994)"

# ---------------------------------------------------------------------------------------------
# (3) 24 settlements since the NAV proxy got code (block 25,783,772): settled price at block b
#     vs mainnet getAccountNav(safe, asset)/totalSupply at block b-1. Blocks are the settlement txs
#     (SubscriptionApproval / RedemptionApproval logs of each shares contract). Needs archive state,
#     so these reads are pinned per settlement, not at block B.
# ---------------------------------------------------------------------------------------------
navval() { # navval <safe> <quote> <block> -> NAV.value (first return word), eth_call with 60M gas
  local d o; d=$(cast calldata 'getAccountNav(address,address)' $1 $2)
  o=$(cast rpc eth_call "{\"to\":\"$NAV\",\"gas\":\"0x3938700\",\"data\":\"$d\"}" "$(cast to-hex $3)" 2>&1 | tr -d '"')
  [[ "$o" == 0x* ]] && cast to-dec "0x${o:66:64}" || echo "ERR"; }
last()  { cast call $1 'getLastSettledPrice(address)(uint256)' $2 --block $3 | awk '{print $1}'; }
row()   { # row <fund> <block> <assetName> <settled> <prevSettled> <totalSupply> <nav> <assetDecimals>
  python3 -c '
import sys
f,b,a,s,s0,ts,nv,dec=sys.argv[1:]
if nv=="ERR": print(f"{f}|{b}|{a}|{s}|{s0}|ERR||"); sys.exit()
s,s0,ts,nv,dec=int(s),int(s0),int(ts),int(nv),int(dec)
oc=nv*10**(18-dec)*10**8//ts
mv=f"{(s-s0)/s0*1e4:+.2f}" if s0 else "n/a"
print(f"{f}|{b}|{a}|{s}|{s0}|{oc}|{s-oc:+d}|{(s-oc)/oc*1e4:+.5f}|{mv}")' "$@"; }

echo "(3) fund|block|asset|settledPrice(b)|prevSettled(b-1)|NAV/supply(b-1)|diff_units_1e8|dev_bps|move_vs_prev_bps"
for b in 26200649 26227612 26343371; do p=$((b-1))
  row ETH $b WETH "$(last $ETH_SHARES $WETH $b)" "$(last $ETH_SHARES $WETH $p)" \
      "$(cast call $ETH_SHARES 'totalSupply()(uint256)' --block $p | awk '{print $1}')" "$(navval $ETH_SAFE $WETH $p)" 18
done
for b in 25890156 25926119 25926257 25926283 25936432 25949099 25951175 25980538 25982869 25983273 26001063 \
         26003457 26391395 26451561 26458029 26458038 26499783 26500308 26501434 26508148 26529675; do p=$((b-1))
  c1=$(last $USD_SHARES $USDC $b); c0=$(last $USD_SHARES $USDC $p); t1=$(last $USD_SHARES $USDT $b); t0=$(last $USD_SHARES $USDT $p)
  if [ "$t1" != "$t0" ]; then A=$USDT; an=USDT; s=$t1; s0=$t0; else A=$USDC; an=USDC; s=$c1; s0=$c0; fi   # asset whose price this tx set
  row USD $b $an "$s" "$s0" "$(cast call $USD_SHARES 'totalSupply()(uint256)' --block $p | awk '{print $1}')" "$(navval $USD_SAFE $A $p)" 6
done
}
main 2>&1 | redact
