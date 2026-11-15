#!/usr/bin/env python3
"""Trace one verdict through the whole loop, on both chains, from public RPC data only.

  python3 tools/trace.py 842                                  human-readable steps with explorer links
  python3 tools/trace.py 842 --json                           the same as JSON (used by the proof page)
  python3 tools/trace.py 841 --deployment base_sepolia-v1     a verdict of the first (retired) deployment

Steps: VerdictSealed on the board (Base Sepolia) -> Decided on TallyReactive (Lasna, one per react) ->
PositionOpened / PositionClosed / OpenRejected / CloseIgnored on the vault (Base Sepolia), plus the PriceRange on the
feed that a close decision answers. Each line carries the transaction hash and block, and the loop time in
destination blocks where the vault recorded it.
"""
import argparse
import json
import subprocess
import urllib.request
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CAST = str(Path.home() / ".foundry/bin/cast")
# sepolia.base.org caps getLogs at 200 blocks; some publicnode nodes drop old logs, and Tenderly's gateway answers then
RPC = {"base_sepolia": ["https://base-sepolia-rpc.publicnode.com", "https://base-sepolia.gateway.tenderly.co"],
       "unichain_sepolia": ["https://sepolia.unichain.org", "https://unichain-sepolia-rpc.publicnode.com"],
       "lasna": ["https://lasna-rpc.rnk.dev/"]}
EXPLORER = {"base_sepolia": "https://sepolia.basescan.org/tx/", "unichain_sepolia": "https://sepolia.uniscan.xyz/tx/",
            "lasna": "https://lasna.reactscan.net/tx/"}
BLOCK_S = {"base_sepolia": 0.2, "unichain_sepolia": 1.0, "lasna": 1.0}
# the loop's own order: the chains' clocks differ by a second or so, so steps sort by stage, then by time
STAGE = {"verdict sealed": 0, "open requested": 1, "position opened": 2, "open rejected": 2, "open confirmed": 3,
         "price range": 4, "close at stop": 5, "close at target": 5, "position closed": 6, "close ignored": 6, "finished": 7}
WHAT = {1: "open requested", 2: "close at stop", 3: "close at target", 4: "skipped: not a position", 5: "skipped: paused",
        6: "skipped: full", 7: "skipped: duplicate", 8: "skipped: no vault", 9: "open confirmed", 10: "finished",
        11: "gap in price coverage flagged", 12: "skipped: price range from before the open"}
EVENTS = {
    "VerdictSealed(uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32)": "verdict sealed",
    "Decided(uint256,bytes32,uint8,uint256)": "decided",
    "PositionOpened(uint256,bytes32,uint8,uint256,uint256,uint256,bytes32,uint256,uint256,uint256)": "position opened",
    "PositionOpened(uint256,bytes32,uint8,uint256,uint256,uint256,bytes32,uint256,uint256)": "position opened",  # v1
    "OpenRejected(uint256,bytes32,uint8)": "open rejected",
    "PositionClosed(uint256,bytes32,uint8,uint256,uint256,int256,uint256,uint256)": "position closed",
    "CloseIgnored(uint256,bytes32)": "close ignored",
    "PriceRange(bytes32,uint256,uint256,uint256,uint256,uint256,bytes32)": "price range",
}
def keccak_topic(signature: str) -> str:
    """Event topic: Keccak-256 of the signature (hashlib's sha3_256 is NIST SHA-3, a different hash)."""
    return subprocess.run([CAST, "keccak", signature], capture_output=True, text=True, check=True).stdout.strip()


TOPIC = {keccak_topic(sig): name for sig, name in EVENTS.items()}
PRICE_RANGE = next(t for t, name in TOPIC.items() if name == "price range")


def rpc(net: str, method: str, params: list):
    for url in RPC[net]:
        req = urllib.request.Request(url, headers={"Content-Type": "application/json", "User-Agent": "tally-reactive-trace/0.1"},
                                     data=json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode())
        try:
            body = json.load(urllib.request.urlopen(req, timeout=30))
        except (OSError, ValueError) as err:
            error = err
            continue
        if "error" not in body:
            return body["result"]
        error = body["error"]
    raise RuntimeError(f"{net} {method}: {error}")


def words(data: str) -> list[int]:
    d = data[2:]
    return [int(d[i:i + 64], 16) for i in range(0, len(d), 64)]


def logs(net: str, address: str, seq: int, from_block: int) -> list[dict]:
    head = int(rpc(net, "eth_blockNumber", []), 16)
    out, step = [], 25_000  # Lasna refuses getLogs spans over 30k blocks
    for start in range(from_block, head + 1, step):
        out += rpc(net, "eth_getLogs", [{"address": address, "fromBlock": hex(start), "toBlock": hex(min(start + step - 1, head)),
                                         "topics": [None, "0x" + format(seq, "064x")]}])
    return out


def price(v: int) -> str:
    """An 8-decimal price, exact, without trailing zeros."""
    return f"{Decimal(v) / 10**8:f}".rstrip("0").rstrip(".")


def price_ranges(net: str, feed: str, symbol: str, block: int) -> list[dict]:
    """The symbol's PriceRange in the origin block a close decision answers: the prices that closed the position."""
    out = []
    for lg in rpc(net, "eth_getLogs", [{"address": feed, "fromBlock": hex(block), "toBlock": hex(block),
                                        "topics": [PRICE_RANGE, symbol]}]):
        low, high, _, t0, t1, source = words(lg["data"])
        a, b = (datetime.fromtimestamp(t, timezone.utc) for t in (t0, t1))
        span = f"{a:%m-%d %H:%M:%S} to {b:%H:%M:%S}" if a.date() == b.date() else f"{a:%m-%d %H:%M:%S} to {b:%m-%d %H:%M:%S}"
        name = bytes.fromhex(format(source, "064x")).rstrip(b"\0").decode()
        out.append({"chain": net, "event": "price range", "block": block, "tx": lg["transactionHash"],
                    "link": EXPLORER[net] + lg["transactionHash"],
                    "what": f"low {price(low)}, high {price(high)}, {name}, {span} UTC"})
    return out


def block_time(net: str, block: int) -> int:
    return int(rpc(net, "eth_getBlockByNumber", [hex(block), False])["timestamp"], 16)


def trace(seq: int, deployment: str = "base_sepolia") -> list[dict]:
    dep = json.loads((ROOT / f"deployments/{deployment}.json").read_text())
    net = dep.get("origin", dep.get("chain"))  # v3 names an origin and a destination; v1 and v2 had one chain
    dest = dep.get("dest", net)
    since = {net: int(dep.get("from_block", 0)), dest: int(dep.get("dest_from_block", dep.get("from_block", 0))),
             "lasna": int(dep.get("lasna_from_block", 0))}
    steps = []
    for chain, address in ((net, dep["board"]), ("lasna", dep["reactive"]), (dest, dep["vault"])):
        for lg in logs(chain, address, seq, since[chain]):
            name, w = TOPIC.get(lg["topics"][0], "?"), words(lg["data"])
            step = {"chain": chain, "event": name, "block": int(lg["blockNumber"], 16), "tx": lg["transactionHash"],
                    "link": EXPLORER[chain] + lg["transactionHash"]}
            if name == "decided":
                step["what"] = WHAT.get(int(lg["topics"][3], 16), "?")
                step["origin_block"] = w[0]  # the block on the origin chain whose event this decision answers
                if step["what"].startswith("close at"):
                    steps += price_ranges(net, dep["feed"], lg["topics"][2], w[0])
            elif name == "position opened":
                step["loop_blocks"] = w[6] - w[5]  # openedBlock - verdictBlock, in both versions of the event
            elif name == "position closed":
                step["loop_blocks"] = w[-1] - w[-2]
                step["pnl"] = (w[3] - (1 << 256) if w[3] >> 255 else w[3]) / 1e8
            steps.append(step)
    for s in steps:
        s["time"] = block_time(s["chain"], s["block"])
    steps.sort(key=lambda s: (STAGE.get(s["what"] if s["event"] == "decided" else s["event"], 9), s["time"]))
    for s in steps:
        if "loop_blocks" not in s:
            continue
        if dest == net:  # one chain: the vault counts the blocks, exact to 0.2 s on Base Sepolia
            s["loop_s"] = round(s["loop_blocks"] * BLOCK_S[s["chain"]], 2)
        else:  # across chains: the two chains' block clocks, to the second
            origin = next((o for o in steps if o["event"] == ("verdict sealed" if s["event"] == "position opened" else "price range")), None)
            s["loop_s"] = s["time"] - origin["time"] if origin else None
            del s["loop_blocks"]
    return steps


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("seq", type=int)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--deployment", default="base_sepolia", help="a file name in deployments/, without .json")
    args = ap.parse_args()
    steps = trace(args.seq, args.deployment)
    if args.json:
        print(json.dumps({"seq": args.seq, "steps": steps}, indent=1))
        return
    for s in steps:
        extra = f" ({s['what']})" if "what" in s else ""
        extra += f", loop {s['loop_blocks']} blocks = {s['loop_s']} s" if "loop_blocks" in s else ""
        extra += f", loop {s['loop_s']} s by the two chains' clocks" if "loop_s" in s and "loop_blocks" not in s else ""
        extra += f", pnl {s['pnl']:+.8f}" if "pnl" in s else ""
        print(f"{s['chain']:13} block {s['block']:>10}  {s['event']}{extra}\n{'':13} {s['link']}")


if __name__ == "__main__":
    main()
