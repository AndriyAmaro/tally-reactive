# Sourced by the deploy scripts: network table, key loading and a deploy helper.
# The key is read from the key file into ETH_PRIVATE_KEY for this shell only; nothing here prints it.
export PATH="$HOME/.foundry/bin:$PATH"

net_info() { # sets CHAIN_ID and PROXY for $1
  case "$1" in
    sepolia)          CHAIN_ID=11155111; PROXY=0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4 ;;
    base_sepolia)     CHAIN_ID=84532;    PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585 ;;
    unichain_sepolia) CHAIN_ID=1301;     PROXY=0x775c9B990ADe401060B78D0e98684eEf8d2466C1 ;;
    *) echo "unknown network $1" >&2; return 1 ;;
  esac
}

load_key() {
  local key_file="${KEY_FILE:-$HOME/.config/tally-reactive/deployer.json}"
  ETH_PRIVATE_KEY="$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]))['data'];d=d[0] if isinstance(d,list) else d;print(d['private_key'])" "$key_file")"
  export ETH_PRIVATE_KEY
  DEPLOYER="$(cast wallet address --private-key "$ETH_PRIVATE_KEY")"
}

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

send() { # rpc to signature [args...]
  local rpc="$1" to="$2" err; shift 2
  for _ in 1 2 3; do
    # a load-balanced RPC can lag one transaction behind a deploy it just confirmed: wait and resend
    err=$(cast send --rpc-url "$rpc" --private-key "$ETH_PRIVATE_KEY" "$to" "$@" 2>&1 >/dev/null) && return 0
    [[ $err == *"nonce too low"* ]] || { echo "$err" >&2; return 1; }
    sleep 5
  done
  echo "$err" >&2; return 1
}
