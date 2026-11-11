#!/usr/bin/env python3
"""Off-chain half of the loop: carries sealed Tally Desk verdicts and market prices onto the destination chain.

  python3 tools/bridge.py verdicts            publish every sealed verdict newer than the board's last one
  python3 tools/bridge.py prices              report a symbol with live positions after a >= 0.20% move (or 1 h)
  python3 tools/bridge.py run --every 15      both, forever: prices every 15 s, verdicts every 5 min

The bridge decides nothing. It copies what the ledger sealed and what the exchange printed; every decision to open
or close is taken on-chain by the reactive contract. The ledger is read from the public Tally Desk repository, so
this tool never touches that project. The key is read from the key file and handed to `cast send` only.
"""
import argparse
import json
import subprocess
import time
import urllib.request
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LEDGER_BASE = "https://raw.githubusercontent.com/AndriyAmaro/tally-desk/otari/ledger/"
# Binance public market data mirror: same prices as api.binance.com, without its geographic block on cloud IPs.
PRICE_URL = "https://data-api.binance.vision/api/v3/ticker/price?symbol={}"
SYMBOLS = ("BTCUSDT", "ETHUSDT", "SOLUSDT")
ACTIONS = {"FLAT": 0, "LONG": 1, "SHORT": 2, "WATCH_REVERSAL": 3}
FIRST_SEQ = 841  # the board starts with the ledger's state on the day it was deployed, not its whole history
MIN_MOVE_BPS, HEARTBEAT_S = 20, 3600
KEY_FILE = Path.home() / ".config/tally-reactive/deployer.json"
CAST = str(Path.home() / ".foundry/bin/cast")
RPC = {"base_sepolia": "https://sepolia.base.org", "unichain_sepolia": "https://sepolia.unichain.org",
       "sepolia": "https://ethereum-sepolia-rpc.publicnode.com", "lasna": "https://lasna-rpc.rnk.dev/"}


def fixed(value) -> int:
    """8-decimal fixed point, exact: through Decimal(str(x)), never through float arithmetic."""
    return int((Decimal(str(value)) * 100_000_000).to_integral_value())


def symbol32(symbol: str) -> str:
    return "0x" + symbol.encode().hex().ljust(64, "0")


def get_json(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "tally-reactive-bridge/0.1"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r) if not url.endswith(".jsonl") else r.read().decode()


class Chain:
    def __init__(self, net: str):
        self.rpc = RPC[net]
        self.dep = json.loads((ROOT / f"deployments/{net}.json").read_text())
        data = json.loads(KEY_FILE.read_text())["data"]
        self._key = (data[0] if isinstance(data, list) else data)["private_key"]

    def call(self, to: str, sig: str, *args, rpc: str | None = None) -> str:
        return subprocess.run([CAST, "call", to, sig, *map(str, args), "--rpc-url", rpc or self.rpc],
                              capture_output=True, text=True, check=True).stdout.strip()

    def live(self, symbol: str) -> bool:
        """True when the reactive contract still follows a position on this symbol; only then a price matters."""
        return self.call(self.dep["reactive"], "live(bytes32)(uint256[])", symbol32(symbol), rpc=RPC["lasna"]) != "[]"

    def send(self, to: str, sig: str, *args) -> str:
        out = subprocess.run([CAST, "send", to, sig, *map(str, args), "--rpc-url", self.rpc, "--private-key", self._key,
                              "--json"], capture_output=True, text=True)
        if out.returncode != 0:
            raise RuntimeError(out.stderr.strip().splitlines()[-1] if out.stderr.strip() else "cast send failed")
        return json.loads(out.stdout)["transactionHash"]


def pending_dossiers(last: int) -> list[dict]:
    """Dossiers the board has not seen. The 105-byte head file says if there is any; the 107 KB head dossier
    covers the usual case of one new cycle; only a gap of two or more reads the whole 46 MB ledger."""
    head = get_json(LEDGER_BASE + "head.json")
    start = max(last + 1, FIRST_SEQ)
    if head["seq"] < start:
        return []
    if head["seq"] == start:
        return [get_json(LEDGER_BASE + "head-dossier.json")]
    return [d for d in map(json.loads, get_json(LEDGER_BASE + "ledger.jsonl").splitlines()) if d["seq"] >= start]


def publish_verdicts(chain: Chain) -> int:
    last = int(chain.call(chain.dep["board"], "lastSeq()(uint256)").split()[0])
    sent = 0
    for d in pending_dossiers(last):
        v, symbol = d["verdict"], d["evidence"]["symbol"]
        action = ACTIONS[v["action"]]
        levels = (fixed(v["entry"]), fixed(v["stop"]), fixed(v["take_profit"]), fixed(v["size"])) if action in (1, 2) else (0, 0, 0, 0)
        tx = chain.send(chain.dep["board"], "publish(uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32)",
                        d["seq"], symbol32(symbol), action, *levels, "0x" + d["hash"])
        print(f"verdict {d['seq']} {symbol} {v['action']} published: {tx}", flush=True)
        sent += 1
    return sent


def report_prices(chain: Chain) -> int:
    sent, now = 0, int(time.time())
    for symbol in SYMBOLS:
        if not chain.live(symbol):  # no open position on it: a price would cost a reactive transaction for nothing
            continue
        price = fixed(get_json(PRICE_URL.format(symbol))["price"])
        last = int(chain.call(chain.dep["feed"], "priceOf(bytes32)(uint256)", symbol32(symbol)).split()[0])
        updated = int(chain.call(chain.dep["feed"], "updatedAt(bytes32)(uint256)", symbol32(symbol)).split()[0])
        moved = last == 0 or abs(price - last) * 10_000 // last >= MIN_MOVE_BPS
        if not moved and now < updated + HEARTBEAT_S:
            continue
        tx = chain.send(chain.dep["feed"], "report(bytes32,uint256,uint256)", symbol32(symbol), price, now)
        print(f"price {symbol} {Decimal(price) / 100_000_000} reported: {tx}", flush=True)
        sent += 1
    return sent


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("what", choices=["verdicts", "prices", "run"])
    ap.add_argument("--net", default="base_sepolia", choices=[n for n in RPC if n != "lasna"])
    ap.add_argument("--every", type=float, default=15.0, help="seconds between price checks in run mode")
    args = ap.parse_args()
    chain = Chain(args.net)
    if args.what == "verdicts":
        publish_verdicts(chain)
    elif args.what == "prices":
        report_prices(chain)
    else:
        next_verdicts = 0.0
        while True:
            try:
                if time.monotonic() >= next_verdicts:
                    publish_verdicts(chain)
                    next_verdicts = time.monotonic() + 300
                report_prices(chain)
            except Exception as exc:  # one bad round (network, RPC) must not stop the bridge
                print(f"round failed: {exc}", flush=True)
            time.sleep(args.every)


if __name__ == "__main__":
    main()
