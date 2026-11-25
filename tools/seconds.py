#!/usr/bin/env python3
"""What a second is worth: every stop and target the AI desk ever set, measured against Binance's one-second candles.

For each LONG or SHORT verdict in Tally Desk's public ledger it finds the first second Binance traded at the stop or
the target (the stop first when one second reached both, the ledger's rule), then measures two things:

  - how long the level stayed tradeable: consecutive seconds whose candle still reached it;
  - what closing late would cost: the last trade 3 s, 5 s, 7 s, 15 s, 1 min, 5 min and 15 min after the touch, against the level, in
    basis points and as a share of the move the verdict planned (entry to target, or entry to stop). Positive means a
    market exit at that moment fills worse than the level: a target gives back part of its gain, a stop loses more.

3 s is the pool-driven loop's p90 from the swap that crosses a level to the closing swap, and 7 s one block of
Reactive's previous version; 5 s is this project's median from Binance's trade to the closed position on paper; 15 s is about where the same exit would land
if Reactive waited a ~7 s block or two, as on its previous version; one minute and five minutes are the usual
cadences of a keeper or cron job that polls. Standard library only, public endpoints only, no key.

  python3 tools/seconds.py                        the ledger as the README measured it (about a minute)
  python3 tools/seconds.py --as-of now            the whole ledger, today's verdicts included
  python3 tools/seconds.py --ledger ledger.jsonl  a local copy
  python3 tools/seconds.py --json out.json        also every touch, one row each
"""
import argparse
import bisect
import json
import statistics
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from decimal import Decimal

LEDGER = "https://raw.githubusercontent.com/AndriyAmaro/tally-desk/otari/ledger/ledger.jsonl"
# api.binance.com answers 451 to US addresses; Binance's public market-data mirror serves them the same candles, slower
BINANCE = ["https://api.binance.com/api/v3/klines", "https://data-api.binance.vision/api/v3/klines"]
DELAYS = (3, 5, 7, 15, 60, 300, 900)
MINUTE = 60
# the ledger keeps growing, so the README's figures name their cut: verdicts and candles before this instant
AS_OF = "2026-11-19T11:00:00+00:00"


def get(url: str):
    req = urllib.request.Request(url, headers={"User-Agent": "tally-reactive-seconds/0.1"})
    return json.load(urllib.request.urlopen(req, timeout=60))


def klines(symbol: str, interval: str, start: int, end: int) -> dict[int, tuple[Decimal, Decimal, Decimal]]:
    """{open time: (high, low, close)} for candles opening in [start, end)."""
    out, step = {}, 1 if interval == "1s" else MINUTE
    while start < end:
        query = f"symbol={symbol}&interval={interval}&startTime={start * 1000}&endTime={end * 1000 - 1}&limit=1000"
        for base in BINANCE:
            try:
                rows = get(f"{base}?{query}")
                break
            except (OSError, ValueError) as err:
                error = err
        else:
            raise RuntimeError(f"Binance klines: {error}")
        if not rows:
            break
        out.update({r[0] // 1000: (Decimal(r[2]), Decimal(r[3]), Decimal(r[4])) for r in rows})
        start = rows[-1][0] // 1000 + step
        time.sleep(0.05)  # far below Binance's request weight limit
    return out


def positions(lines) -> list[dict]:
    out = []
    for line in lines:
        d = json.loads(line)
        v = d["verdict"]
        if v.get("action") in ("LONG", "SHORT"):
            out.append({"seq": d["seq"], "symbol": d["evidence"]["symbol"], "side": v["action"],
                        "t0": int(datetime.fromisoformat(d["evidence"]["collected_at"]).timestamp()),
                        "entry": Decimal(str(v["entry"])), "stop": Decimal(str(v["stop"])),
                        "target": Decimal(str(v["take_profit"]))})
    return out


def reaches(side: str, kind: str, level: Decimal, high: Decimal, low: Decimal) -> bool:
    """A SHORT's stop and a LONG's target sit above the price; the other two below."""
    up = (side == "SHORT") == (kind == "stop")
    return high >= level if up else low <= level


def cost_bps(side: str, level: Decimal, price: Decimal) -> float:
    """A market exit at `price` against `level`: a SHORT buys back, a LONG sells. Positive is worse."""
    gap = price - level if side == "SHORT" else level - price
    return float(gap / level * 10_000)


def touch(p: dict, seconds: dict) -> dict | None:
    """The first second that reached a level, the window it stayed reachable and the cost of each delay."""
    for t in sorted(seconds):
        h, l, _ = seconds[t]
        kind = next((k for k in ("stop", "target") if reaches(p["side"], k, p[k], h, l)), None)  # the stop first
        if kind:
            break
    else:
        return None
    level, window = p[kind], 0
    while t + window in seconds and reaches(p["side"], kind, level, *seconds[t + window][:2]):
        window += 1

    def last(at: int) -> Decimal:  # a second with no trade keeps the last price
        return seconds[max(s for s in seconds if s <= at)][2]

    plan = float(abs(level - p["entry"]) / p["entry"] * 10_000)
    costs = {d: cost_bps(p["side"], level, last(t + d)) for d in DELAYS}
    return {"seq": p["seq"], "symbol": p["symbol"], "side": p["side"], "kind": kind, "level": str(level), "at": t,
            "window_s": window, "plan_bps": round(plan, 2),
            **{f"cost_{d}s_bps": round(c, 2) for d, c in costs.items()},
            **{f"share_{d}s": round(c / plan, 4) for d, c in costs.items()}}


def check() -> None:
    """The touch and cost rules on three made-up seconds."""
    p = {"seq": 0, "symbol": "X", "side": "SHORT", "entry": Decimal(100), "stop": Decimal(110), "target": Decimal(90)}
    s = {t: (Decimal(100), Decimal(100), Decimal(100)) for t in range(1000, 2000)}
    s[1000] = (Decimal(111), Decimal(89), Decimal(95))  # reaches both: the stop counts
    s[1001] = (Decimal(110), Decimal(100), Decimal(100))
    r = touch(p, s)
    assert (r["kind"], r["window_s"], r["cost_5s_bps"]) == ("stop", 2, round((100 - 110) / 110 * 10_000, 2)), r
    assert r["plan_bps"] == 1000.0 and r["share_5s"] == round((100 - 110) / 110 * 10_000 / 1000, 4), r
    assert cost_bps("LONG", Decimal(100), Decimal(99)) == 100.0 and cost_bps("SHORT", Decimal(100), Decimal(99)) == -100.0


def summary(rows: list[dict]) -> None:
    n = len(rows)
    w = [r["window_s"] for r in rows]
    print(f"{n} touches of a stop or a target ({sum(r['kind'] == 'stop' for r in rows)} stops), "
          f"{len({(r['symbol'], r['at']) for r in rows})} distinct seconds")
    print(f"the level stayed tradeable: median {statistics.median(w):g} s; "
          f"{sum(x <= 5 for x in w) / n:.0%} of touches for 5 s or less, {sum(x <= 60 for x in w) / n:.0%} for a minute or less")
    # an exit that lands while the level still trades can fill at it: the share each loop speed still catches
    print("the level still traded " + ", ".join(f"{d} s after the touch on {sum(x > d for x in w) / n:.0%}" for d in (3, 7, 15))
          + " of touches (3 s: the pool loop's p90; 7 s: one block of Reactive's previous version; 15 s: a block or two)")
    for kind, what in (("target", "gain given back"), ("stop", "loss beyond the plan")):
        rs = [r for r in rows if r["kind"] == kind]
        print(f"\n{kind}s ({len(rs)}): a market exit after the touch, against the level (positive is worse)")
        print(f"{'exit after':>10}  {'median bps':>10}  {'p90 bps':>8}  {what + ', median':>30}  {'p90':>6}")
        for d in DELAYS:
            c, s = [r[f"cost_{d}s_bps"] for r in rs], [r[f"share_{d}s"] for r in rs]
            print(f"{d:>9}s  {statistics.median(c):10.1f}  {statistics.quantiles(c, n=10)[8]:8.1f}"
                  f"  {statistics.median(s):30.1%}  {statistics.quantiles(s, n=10)[8]:6.1%}")


def main() -> None:
    check()
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--ledger", help="a local copy of ledger.jsonl (default: the public one)")
    ap.add_argument("--json", help="write every touch to this file")
    ap.add_argument("--as-of", default=AS_OF, help=f"ISO time to cut the ledger and the candles at, or 'now' (default {AS_OF})")
    args = ap.parse_args()
    lines = open(args.ledger) if args.ledger else urllib.request.urlopen(LEDGER, timeout=120).read().decode().splitlines()
    cut = int(time.time()) if args.as_of == "now" else int(datetime.fromisoformat(args.as_of).timestamp())
    ps = [p for p in positions(lines) if p["t0"] < cut]
    now = min(int(time.time()), cut) // MINUTE * MINUTE - MINUTE
    minutes, order, page = {}, {}, 1000 * MINUTE
    with ThreadPoolExecutor(8) as pool:  # a month of minutes in pages of 1,000, eight at a time
        for sym in sorted({p["symbol"] for p in ps}):
            begin = min(p["t0"] for p in ps if p["symbol"] == sym) // MINUTE * MINUTE
            minutes[sym] = {}
            for part in pool.map(lambda s: klines(sym, "1m", s, min(s + page, now)), range(begin, now, page)):
                minutes[sym] |= part
            order[sym] = sorted(minutes[sym])
    first = {}  # position index: the first whole minute after its verdict that reached a level
    for i, p in enumerate(ps):
        keys = order[p["symbol"]]
        first[i] = next((m for m in keys[bisect.bisect_right(keys, p["t0"]):] if any(
            reaches(p["side"], k, p[k], *minutes[p["symbol"]][m][:2]) for k in ("stop", "target"))), None)
    wanted = sorted({(ps[i]["symbol"], m) for i, m in first.items() if m is not None})
    with ThreadPoolExecutor(8) as pool:  # one fetch per touched minute, eight at a time
        fetched = dict(zip(wanted, pool.map(lambda w: klines(w[0], "1s", w[1], w[1] + max(DELAYS) + 2 * MINUTE), wanted)))
    rows = [r for i, m in first.items() if m is not None and (r := touch(ps[i], fetched[(ps[i]["symbol"], m)]))]
    print(f"{len(ps)} positions in the ledger, {sum(m is None for m in first.values())} never reached a level\n")
    summary(rows)
    if args.json:
        json.dump(rows, open(args.json, "w"), indent=1)


if __name__ == "__main__":
    main()
