#!/usr/bin/env bash
# Deploys v3-DEX: positions as swaps in Uniswap v4 pools on Unichain Sepolia, decided on Lasna from the verdicts and
# prices on Base Sepolia. Two phases, so no lREACT is spent before the bridge can drive the loop:
#   script/deploy-v3dex.sh pools   test tokens, the mirror, one v4 pool per symbol at Binance's price, liquidity
#   script/deploy-v3dex.sh loop    TallyReactive on Lasna (paused) and DexVault on Unichain, markets, stock, wiring
# Unpause with setPaused(false) once the bridge runs v3-DEX.
#   script/deploy-v3dex.sh poolloop  PoolReactive on Lasna and a DexVault on the same pools: closes come from the
#                                    pools' own swaps, so no relay sits between the market and a close
#                                    (writes deployments/v4pool.json)
set -euo pipefail
cd "$(dirname "$0")/.."
source script/common.sh

DEST=unichain_sepolia
POOL_MANAGER=0x00B036B58a818B1BC34d502D3fE730Db729e62AC # Uniswap v4, Unichain Sepolia
FEE=500 SPACING=10 FULL=887270                         # 0.05% pools, full range
SYMBOLS=(BTCUSDT ETHUSDT SOLUSDT)
OUT=deployments/v3dex.json
load_key

symbol32() { cast --format-bytes32-string "$1"; }
field() { python3 -c "import json,sys;print(json.load(open('$OUT'))$1)"; }

# sqrtPriceX96 and full-range liquidity (about 1 billion tUSD deep) for a Binance price, as DexMath computes them
pool_numbers() { # symbol base quote -> "currency0 currency1 sqrtPriceX96 liquidity price8"
  python3 - "$@" <<'PY'
import json, math, sys, urllib.request
symbol, base, quote = sys.argv[1:4]
url = f"https://data-api.binance.vision/api/v3/ticker/price?symbol={symbol}"
price8 = round(float(json.load(urllib.request.urlopen(url, timeout=20))["price"]) * 1e8)
base_is_0 = int(base, 16) < int(quote, 16)
ratio = ((price8 << 96) // 10**8) << 96 if base_is_0 else ((10**8 << 96) // price8) << 96
sqrt_p = math.isqrt(ratio)
liquidity = int(10**17 / math.sqrt(price8 / 1e8))
c0, c1 = (base, quote) if base_is_0 else (quote, base)
print(c0, c1, sqrt_p, liquidity, price8)
PY
}

pools() {
  local usd btc eth sol mirror
  usd=$(deploy "$DEST" src/dex/TestToken.sol:TestToken 0 "Test USD" tUSD)
  btc=$(deploy "$DEST" src/dex/TestToken.sol:TestToken 0 "Test Bitcoin" tBTC)
  eth=$(deploy "$DEST" src/dex/TestToken.sol:TestToken 0 "Test Ether" tETH)
  sol=$(deploy "$DEST" src/dex/TestToken.sol:TestToken 0 "Test Solana" tSOL)
  mirror=$(deploy "$DEST" src/dex/PoolMirror.sol:PoolMirror 0 "$POOL_MANAGER")
  echo "tokens tUSD $usd tBTC $btc tETH $eth tSOL $sol; mirror $mirror"
  local bases=("$btc" "$eth" "$sol") markets=""
  send "$DEST" "$usd" "mint(address,uint256)" "$mirror" 100000000000000000000 # 1e12 tUSD for liquidity and arbitrage
  for i in 0 1 2; do
    read -r c0 c1 sqrt_p liq price8 <<<"$(pool_numbers "${SYMBOLS[$i]}" "${bases[$i]}" "$usd")"
    local key="($c0,$c1,$FEE,$SPACING,0x0000000000000000000000000000000000000000)"
    send "$DEST" "${bases[$i]}" "mint(address,uint256)" "$mirror" 100000000000000000000
    send "$DEST" "$POOL_MANAGER" "initialize((address,address,uint24,int24,address),uint160)" "$key" "$sqrt_p"
    # `--` so the negative tick is not read as a flag
    cast send --rpc-url "$DEST" --private-key "$ETH_PRIVATE_KEY" -- "$mirror" \
      "seed((address,address,uint24,int24,address),int24,int24,int256)" "$key" "-$FULL" "$FULL" "$liq" >/dev/null
    echo "pool ${SYMBOLS[$i]} at $price8 (8 decimals), liquidity $liq"
    markets+="${markets:+, }\"${SYMBOLS[$i]}\": {\"base\": \"${bases[$i]}\", \"currency0\": \"$c0\", \"currency1\": \"$c1\", \"initial_price8\": $price8}"
  done
  cat > "$OUT" <<EOF
{"version": "3-dex", "origin": "base_sepolia", "dest": "$DEST", "dest_chain_id": 1301, "pool_manager": "$POOL_MANAGER",
 "fee": $FEE, "tick_spacing": $SPACING, "quote": "$usd", "mirror": "$mirror", "markets": {$markets},
 "pools_deployed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"}
EOF
  echo "wrote $OUT"
}

loop() {
  local ORIGIN=base_sepolia REACTIVE_FUND="${REACTIVE_FUND:-0.3ether}" VAULT_FUND="${VAULT_FUND:-0.004ether}"
  net_info "$ORIGIN"; local origin_id=$CHAIN_ID
  net_info "$DEST"; local dest_id=$CHAIN_ID dest_proxy=$PROXY
  local board feed usd reactive vault
  board=$(python3 -c "import json;print(json.load(open('deployments/$ORIGIN.json'))['board'])")
  feed=$(python3 -c "import json;print(json.load(open('deployments/$ORIGIN.json'))['feed'])")
  usd=$(field "['quote']")
  reactive=$(deploy lasna src/TallyReactive.sol:TallyReactive "$REACTIVE_FUND" "$origin_id" "$dest_id" "$board" "$feed")
  send lasna "$reactive" "setPaused(bool)" true # no opens until the bridge runs v3-DEX
  vault=$(deploy "$DEST" src/DexVault.sol:DexVault "$VAULT_FUND" "$dest_proxy" "$reactive" "$POOL_MANAGER" "$usd" 100)
  echo "TallyReactive lasna $reactive (paused); DexVault $DEST $vault"
  for s in "${SYMBOLS[@]}"; do
    local base c0 c1
    base=$(field "['markets']['$s']['base']"); c0=$(field "['markets']['$s']['currency0']"); c1=$(field "['markets']['$s']['currency1']")
    send "$DEST" "$vault" "setMarket(bytes32,(address,address,uint24,int24,address))" "$(symbol32 "$s")" \
      "($c0,$c1,$FEE,$SPACING,0x0000000000000000000000000000000000000000)"
    send "$DEST" "$base" "mint(address,uint256)" "$vault" 100000000000000 # 1,000,000 of the asset, for shorts
  done
  send "$DEST" "$usd" "mint(address,uint256)" "$vault" 10000000000000000 # 100,000,000 tUSD, for longs and buybacks
  send lasna "$reactive" "setVault(address)" "$vault"
  python3 - "$OUT" "$reactive" "$vault" "$dest_proxy" "$board" "$feed" <<'PY'
import json, sys, datetime
path, reactive, vault, proxy, board, feed = sys.argv[1:]
d = json.load(open(path))
d.update(reactive=reactive, vault=vault, callback_proxy=proxy, board=board, feed=feed,
         loop_deployed_at=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
json.dump(d, open(path, "w"), indent=1)
PY
  echo "vault wired, markets set; wrote $OUT"
}

poolloop() {
  local ORIGIN=base_sepolia REACTIVE_FUND="${REACTIVE_FUND:-1ether}" VAULT_FUND="${VAULT_FUND:-0.004ether}"
  local out4=deployments/v4pool.json
  net_info "$ORIGIN"; local origin_id=$CHAIN_ID
  net_info "$DEST"; local dest_id=$CHAIN_ID dest_proxy=$PROXY
  local board usd reactive vault
  board=$(python3 -c "import json;print(json.load(open('deployments/$ORIGIN.json'))['board'])")
  usd=$(field "['quote']")
  reactive=$(deploy lasna src/PoolReactive.sol:PoolReactive "$REACTIVE_FUND" "$origin_id" "$dest_id" "$board" \
    "$POOL_MANAGER" "$usd")
  vault=$(deploy "$DEST" src/DexVault.sol:DexVault "$VAULT_FUND" "$dest_proxy" "$reactive" "$POOL_MANAGER" "$usd" 100)
  echo "PoolReactive lasna $reactive; DexVault $DEST $vault"
  for s in "${SYMBOLS[@]}"; do
    local base key
    base=$(field "['markets']['$s']['base']")
    key="($(field "['markets']['$s']['currency0']"),$(field "['markets']['$s']['currency1']"),$FEE,$SPACING,0x0000000000000000000000000000000000000000)"
    send lasna "$reactive" "addMarket(bytes32,(address,address,uint24,int24,address))" "$(symbol32 "$s")" "$key"
    send "$DEST" "$vault" "setMarket(bytes32,(address,address,uint24,int24,address))" "$(symbol32 "$s")" "$key"
    send "$DEST" "$base" "mint(address,uint256)" "$vault" 100000000000000 # 1,000,000 of the asset, for shorts and tryouts
  done
  send "$DEST" "$usd" "mint(address,uint256)" "$vault" 10000000000000000 # 100,000,000 tUSD, for longs and buybacks
  send lasna "$reactive" "setVault(address)" "$vault"
  python3 - "$OUT" "$out4" "$reactive" "$vault" "$dest_proxy" "$board" "$POOL_MANAGER" <<'PY'
import json, sys, datetime
src, path, reactive, vault, proxy, board, pm = sys.argv[1:]
d = json.load(open(src))
out = {k: d[k] for k in ("origin", "dest", "dest_chain_id", "fee", "tick_spacing", "quote", "mirror", "markets")}
out["version"] = "v4-pool"
out.update(reactive=reactive, vault=vault, callback_proxy=proxy, board=board, pool_manager=pm,
           deployed_at=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
json.dump(out, open(path, "w"), indent=1)
PY
  echo "pool loop wired; wrote $out4"
}

case "${1:-}" in
  pools) pools ;;
  loop) loop ;;
  poolloop) poolloop ;;
  *) echo "usage: $0 pools|loop|poolloop" >&2; exit 2 ;;
esac
