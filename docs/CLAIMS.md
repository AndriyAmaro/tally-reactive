# Claims and where to check them

Every number in the README and in the submission, next to the file or command that produces it. Anything that rests on a choice of ours is marked.

| Claim | Evidence | How to check |
|:--|:--|:--|
| 316 loops since 2026-11-19, p50 2 s, p90 3 s, slowest 3 s (246 took 2 s or less) | every loop with its crossing swap, Lasna decision and closing swap in [`loops.md`](loops.md) | `python3 tools/pool_loops.py` (all loops, about 25 minutes) or `--span 43200` (last 12 hours); public RPCs only |
| The seconds are Unichain block timestamps, crossing swap to closing swap, same chain | `timestamp()` and `loops()` in [`tools/pool_loops.py`](../tools/pool_loops.py) | read the script; open any row's two Unichain hashes and compare their block times |
| The close path has no relay, keeper or bridge | `PoolReactive` subscribes to the pool's own `Swap` event; `DexVault` takes a close only from the Reactive callback proxy on behalf of `PoolReactive` | [`src/PoolReactive.sol`](../src/PoolReactive.sol), [`src/DexVault.sol`](../src/DexVault.sol), `deployments/v4pool.json`; the tests that refuse any other caller are in `test/` |
| A close pays the pool fee and nothing for the wait (5.0 to 5.2 bps against the crossing swap's price) | the "vs crossing" column of [`loops.md`](loops.md); pool fee 500 (0.05%) in `deployments/v4pool.json` | `python3 tools/pool_loops.py` prints the median |
| 96 Foundry tests, 40 of them against the real Uniswap v4 PoolManager on a fork | the test files in `test/` | `forge test` (56 local) and `DEX_FORK=1 forge test --match-path 'test/*.fork.t.sol'` (40 on a fork of Unichain Sepolia) |
| Mutation testing: 163 of 167 mutants killed on the current contracts, the other 4 equivalent | [`mutation-pool.txt`](mutation-pool.txt) (earlier swap contracts: [`mutation-dex.txt`](mutation-dex.txt)) | `DEX_FORK=1 python3 tools/mutate.py src/PoolReactive.sol src/DexVault.sol` (it rewrites files: run it on a copy) |
| 70% of 561 real touches of an AI desk's stops and targets were still trading 3 s after the touch, 52% after 7 s | `tools/seconds.py` | `python3 tools/seconds.py`; this study is off-chain, on the desk's own levels and Binance's one-second candles |
| A refused callback, live | the "safety" section of the README | open the hash given there |

## What rests on a choice of ours

- **The orders are ours.** `tools/tryout_keeper.py` keeps one tryout order armed per market; the vault's `tryout` is open to any wallet.
- **The crossing swaps are ours.** On these test pools the swap that crosses a level comes from `tools/align_pools.py`, which moves a pool back to Binance's
  price once it has drifted more than 20 bps, checking every five minutes. The script picks no outcome, and whether a swap crosses a level is decided on Lasna, from the swap.
- **Testnet.** Unichain Sepolia pools with test tokens, Reactive Lasna with test REACT; nobody else trades these pools, so a close here costs only the fee, and a busy pool would cost more.
- **No keeper baseline on the same pool.** The cost of waiting is measured off-chain (the `seconds.py` row above), not by racing a keeper against the loop.
