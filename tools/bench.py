#!/usr/bin/env python3
"""Measure the full reactive loop: origin Ping -> Lasna react() -> destination Pong callback.

  python3 tools/bench.py --net base_sepolia --pings 20 --gap 5

For every ping it records the three transaction hashes (origin, reactive on Lasna, callback on the destination)
and the loop time in destination blocks and seconds. Results go to bench/<net>.jsonl (one line per loop) and a
summary (p50, p95, max) is printed and saved to bench/<net>-summary.json. The key is read from the key file and
handed to `cast send` only; it is never printed or written.
"""
import argparse
import json
import math
import statistics
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RPC = {
    "lasna": "https://lasna-rpc.rnk.dev/",
    "sepolia": "https://ethereum-sepolia-rpc.publicnode.com",
    "base_sepolia": "https://sepolia.base.org",
    "unichain_sepolia": "https://sepolia.unichain.org",
}
KEY_FILE = Path.home() / ".config/tally-reactive/deployer.json"
CAST = str(Path.home() / ".foundry/bin/cast")


def rpc(net: str, method: str, params: list, tries: int = 4):
    req = urllib.request.Request(RPC[net], headers={"Content-Type": "application/json", "User-Agent": "tally-reactive-bench/0.1"},
                                 data=json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode())
    for attempt in range(tries):
        try:
            body = json.load(urllib.request.urlopen(req, timeout=20))
            break
        except (urllib.error.URLError, TimeoutError):  # a dropped DNS lookup or a slow RPC must not end a long run
            if attempt == tries - 1:
                raise
            time.sleep(2 ** attempt)
    if "error" in body:
        raise RuntimeError(f"{net} {method}: {body['error']}")
    return body["result"]


def block_time(net: str, span: int = 5000) -> float:
    head = int(rpc(net, "eth_blockNumber", []), 16)
    ts = lambda n: int(rpc(net, "eth_getBlockByNumber", [hex(n), False])["timestamp"], 16)
    return (ts(head) - ts(head - span)) / span


def private_key() -> str:
    data = json.loads(KEY_FILE.read_text())["data"]
    return (data[0] if isinstance(data, list) else data)["private_key"]


def send_ping(net: str, origin: str, key: str) -> dict:
    out = subprocess.run([CAST, "send", origin, "ping()", "--rpc-url", RPC[net], "--private-key", key, "--json"],
                         capture_output=True, text=True, check=True).stdout
    receipt = json.loads(out)
    ping_log = receipt["logs"][0]
    return {"origin_tx": receipt["transactionHash"], "origin_block": int(receipt["blockNumber"], 16),
            "id": int(ping_log["topics"][1], 16)}


def wait_pong(net: str, receiver: str, ping: dict, timeout: float = 120) -> dict:
    topic_id = "0x" + format(ping["id"], "064x")
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        logs = rpc(net, "eth_getLogs", [{"address": receiver, "fromBlock": hex(ping["origin_block"]), "toBlock": "latest",
                                         "topics": [None, topic_id]}])
        if logs:
            return {"callback_tx": logs[0]["transactionHash"], "callback_block": int(logs[0]["blockNumber"], 16)}
        time.sleep(0.4)
    raise TimeoutError(f"no pong for ping {ping['id']} within {timeout}s")


def find_reactive_tx(reactive: str, origin_block: int, start: int) -> dict:
    """The Lasna tx that served this ping: its input carries our reactive address and the origin block number."""
    needle_contract, needle_block = reactive.lower()[2:], format(origin_block, "064x")
    head = int(rpc("lasna", "eth_blockNumber", []), 16)
    for b in range(start, head + 1):
        for entry in rpc("lasna", "rnk_getCallBackLogs", [b]) or []:
            data = entry["trx"]["input"].lower()
            if needle_contract in data and needle_block in data:
                return {"reactive_tx": entry["trx"]["hash"], "lasna_block": b}
    return {"reactive_tx": None, "lasna_block": None}


def percentile(values: list[float], p: float) -> float:
    """Nearest-rank percentile: the smallest value with at least p% of the values at or below it."""
    s = sorted(values)
    return s[max(0, math.ceil(p / 100 * len(s)) - 1)]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--net", default="base_sepolia", choices=[k for k in RPC if k != "lasna"])
    ap.add_argument("--pings", type=int, default=10)
    ap.add_argument("--gap", type=float, default=5.0, help="seconds between pings")
    ap.add_argument("--summary", action="store_true", help="only recompute the summary from bench/<net>.jsonl")
    args = ap.parse_args()
    if args.summary:
        summarize(args.net)
        return

    dep = json.loads((ROOT / f"deployments/probe-{args.net}.json").read_text())
    bt = block_time(args.net)
    print(f"{args.net}: measured block time {bt:.3f} s; {args.pings} pings")
    out_dir = ROOT / "bench"
    out_dir.mkdir(exist_ok=True)
    key = private_key()
    with (out_dir / f"{args.net}.jsonl").open("a") as fh:
        for _ in range(args.pings):
            lasna_start = int(rpc("lasna", "eth_blockNumber", []), 16)
            t0 = time.monotonic()
            ping = send_ping(args.net, dep["origin"], key)
            pong = wait_pong(args.net, dep["receiver"], ping)
            seen = time.monotonic() - t0
            row = {**ping, **pong, **find_reactive_tx(dep["reactive"], ping["origin_block"], lasna_start),
                   "blocks": pong["callback_block"] - ping["origin_block"], "block_time_s": round(bt, 4),
                   "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
            row["loop_s"] = round(row["blocks"] * bt, 3)
            row["wall_s"] = round(seen, 2)
            fh.write(json.dumps(row) + "\n")
            fh.flush()
            print(f"ping {row['id']:>3}: {row['blocks']} blocks = {row['loop_s']:.2f} s (wall {row['wall_s']} s)"
                  f"  reactive {row['reactive_tx'] or '?'}")
            time.sleep(args.gap)
    summarize(args.net)


def summarize(net: str) -> dict:
    """Summary over every loop ever recorded for this net, so an interrupted run still counts what it measured."""
    rows = [json.loads(line) for line in (ROOT / f"bench/{net}.jsonl").read_text().splitlines() if line.strip()]
    loops = [r["loop_s"] for r in rows]
    summary = {"net": net, "pings": len(rows), "block_time_s": rows[-1]["block_time_s"],
               "p50_s": percentile(loops, 50), "p95_s": percentile(loops, 95), "max_s": max(loops),
               "mean_s": round(statistics.mean(loops), 3), "reactive_tx_found": sum(1 for r in rows if r["reactive_tx"]),
               "first_at": rows[0]["at"], "last_at": rows[-1]["at"]}
    (ROOT / f"bench/{net}-summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    print(json.dumps(summary))
    return summary


if __name__ == "__main__":
    sys.exit(main())
