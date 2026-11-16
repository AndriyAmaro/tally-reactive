#!/usr/bin/env python3
"""Audit every PriceRange the bridge put on-chain against Binance's public candles.

Don't trust the bridge: for each range it reads the low, high and close from the PriceFeed's event on Base Sepolia,
rebuilds the same window from Binance klines (whole minutes from 1m candles, partial minutes from 1s candles, the
rule the Worker uses) and compares the three prices exactly, to the 8th decimal. Standard library only, public
endpoints only, no key.

  python3 tools/audit_ranges.py                 every range since the deployment
  python3 tools/audit_ranges.py --symbol SOLUSDT

Exit code 1 if any Binance range differs from Binance. Ranges from a fallback source (Kraken, Coinbase) are listed and
skipped: their source is named on-chain.
"""
import argparse
import json
import sys
import time
import urllib.request
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# publicnode first (sepolia.base.org caps getLogs at 200 blocks); some of its nodes drop old logs ("pruned history
# unavailable"), and Tenderly's public gateway answers then
RPCS = ["https://base-sepolia-rpc.publicnode.com", "https://base-sepolia.gateway.tenderly.co"]
# api.binance.com answers 451 to US addresses; Binance's public market-data mirror serves them the same candles, slower
BINANCE = ["https://api.binance.com/api/v3/klines", "https://data-api.binance.vision/api/v3/klines"]
# keccak256("PriceRange(bytes32,uint256,uint256,uint256,uint256,uint256,bytes32)")
PRICE_RANGE = "0xc04ca0147fa89b63f20695f1e2083ad059659e9be6053dedd29e441dcd8d1440"
MINUTE = 60
SPAN = 25_000


def post(url: str, payload: dict):
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json", "User-Agent": "tally-reactive-audit/0.1"})
    body = json.load(urllib.request.urlopen(req, timeout=30))
    if "error" in body:
        raise RuntimeError(body["error"])
    return body["result"]


def rpc(method: str, params: list):
    for url in RPCS:
        try:
            return post(url, {"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
        except (OSError, ValueError, RuntimeError) as err:
            error = err
    raise RuntimeError(f"{method}: {error}")


def get(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "tally-reactive-audit/0.1"})
    return json.load(urllib.request.urlopen(req, timeout=30))


def binance(query: str):
    for base in BINANCE:
        try:
            return get(f"{base}?{query}")
        except (OSError, ValueError) as err:
            error = err
    raise RuntimeError(f"Binance klines: {error}")


def words(data: str) -> list[int]:
    d = data[2:]
    return [int(d[i:i + 64], 16) for i in range(0, len(d), 64)]


def text32(word: int) -> str:
    return word.to_bytes(32, "big").rstrip(b"\0").decode()


def ranges(feed: str, from_block: int, topic: str) -> list[dict]:
    head = int(rpc("eth_blockNumber", []), 16)
    out = []
    for start in range(from_block, head + 1, SPAN):
        for lg in rpc("eth_getLogs", [{"address": feed, "topics": [topic], "fromBlock": hex(start),
                                       "toBlock": hex(min(start + SPAN - 1, head))}]):
            low, high, close, t0, t1, source = words(lg["data"])
            out.append({"symbol": text32(int(lg["topics"][1], 16)), "low": low, "high": high, "close": close,
                        "from": t0, "to": t1, "source": text32(source), "tx": lg["transactionHash"]})
    return out


def klines(symbol: str, interval: str, start: int, end: int) -> list[dict]:
    """Candles with open time in [start, end), as {t, l, h, c} with 8-decimal integer prices."""
    out, step = [], 1 if interval == "1s" else MINUTE
    while start < end:
        rows = binance(f"symbol={symbol}&interval={interval}&startTime={start * 1000}&endTime={end * 1000 - 1}&limit=1000")
        if not rows:
            break
        fixed = lambda s: int(Decimal(s) * 100_000_000)
        out += [{"t": r[0] // 1000, "h": fixed(r[2]), "l": fixed(r[3]), "c": fixed(r[4])} for r in rows]
        start = rows[-1][0] // 1000 + step
        time.sleep(0.1)  # stay far below Binance's request weight limit
    return out


def pieces(start: int, end: int) -> list[tuple[str, int, int]]:
    """Whole minutes as 1m candles, the partial minutes at the edges as 1s candles (the Worker's windowPieces)."""
    a = min(-(-start // MINUTE) * MINUTE, end)
    b = max(end // MINUTE * MINUTE, a)
    return [p for p in (("1s", start, a), ("1m", a, b), ("1s", b, end)) if p[2] > p[1]]


def rebuild(symbol: str, start: int, end: int) -> dict | None:
    candles = [k for kind, s, e in pieces(start, end) for k in klines(symbol, kind, s, e) if start <= k["t"] < end]
    if not candles:
        return None
    return {"low": min(k["l"] for k in candles), "high": max(k["h"] for k in candles), "close": candles[-1]["c"]}


def utc(t: int) -> str:
    return datetime.fromtimestamp(t, timezone.utc).strftime("%m-%d %H:%M:%S")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--deployment", default="base_sepolia")
    ap.add_argument("--symbol")
    args = ap.parse_args()
    dep = json.loads((ROOT / f"deployments/{args.deployment}.json").read_text())
    rows = [r for r in ranges(dep["feed"], int(dep["from_block"]), PRICE_RANGE) if not args.symbol or r["symbol"] == args.symbol]
    bad = 0
    print(f"{'symbol':8} {'from (UTC)':14} {'to (UTC)':14} {'source':8} result")
    for r in rows:
        line = f"{r['symbol']:8} {utc(r['from']):14} {utc(r['to']):14} {r['source']:8}"
        if r["source"] != "binance":
            print(f"{line} skipped: not a Binance range  {r['tx']}")
            continue
        truth = rebuild(r["symbol"], r["from"], r["to"])
        diffs = [k for k in ("low", "high", "close") if truth is None or truth[k] != r[k]]
        if diffs:
            bad += 1
            shown = ", ".join(f"{k} on-chain {r[k] / 1e8} Binance {truth[k] / 1e8 if truth else '?'}" for k in diffs)
            print(f"{line} DIFFERS: {shown}  {r['tx']}")
        else:
            print(f"{line} matches (low {r['low'] / 1e8}, high {r['high'] / 1e8}, close {r['close'] / 1e8})")
    print(f"\n{len(rows)} ranges, {bad} differ from Binance")
    return 1 if bad else 0



if __name__ == "__main__":
    sys.exit(main())
