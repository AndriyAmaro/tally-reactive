#!/usr/bin/env bash
# Deploys the executor: VerdictBoard, PriceFeed and PaperVault on the destination chain, TallyReactive on Lasna.
#   script/deploy.sh                      (NET=base_sepolia by default)
#   REACTIVE_FUND=0.5ether VAULT_FUND=0.004ether script/deploy.sh
# The deployer is both the verdict publisher and the price reporter. Public addresses go to deployments/<net>.json.
set -euo pipefail
cd "$(dirname "$0")/.."
source script/common.sh

NET="${NET:-base_sepolia}"
net_info "$NET"
REACTIVE_FUND="${REACTIVE_FUND:-0.5ether}" # lREACT the reactive contract spends on react()
VAULT_FUND="${VAULT_FUND:-0.004ether}"     # destination-chain ETH the vault spends on callbacks
load_key

board=$(deploy "$NET" src/VerdictBoard.sol:VerdictBoard 0 "$DEPLOYER")
echo "VerdictBoard   $NET  $board"
feed=$(deploy "$NET" src/PriceFeed.sol:PriceFeed 0 "$DEPLOYER")
echo "PriceFeed      $NET  $feed"
reactive=$(deploy lasna src/TallyReactive.sol:TallyReactive "$REACTIVE_FUND" "$CHAIN_ID" "$board" "$feed")
echo "TallyReactive  lasna  $reactive"
vault=$(deploy "$NET" src/PaperVault.sol:PaperVault "$VAULT_FUND" "$PROXY" "$reactive" "$feed")
echo "PaperVault     $NET  $vault"
send lasna "$reactive" "setVault(address)" "$vault"
echo "vault wired; reactive subscribed to the vault's events"

mkdir -p deployments
cat > "deployments/$NET.json" <<EOF
{"chain": "$NET", "chain_id": $CHAIN_ID, "callback_proxy": "$PROXY", "publisher": "$DEPLOYER",
 "board": "$board", "feed": "$feed", "reactive": "$reactive", "vault": "$vault",
 "deployed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"}
EOF
echo "wrote deployments/$NET.json"
