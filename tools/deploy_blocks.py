#!/usr/bin/env python3
"""Record in deployments/<net>.json the block where the board (destination) and the reactive contract (Lasna)
were deployed, so log queries start there instead of at genesis. Binary search on eth_getCode inside a recent
window, because public RPCs keep no state for old blocks.

  python3 tools/deploy_blocks.py [--net base_sepolia]
"""
import argparse
import json
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RPC = {"base_sepolia": "https://sepolia.base.org", "lasna": "https://lasna-rpc.rnk.dev/"}


def rpc(url: str, method: str, params: list):
    req = urllib.request.Request(url, headers={"Content-Type": "application/json", "User-Agent": "tally-reactive/0.1"},
                                 data=json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode())
    body = json.load(urllib.request.urlopen(req, timeout=30))
    if "error" in body:
        raise RuntimeError(f"{method}: {body['error']}")
    return body["result"]


def has_code(url: str, address: str, block: int) -> bool:
    return rpc(url, "eth_getCode", [address, hex(block)]) not in ("0x", "")


def deploy_block(url: str, address: str, window: int) -> int:
    hi = int(rpc(url, "eth_blockNumber", []), 16)
    lo = hi - window
    if has_code(url, address, lo):
        raise SystemExit(f"{address} already existed {window} blocks ago: widen the window")
    while lo < hi:
        mid = (lo + hi) // 2
        if has_code(url, address, mid):
            hi = mid
        else:
            lo = mid + 1
    return lo


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--net", default="base_sepolia")
    ap.add_argument("--window", type=int, default=100_000, help="blocks to look back on the destination chain")
    args = ap.parse_args()
    path = ROOT / f"deployments/{args.net}.json"
    dep = json.loads(path.read_text())
    dep["from_block"] = deploy_block(RPC[args.net], dep["board"], args.window)
    dep["lasna_from_block"] = deploy_block(RPC["lasna"], dep["reactive"], args.window // 4)
    path.write_text(json.dumps(dep, indent=1) + "\n")
    print(f"{args.net} from_block {dep['from_block']}, lasna_from_block {dep['lasna_from_block']}")


if __name__ == "__main__":
    main()
