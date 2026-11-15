#!/usr/bin/env bash
# Deploys v3: the loop across two chains. The board and the feed of v2 stay on Base Sepolia (the origin); a new
# TallyReactive on Lasna and a new PaperVault on Unichain Sepolia (the destination) take over the positions.
#   script/deploy-v3.sh
#   REACTIVE_FUND=0.3ether VAULT_FUND=0.004ether script/deploy-v3.sh
# Then pause v2's reactive contract (setPaused(true)), so new verdicts open only on v3; v2 still closes what it holds.
set -euo pipefail
cd "$(dirname "$0")/.."
source script/common.sh

ORIGIN=base_sepolia
DEST=unichain_sepolia
REACTIVE_FUND="${REACTIVE_FUND:-0.3ether}" # lREACT the reactive contract spends on react()
VAULT_FUND="${VAULT_FUND:-0.004ether}"     # Unichain Sepolia ETH the vault spends on callbacks
net_info "$ORIGIN"; ORIGIN_ID=$CHAIN_ID
net_info "$DEST"; DEST_ID=$CHAIN_ID; DEST_PROXY=$PROXY
board=$(python3 -c "import json;print(json.load(open('deployments/$ORIGIN.json'))['board'])")
feed=$(python3 -c "import json;print(json.load(open('deployments/$ORIGIN.json'))['feed'])")
load_key

reactive=$(deploy lasna src/TallyReactive.sol:TallyReactive "$REACTIVE_FUND" "$ORIGIN_ID" "$DEST_ID" "$board" "$feed")
echo "TallyReactive  lasna             $reactive"
vault=$(deploy "$DEST" src/PaperVault.sol:PaperVault "$VAULT_FUND" "$DEST_PROXY" "$reactive")
echo "PaperVault     $DEST  $vault"
send lasna "$reactive" "setVault(address)" "$vault"
echo "vault wired; reactive subscribed to the vault's events on $DEST"

cat > deployments/v3.json <<EOF
{"version": 3, "origin": "$ORIGIN", "origin_chain_id": $ORIGIN_ID, "dest": "$DEST", "dest_chain_id": $DEST_ID,
 "callback_proxy": "$DEST_PROXY", "publisher": "$DEPLOYER", "board": "$board", "feed": "$feed",
 "reactive": "$reactive", "vault": "$vault", "deployed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"}
EOF
echo "wrote deployments/v3.json"
