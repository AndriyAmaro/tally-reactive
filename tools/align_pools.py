#!/usr/bin/env python3
"""Keeps the test pools at Binance's price: every POLL_S seconds, for each market, reads Binance's price and the pool's
sqrtPriceX96 (StateView.getSlot0) and, past ALIGN_BPS of drift, calls PoolMirror.align with Binance's price, the same
rule worker.js alignPool uses. These swaps are what crosses the orders' levels on the testnet pools; the script picks
no outcome, and whether a swap crosses a level is decided on Lasna, from the swap. The key goes to cast through
--private-key, as in script/common.sh, and is never printed.
  python3 tools/align_pools.py          # loop forever
  python3 tools/align_pools.py --once   # one pass
"""
import json
import math
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

CAST = str(Path.home() / ".foundry/bin/cast")
RPC = "unichain_sepolia"
REPO = Path(__file__).resolve().parent.parent
STATE_VIEW = "0xc199f1072a74d4e905aba1a84d9a45e2546b6222"
ALIGN_BPS = 20
# every swap in a followed pool costs the reactive contract about 0.012 lREACT on Lasna: these two set the bill
POLL_S = 300
# below this the reactive contract would run into debt with the system contract and stop deciding: no alignment then
MIN_REACTIVE_WEI = 3 * 10**17
E8 = 10**8
DEP = json.loads((REPO / "deployments/v4pool.json").read_text())


def _key() -> str:
    """The testnet key, from the same file script/common.sh reads (KEY_FILE overrides it); never printed."""
    d = json.loads(Path(os.environ.get("KEY_FILE", Path.home() / ".config/tally-reactive/deployer.json")).read_text())["data"]
    return (d[0] if isinstance(d, list) else d)["private_key"]


ENV = dict(os.environ, ETH_PRIVATE_KEY=_key())


def cast(*args: str) -> str:
    out = subprocess.run([CAST, *args], capture_output=True, text=True, cwd=REPO, env=ENV, timeout=90)
    if out.returncode != 0:
        raise RuntimeError((out.stderr or out.stdout).replace(ENV["ETH_PRIVATE_KEY"], "<key>").strip()[-300:])
    return out.stdout.strip()


def key_tuple(m: dict) -> str:
    return f"({m['currency0']},{m['currency1']},{DEP['fee']},{DEP['tick_spacing']},0x0000000000000000000000000000000000000000)"


def pool_id(m: dict) -> str:
    enc = cast("abi-encode", "f((address,address,uint24,int24,address))", key_tuple(m))
    return cast("keccak", enc)


def price_of_sqrt(s: int, base0: bool) -> int:
    r = (s * s) >> 96
    return (r * E8) >> 96 if base0 else (E8 << 96) // r


def sqrt_of_price(p: int, base0: bool) -> int:
    ratio = ((p << 96) // E8) << 96 if base0 else ((E8 << 96) // p) << 96
    return math.isqrt(ratio)


def binance8(symbol: str) -> int:
    url = f"https://data-api.binance.vision/api/v3/ticker/price?symbol={symbol}"
    req = urllib.request.Request(url, headers={"User-Agent": "tally-aligner"})
    return round(float(json.load(urllib.request.urlopen(req, timeout=20))["price"]) * E8)


def check(symbol: str, m: dict, pid: str) -> str:
    base0 = m["base"].lower() == m["currency0"].lower()
    market8 = binance8(symbol)
    s = int(cast("call", STATE_VIEW, "getSlot0(bytes32)(uint160,int24,uint24,uint24)", pid, "--rpc-url", RPC).split()[0])
    pool8 = price_of_sqrt(s, base0)
    drift_bps = abs(pool8 - market8) * 10000 / market8
    if abs(pool8 - market8) * 10000 <= market8 * ALIGN_BPS:
        return f"{symbol} pool {pool8 / E8:.4f} binance {market8 / E8:.4f} drift {drift_bps:.1f} bps ok"
    funds = int(cast("balance", DEP["reactive"], "--rpc-url", "lasna"))
    if funds < MIN_REACTIVE_WEI:
        return (f"{symbol} pool {pool8 / E8:.4f} binance {market8 / E8:.4f} drift {drift_bps:.1f} bps SKIPPED "
                f"reactive has {funds / 1e18:.3f} lREACT, floor {MIN_REACTIVE_WEI / 1e18:g}")
    out = cast("send", DEP["mirror"], "align((address,address,uint24,int24,address),uint160)", key_tuple(m),
               str(sqrt_of_price(market8, base0)), "--rpc-url", RPC, "--gas-limit", "250000", "--json",
               "--private-key", ENV["ETH_PRIVATE_KEY"])
    r = json.loads(out)
    return (f"{symbol} pool {pool8 / E8:.4f} binance {market8 / E8:.4f} drift {drift_bps:.1f} bps ALIGNED "
            f"status {int(r['status'], 16)} gas {int(r['gasUsed'], 16)} tx {r['transactionHash']}")


def main() -> None:
    for p0 in (6_426_092_000_000, 184_585_000_000, 7_300_000_000):  # same round trip DexMath's test pins
        for b0 in (True, False):
            assert abs(price_of_sqrt(sqrt_of_price(p0, b0), b0) - p0) <= p0 // 10**7 + 1
    pids = {s: pool_id(m) for s, m in DEP["markets"].items()}
    last_report = 0.0
    while True:
        stamp = time.strftime("%Y-%m-%d %H:%M:%S")
        report = time.time() - last_report >= 60  # an "ok" line a minute per market; every alignment is logged
        for s, m in DEP["markets"].items():
            try:
                line = check(s, m, pids[s])
                if report or "ALIGNED" in line or "SKIPPED" in line:
                    print(stamp, line, flush=True)
            except Exception as err:  # one market's failure never stops the others
                print(stamp, s, "ERROR", str(err)[:300], flush=True)
        if report:
            last_report = time.time()
        if "--once" in sys.argv:
            return
        time.sleep(POLL_S)


if __name__ == "__main__":
    main()
