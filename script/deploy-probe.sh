#!/usr/bin/env bash
# Deploys the latency probe: LoopOrigin and LoopReceiver on the origin/destination chain, LoopReactive on Lasna.
#   script/deploy-probe.sh                 Ethereum Sepolia -> Lasna -> Ethereum Sepolia
#   NET=base_sepolia script/deploy-probe.sh
# Writes public addresses only to deployments/probe-<chain>.json. The key never leaves the key file.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"

NET="${NET:-sepolia}"
case "$NET" in
  sepolia)          CHAIN_ID=11155111; PROXY=0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4 ;;
  base_sepolia)     CHAIN_ID=84532;    PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585 ;;
  unichain_sepolia) CHAIN_ID=1301;     PROXY=0x775c9B990ADe401060B78D0e98684eEf8d2466C1 ;;
  *) echo "unknown NET $NET" >&2; exit 1 ;;
esac
REACTIVE_FUND="${REACTIVE_FUND:-0.5ether}"   # lREACT the reactive contract spends on react()
RECEIVER_FUND="${RECEIVER_FUND:-0.005ether}" # destination-chain ETH the receiver spends on callbacks

KEY_FILE="${KEY_FILE:-$HOME/.config/tally-reactive/deployer.json}"
PK="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]))['data'];d=d[0] if isinstance(d,list) else d;print(d['private_key'])" "$KEY_FILE")"
export ETH_PRIVATE_KEY="$PK"; unset PK

deploy() { # rpc contract value [args...]; prints the address, or forge's output (never the key) and fails
  local rpc="$1" contract="$2" value="$3" out addr; shift 3
  out=$(forge create --broadcast --rpc-url "$rpc" --private-key "$ETH_PRIVATE_KEY" --value "$value" "$contract" \
    ${1:+--constructor-args "$@"} 2>&1) || true
  addr=$(awk '/Deployed to:/ {print $3}' <<<"$out")
  if [ -z "$addr" ]; then
    echo "deploy of $contract on $rpc failed:" >&2
    grep -vi "private" <<<"$out" | tail -8 >&2
    return 1
  fi
  echo "$addr"
}

if [ -n "${ORIGIN:-}" ]; then origin="$ORIGIN"; else origin=$(deploy "$NET" src/probe/LoopOrigin.sol:LoopOrigin 0); fi
echo "LoopOrigin    $NET  $origin"
reactive=$(deploy lasna src/probe/LoopReactive.sol:LoopReactive "$REACTIVE_FUND" "$CHAIN_ID" "$origin" "$CHAIN_ID")
echo "LoopReactive  lasna   $reactive"
receiver=$(deploy "$NET" src/probe/LoopReceiver.sol:LoopReceiver "$RECEIVER_FUND" "$PROXY" "$reactive")
echo "LoopReceiver  $NET  $receiver"
cast send --rpc-url lasna --private-key "$ETH_PRIVATE_KEY" "$reactive" "setDestination(address)" "$receiver" >/dev/null
echo "destination wired"

mkdir -p deployments
cat > "deployments/probe-$NET.json" <<EOF
{"chain": "$NET", "chain_id": $CHAIN_ID, "callback_proxy": "$PROXY",
 "origin": "$origin", "reactive": "$reactive", "receiver": "$receiver",
 "deployed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"}
EOF
echo "wrote deployments/probe-$NET.json"
