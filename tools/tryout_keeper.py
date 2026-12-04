#!/usr/bin/env python3
"""Keeps KEEP tryout orders armed per market on the v4-pool vault, alternating LONG and SHORT, so the pool-driven loop
gets enough runs to report a distribution. It only ARMS orders (what any wallet can do); every close still comes from
a swap in the pool, decided on Lasna. The key goes to cast through --private-key and is never printed.
  python3 tools/tryout_keeper.py           # forever
  python3 tools/tryout_keeper.py --once
"""
import json
import os
import subprocess
import sys
import time
from pathlib import Path

import align_pools

CAST =str(Path.home() / ".foundry/bin/cast")
REPO = Path(__file__).resolve().parent.parent
DEP = json.loads((REPO / "deployments/v4pool.json").read_text())
EVERY_S = 7200  # each market re-armed at most every two hours: every loop costs the reactive contract about 4 reacts
KEEP = 1  # 2 holds one LONG and one SHORT, so a move past 15 bps either way closes both
# below this the reactive contract would run into debt with the system contract and stop deciding: no arming then
MIN_REACTIVE_WEI = 3 * 10**17
# with an order open, an aligning swap moves its pool at least 20 bps, past a 15 bps level, so it closes within the hour;
# one still open after this lost an event or a callback on the way (seen 2026-11-23) and is cancelled, then re-armed
STALE_S = 4 * 3600
ORDER_SEQ_BASE = 1 << 128
POSITION = "positions(uint256)(bytes32,uint8,bool,uint8,uint256,uint256,uint256,uint256,uint256,uint256,uint256)"


def _key() -> str:
    """The testnet key, from the same file script/common.sh reads (KEY_FILE overrides it); never printed."""
    d = json.loads(Path(os.environ.get("KEY_FILE", Path.home() / ".config/tally-reactive/deployer.json")).read_text())["data"]
    return (d[0] if isinstance(d, list) else d)["private_key"]


KEY = _key()


def cast(*args: str) -> str:
    out = subprocess.run([CAST, *args], capture_output=True, text=True, cwd=REPO, timeout=120)
    if out.returncode != 0:
        raise RuntimeError((out.stderr or out.stdout).replace(KEY, "<key>").strip()[-300:])
    return out.stdout.strip()


def our_open_orders(b32: str, want: int) -> list[int]:
    """Up to `want` of the deployer's orders on one market still open on the vault, newest first."""
    me = cast("wallet", "address", "--private-key", KEY).lower()
    n = int(cast("call", DEP["vault"], "orderCount()(uint256)", "--rpc-url", "unichain_sepolia").split()[0])
    found = []
    for seq in range(ORDER_SEQ_BASE + n, ORDER_SEQ_BASE, -1):
        if len(found) >= want:
            break
        p = [line.split()[0] for line in cast("call", DEP["vault"], POSITION, str(seq), "--rpc-url", "unichain_sepolia").splitlines()]
        if p[0].lower() != b32.lower() or p[2] != "false":
            continue
        owner = cast("call", DEP["vault"], "orders(uint256)(address,bool)", str(seq), "--rpc-url", "unichain_sepolia").split()[0]
        if owner.lower() == me:
            found.append(seq)
    return found


def cancel_stale(stamp: str, s: str, b32: str, live: int) -> int:
    """Cancels the deployer's open orders on a market that saw no close for STALE_S; returns how many are left live."""
    for seq in our_open_orders(b32, live):
        out = cast("send", DEP["vault"], "cancel(uint256)", str(seq), "--rpc-url", "unichain_sepolia", "--private-key", KEY)
        tx = next((l.split()[-1] for l in out.splitlines() if l.startswith("transactionHash")), "?")
        print(stamp, s, "cancelled stale order", seq - ORDER_SEQ_BASE, tx, flush=True)
        live -= 1
        time.sleep(4)  # same nonce lag as arming
    return live


def main() -> None:
    side = {s: 1 for s in DEP["markets"]}
    free = {s: time.time() for s in DEP["markets"]}  # last time each market had room for a new order
    while True:
        stamp = time.strftime("%Y-%m-%d %H:%M:%S")
        try:
            funds = int(cast("balance", DEP["reactive"], "--rpc-url", "lasna"))
        except Exception as err:
            funds = 0
            print(stamp, "ERROR reading the reactive balance", str(err)[:300], flush=True)
        for s in DEP["markets"] if funds >= MIN_REACTIVE_WEI else ():
            try:
                b32 = cast("--format-bytes32-string", s)
                live = int(cast("call", DEP["vault"], "liveOrders(bytes32)(uint256)", b32, "--rpc-url", "unichain_sepolia").split()[0])
                if live < KEEP:
                    free[s] = time.time()
                elif time.time() - free[s] > STALE_S:
                    live = cancel_stale(stamp, s, b32, live)
                    free[s] = time.time()
                if live < KEEP:  # arm at a fresh price: the aligner lets an idle pool drift further than the levels
                    try:
                        m = align_pools.DEP["markets"][s]
                        print(stamp, align_pools.check(s, m, align_pools.pool_id(m), arming=True), flush=True)
                        time.sleep(4)
                    except Exception as err:  # a stale price still gives a loop; a skipped arming costs two hours
                        print(stamp, s, "ERROR aligning before arming", str(err)[:300], flush=True)
                for _ in range(KEEP - live):
                    out = cast("send", DEP["vault"], "tryout(bytes32,uint8)", b32, str(side[s]), "--rpc-url",
                               "unichain_sepolia", "--private-key", KEY)
                    tx = next((l.split()[-1] for l in out.splitlines() if l.startswith("transactionHash")), "?")
                    print(stamp, s, "armed", "LONG" if side[s] == 1 else "SHORT", tx, flush=True)
                    side[s] = 3 - side[s]
                    time.sleep(4)  # a load-balanced RPC can lag one nonce behind
            except Exception as err:  # one market's failure never stops the others
                print(stamp, s, "ERROR", str(err)[:300], flush=True)
        if funds < MIN_REACTIVE_WEI:
            print(stamp, f"SKIPPED reactive has {funds / 1e18:.3f} lREACT, floor {MIN_REACTIVE_WEI / 1e18:g}", flush=True)
        if "--once" in sys.argv:
            return
        time.sleep(EVERY_S)


if __name__ == "__main__":
    main()
