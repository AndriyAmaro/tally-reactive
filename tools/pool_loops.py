#!/usr/bin/env python3
"""Every closed loop of the pool-driven deployment, timed and priced from public chain data only.

For each position or order the vault closed: the Unichain block of the pool swap that crossed the level (the vault
records it as triggerBlock, straight from the reactive contract's callback), the block of the closing swap, the
seconds between the two by block timestamps, the price that swap left the pool at, the level, and the fill against
the level and against the crossing swap's price in basis points. Nothing is read from the bridge or from this team's servers.

  python3 tools/pool_loops.py                 # table and summary
  python3 tools/pool_loops.py --json out.json # also writes every loop as JSON
"""
import argparse
import json
import shutil
import statistics
import subprocess
import time
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CAST = shutil.which("cast") or str(Path.home() / ".foundry/bin/cast")
RPC = "https://sepolia.unichain.org"  # caps eth_getLogs at 1,000 blocks, but keeps the history publicnode prunes
LASNA = "https://lasna-rpc.rnk.dev/"  # caps eth_getLogs at 1,000 blocks
DEP = json.loads((ROOT / "deployments/v4pool.json").read_text())
E8 = 10**8
ORDER_SEQ_BASE = 1 << 128
STOP, TARGET, LONG = 1, 2, 1


def cast(*args: str) -> str:
    return subprocess.run([CAST, *args], capture_output=True, text=True, check=True, cwd=ROOT).stdout.strip()


def topic(signature: str) -> str:
    return cast("keccak", signature)


CLOSED = topic("PositionClosed(uint256,bytes32,uint8,uint256,uint256,int256,uint256,uint256)")
SWAP = topic("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)")


def logs(address: str, first: int, last: int, *topics: str) -> list[dict]:
    from concurrent.futures import ThreadPoolExecutor

    def chunk(lo: int) -> list[dict]:
        for attempt in range(6):  # the official RPC rate-limits parallel calls: back off and ask again
            try:
                return json.loads(cast("logs", "--rpc-url", RPC, "--address", address, "--from-block", str(lo),
                                       "--to-block", str(min(lo + 999, last)), "--json", *topics))
            except subprocess.CalledProcessError:
                if attempt == 5:
                    raise
                time.sleep(2 ** attempt)

    with ThreadPoolExecutor(4) as ex:
        return [lg for part in ex.map(chunk, range(first, last + 1, 1000)) for lg in part]


def words(data: str) -> list[int]:
    h = data[2:]
    return [int(h[i:i + 64], 16) for i in range(0, len(h), 64)]


def signed(x: int) -> int:
    return x - (1 << 256) if x >= 1 << 255 else x


_ts: dict[int, int] = {}


def timestamp(block: int) -> int:
    if block not in _ts:
        _ts[block] = int(cast("block", str(block), "-f", "timestamp", "--rpc-url", RPC))
    return _ts[block]


def edge_bps(side: int, reason: int, fill: int, level: int) -> float:
    """Distance from the level in the holder's favor: positive is better than the level, negative worse."""
    sells = (side == LONG)  # a long exits by selling, a short by buying back, at either level
    return (fill - level if sells else level - fill) * 10_000 / level


def decisions(span_s: int) -> dict[int, str]:
    """seq -> the Lasna transaction where the reactive contract decided its close (Decided with what 2 or 3)."""
    from concurrent.futures import ThreadPoolExecutor
    head = int(cast("block-number", "--rpc-url", LASNA))
    first = head - span_s  # Lasna makes about one block a second, so this reaches at least span_s back
    decided = topic("Decided(uint256,bytes32,uint8,uint256)")

    def chunk(lo: int) -> list[dict]:
        for attempt in range(6):  # back off and ask again, as logs() does
            try:
                return json.loads(cast("logs", "--rpc-url", LASNA, "--address", DEP["reactive"], "--from-block", str(lo),
                                       "--to-block", str(min(lo + 999, head)), "--json", decided))
            except subprocess.CalledProcessError:
                if attempt == 5:
                    raise
                time.sleep(2 ** attempt)

    with ThreadPoolExecutor(8) as ex:
        found = [lg for part in ex.map(chunk, range(first, head + 1, 1000)) for lg in part]
    return {int(lg["topics"][1], 16): lg["transactionHash"] for lg in found if int(lg["topics"][3], 16) in (2, 3)}


def loops(span: int) -> list[dict]:
    head = int(cast("block-number", "--rpc-url", RPC))
    pool_of = {}
    for sym, m in DEP["markets"].items():
        key = f"({m['currency0']},{m['currency1']},{DEP['fee']},{DEP['tick_spacing']},0x0000000000000000000000000000000000000000)"
        pool_of[sym] = cast("keccak", cast("abi-encode", "f((address,address,uint24,int24,address))", key))
    out = []
    closes = logs(DEP["vault"], head - span, head, CLOSED)
    lasna = decisions(timestamp(head) - timestamp(int(closes[0]["blockNumber"], 16)) + 600) if closes else {}
    for lg in closes:
        seq = int(lg["topics"][1], 16)
        sym = bytes.fromhex(lg["topics"][2][2:]).rstrip(b"\0").decode()
        reason, exit_, trigger, pnl, trigger_block, closed_block = words(lg["data"])
        pos = words(cast("call", DEP["vault"], "positions(uint256)", str(seq), "--rpc-url", RPC))
        side, stop, target = pos[1], pos[5], pos[6]
        level = stop if reason == STOP else target
        crossing = logs(DEP["pool_manager"], trigger_block, trigger_block, SWAP, pool_of[sym])
        out.append({
            "seq": seq, "kind": "order" if seq >= ORDER_SEQ_BASE else "verdict", "symbol": sym,
            "side": "LONG" if side == LONG else "SHORT", "reason": "stop" if reason == STOP else "target",
            "level": level / E8, "pool_price_at_trigger": trigger / E8, "fill": exit_ / E8,
            "fill_vs_level_bps": round(edge_bps(side, reason, exit_, level), 1),
            # the same distance from the price the crossing swap left: what the close itself cost, the pool fee included
            "fill_vs_crossing_bps": round(edge_bps(side, reason, exit_, trigger), 1),
            "pnl_tusd": signed(pnl) / E8 if seq < ORDER_SEQ_BASE else None,
            "trigger_block": trigger_block, "close_block": closed_block,
            "seconds": timestamp(closed_block) - timestamp(trigger_block),
            "crossing_swap_tx": crossing[0]["transactionHash"] if crossing else None,
            "lasna_decision_tx": lasna.get(seq),
            "close_tx": lg["transactionHash"],
        })
    return out


def main() -> None:
    # a long sold above its stop, and a short bought back above its target, are on opposite sides of the level
    assert edge_bps(LONG, STOP, 101, 100) == 100.0 and edge_bps(2, TARGET, 101, 100) == -100.0
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--span", type=int, help="blocks back from the head to scan (1 s blocks); default: since the deployment")
    ap.add_argument("--json")
    a = ap.parse_args()
    # a fixed default would drop the first loops as the head moves on; an hour of margin covers the deploy itself
    deployed = datetime.fromisoformat(DEP["deployed_at"].replace("Z", "+00:00")).timestamp()
    rows = loops(a.span or int(time.time() - deployed) + 3600)
    for r in rows:
        print(f"{r['kind']:7} {r['symbol']:8} {r['side']:5} {r['reason']:6} level {r['level']:<12} fill {r['fill']:<12} "
              f"{r['fill_vs_level_bps']:+6.1f} bps (vs crossing {r['fill_vs_crossing_bps']:+5.1f})  {r['seconds']} s  crossing {r['crossing_swap_tx']}  "
              f"lasna {r['lasna_decision_tx']}  close {r['close_tx']}")
    if rows:
        secs = sorted(r["seconds"] for r in rows)
        p90 = secs[min(len(secs) - 1, round(0.9 * (len(secs) - 1)))]
        print(f"\n{len(rows)} loops: crossing swap to closing swap p50 {statistics.median(secs)} s, p90 {p90} s, "
              f"max {secs[-1]} s; fill vs level median {statistics.median(r['fill_vs_level_bps'] for r in rows):+.1f} bps, "
              f"vs the crossing swap's price median {statistics.median(r['fill_vs_crossing_bps'] for r in rows):+.1f} bps "
              f"(the pool fee is {DEP['fee'] / 100:g} bps)")
    if a.json:
        Path(a.json).write_text(json.dumps(rows, indent=1))


if __name__ == "__main__":
    main()
