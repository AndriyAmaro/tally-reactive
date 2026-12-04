<div align="center">

# Tally Reactive

### Stop-loss and take-profit orders on Uniswap v4, decided by a Reactive contract and closed two to three seconds after the swap that crosses the level

[![Track: Every Second Counts](https://img.shields.io/badge/track-Every%20Second%20Counts-2457d6)](#every-loop-timed)
[![Reactive Omni: Lasna](https://img.shields.io/badge/Reactive%20Omni-Lasna-7b4dc4)](https://lasna.reactscan.net/address/0x75db007e69e8525E304AEE259fc00992e4844e62)
[![Destination: Unichain Sepolia](https://img.shields.io/badge/destination-Unichain%20Sepolia%2C%20Uniswap%20v4-ff007a)](https://sepolia.uniscan.xyz/address/0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3)
[![CI](https://github.com/AndriyAmaro/tally-reactive/actions/workflows/ci.yml/badge.svg)](https://github.com/AndriyAmaro/tally-reactive/actions/workflows/ci.yml)
[![Foundry tests: 96 passing](https://img.shields.io/badge/Foundry%20tests-96%20passing-23784a)](#tested-like-it-matters)
[![License: MIT](https://img.shields.io/badge/license-MIT-555)](LICENSE)

**[Live page](https://tally-reactive.andrifullstackdev.workers.dev/)** &nbsp;|&nbsp;
[Quickstart](#quickstart-one-loop-end-to-end) &nbsp;|&nbsp;
[One loop, three hashes](#one-loop-three-hashes) &nbsp;|&nbsp;
[Run a loop yourself](#run-a-loop-yourself) &nbsp;|&nbsp;
[Every loop, timed](#every-loop-timed) &nbsp;|&nbsp;
[What the seconds are worth](#what-the-seconds-are-worth) &nbsp;|&nbsp;
[Why Reactive Omni](#why-this-needs-reactive-omni) &nbsp;|&nbsp;
[Safety](#safety-rules-in-the-contracts) &nbsp;|&nbsp;
[History](#history-two-earlier-designs)

</div>

<br>

<table>
  <tr><td align="right"><b>2&nbsp;s&nbsp;/&nbsp;3&nbsp;s</b></td><td>median and p90 from the swap that crossed a stop or a target to the swap that closed the position, over 316 loops on the current deployment (slowest 3 s), by Unichain block timestamps; every loop has its three hashes: the crossing swap, the decision on Lasna, the closing swap</td></tr>
  <tr><td align="right"><b>5&nbsp;bps</b></td><td>what each close paid against the price the crossing swap left in the pool: the pool's 0.05% fee, and nothing for the wait</td></tr>
  <tr><td align="right"><b>70%&nbsp;/&nbsp;52%</b></td><td>of 561 real touches of an AI trading desk's stops and targets, the share where Binance still traded at the level 3 s after the touch, against 7 s, one block of Reactive's previous version (<a href="#what-the-seconds-are-worth">what the seconds are worth</a>)</td></tr>
  <tr><td align="right"><b>0</b></td><td>relays, keepers or bridges in the close path: the trigger is the pool's own <code>Swap</code> event, and the vault takes a close only from the Reactive callback proxy on behalf of this contract</td></tr>
  <tr><td align="right"><b>96</b></td><td>Foundry tests, 40 of them against the real Uniswap v4 PoolManager on a fork of Unichain Sepolia; CI on every push</td></tr>
</table>

## Check it in 10 minutes

0. **Open the [live page](https://tally-reactive.andrifullstackdev.workers.dev/).** It reads Unichain Sepolia and Reactive Lasna from your browser: the loops of the last six hours with their three hashes, whether `PoolReactive` is funded and out of debt, and all 316 loops since 2026-11-19 (source in [`site/`](site/)).
1. **One loop, three hashes** (order 9 on the vault, a LONG on BTC, 2026-11-19): the crossing swap
   [`0x740881ba…`](https://sepolia.uniscan.xyz/tx/0x740881ba337a7f7f1512c9bf7c9777696252e8f632c69690144e3b6d3091f6e9),
   the decision on Lasna [`0xc57adb16…`](https://lasna.reactscan.net/tx/0xc57adb162e3e24510ec3a283aef79214ff3576792696376fa2a1183058c1f8d1),
   the closing swap [`0xa9738722…`](https://sepolia.uniscan.xyz/tx/0xa973872277a6a0bd9440d81e67922ef6d00df0139585e4bd44c36813213807a3);
   the arming transaction and the full walk-through are in [one loop, three hashes](#one-loop-three-hashes).
2. **Contracts:** [`PoolReactive`](https://lasna.reactscan.net/address/0x75db007e69e8525E304AEE259fc00992e4844e62) on Reactive Lasna,
   [`DexVault`](https://sepolia.uniscan.xyz/address/0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3) on Unichain Sepolia, which takes a close only from the
   Reactive callback proxy `0x775c9B990ADe401060B78D0e98684eEf8d2466C1` on behalf of `PoolReactive`; the swaps happen on Uniswap v4's
   PoolManager `0x00B036B58a818B1BC34d502D3fE730Db729e62AC`, in plain pools with no hook.
3. **Time the loops yourself:** `python3 tools/pool_loops.py --span 43200` times the last 12 hours from public RPCs (standard library, no key, a few minutes);
   without `--span` it rebuilds all 316 loops since 2026-11-19 (about 25 minutes), and that run's output is in [`docs/loops.md`](docs/loops.md).
4. **Read the clock the same way for every build.** Two seconds here is two Unichain blocks of one second each, taken from block timestamps, with the
   crossing swap and the close on the same chain. A figure in seconds from a chain with 0.2 s blocks (Base) counts five times as many blocks for the same
   time: compare blocks and the chain's own timestamps, not bare seconds.
5. **Every claim next to its evidence, and what this does not show:** [`docs/CLAIMS.md`](docs/CLAIMS.md) and [what this does not show](#what-this-does-not-show)
   (the orders and the crossing swaps on these test pools are ours).

## Quickstart: one loop, end to end

The whole product in three steps, each from your own terminal, with no key in this repo:

1. **Arm a tryout order** on the vault's test stock (any wallet with a little Unichain Sepolia ETH for gas; `1` is LONG, `2` is SHORT):
   ```bash
   cast send 0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3 "tryout(bytes32,uint8)" \
     $(cast --format-bytes32-string ETHUSDT) 1 \
     --rpc-url https://sepolia.unichain.org --account <your testnet account>
   ```
   The vault sets a stop and a target 15 bps either side of the pool price.
2. **Wait for a pool swap past either level.** On these test pools that swap usually comes from our aligner, a script that checks every five minutes and swaps a pool back to Binance's price once it has drifted more than 20 bps with an order open on that market (100 bps with none), so on a quiet market the wait can be an hour or more ([where the prices come from](#what-this-does-not-show)). A Reactive contract on Lasna reads that swap, decides the close in `react()`, and the vault swaps the position out: three hashes, the crossing swap, the Lasna decision, the closing swap (one real loop, hashed in full, is [one loop, three hashes](#one-loop-three-hashes)).
3. **Time it yourself:** `python3 tools/pool_loops.py` lists every loop with those three hashes and the seconds between the crossing swap and the close, from public RPCs only (full output in [every loop, timed](#every-loop-timed)).

That is the loop the track grades. Everything below it (the AI desk, the two earlier deployments, the price aligner) feeds or precedes this loop and is context, not the close path.

## What the judges asked for, and where it is

| Asked for | Where it is |
|:--|:--|
| **Execution**: the origin, reactive and callback transactions | [one loop with all three full hashes](#one-loop-three-hashes); 316 loops since 2026-11-19, each with its three hashes, from `python3 tools/pool_loops.py` ([every loop](#every-loop-timed)); a live refused callback ([safety](#safety-rules-in-the-contracts)) |
| **Integration**: the reactive contract does the work | `react()` keeps the order book: it follows the PoolManager's `Swap` events filtered by pool id, reads the price from `sqrtPriceX96`, checks every live position stop first and requests the close; it mirrors the vault's orders and positions from the vault's own events, and opens positions for AI verdicts sealed on another chain ([how it works](#how-it-works)) |
| **Usefulness**: a real problem | a stop-loss and a take-profit on an asset you hold (`place`), on a pool that never opted in (no hook), filled two to three seconds after the crossing swap at the pool's fee; what those seconds are worth, on 561 real touches ([measured](#what-the-seconds-are-worth)) |
| **Craft**: readable code, a working demo, docs to follow | 96 tests (40 on a fork), mutation testing, CI, a public script that times every loop from chain data, [limits stated](#what-this-does-not-show), [a loop anyone can run](#run-a-loop-yourself) |
| **Every Second Counts**: a working prototype | live on Unichain Sepolia and Lasna since 2026-11-19 ([contracts](#live-on-testnet)) |
| **Every Second Counts**: latency across the full loop, and why it needs Omni | p50 2 s, p90 3 s from the crossing swap to the closing swap ([every loop](#every-loop-timed)); [why Omni](#why-this-needs-reactive-omni) |

## How it works

Three test markets, BTC, ETH and SOL against a test dollar (tUSD), are Uniswap v4 pools on Unichain Sepolia with the
0.05% fee and no hook. `DexVault` holds positions and orders in them. `PoolReactive`, on Lasna (Reactive Network's
testnet, where gas is paid in test REACT, lREACT), decides when each one closes.

```mermaid
sequenceDiagram
    autonumber
    participant W as Any wallet
    participant V as DexVault (Unichain)
    participant P as v4 PoolManager (Unichain)
    participant R as PoolReactive (Lasna)
    participant B as VerdictBoard (Base Sepolia)
    W->>V: place() or tryout(): an order with a stop and a target
    V-->>R: OrderPlaced
    Note over R: the order joins the book
    B-->>R: VerdictSealed (an AI verdict, cross-chain)
    R->>V: open() callback, which swaps in
    P-->>R: Swap(poolId, sqrtPriceX96), for every swap in the pool
    Note over R: price from sqrtPriceX96, every live position, stop first
    R->>V: close() callback
    V->>P: swap out through unlock()
    V-->>R: PositionClosed
    Note over R: position finished
```

1. **An order or a position appears.** Any wallet arms an order on the vault: `place` deposits an asset with a stop
   and a target, `tryout` arms one on the vault's own test stock. The vault emits `OrderPlaced` and `PoolReactive`
   adds the order to its book. Positions also open from AI verdicts: a LONG or SHORT verdict sealed on the
   `VerdictBoard` on Base Sepolia reaches `PoolReactive`, which applies its rules (LONG or SHORT only, no repeat, at
   most eight live per symbol, none while paused) and calls back the vault on Unichain, which opens it with a swap.
2. **Every swap in the pool.** `PoolReactive` subscribes to the PoolManager's `Swap` event with the pool id as topic
   1, one subscription per market, so it receives the swaps of its pools and no others. For each, `react()` turns
   `sqrtPriceX96` into a price and checks every live position in that market, stop first.
3. **A level crossed.** `react()` marks the position Closing and requests `DexVault.close` through the callback
   proxy, with the reason, the price and the block of the crossing swap. The vault swaps the position out through
   the PoolManager, pays the output to the order's owner (a verdict position's result stays in the vault) and emits
   `PositionClosed`.
4. **The book stays in step.** `PoolReactive` follows the vault's six events (opened, rejected, closed, ignored, order
   placed, order canceled) and confirms, finishes or drops each position from them.

Nothing off-chain sits between the crossing swap and the close: the event that triggers it is the pool's own.

## One loop, three hashes

Order 9 on the vault (`seq` 2<sup>128</sup> + 9): a LONG tryout on BTC, about 100 tUSD of tBTC with its stop and its
target 15 bps either side of the pool's price. Six transactions; the three in bold are the loop the track asks for.

| Chain | Block | UTC | Step | Transaction |
|:--|--:|:--|:--|:--|
| Unichain Sepolia | 68226796 | 09:07:04 | a wallet calls `tryout(BTCUSDT, LONG)`: stop 63,832.12 | [`0x7e839e86d8dfa378486a9ab93020cd76f7ed6e578953b54f2c2116b8f1d6d032`](https://sepolia.uniscan.xyz/tx/0x7e839e86d8dfa378486a9ab93020cd76f7ed6e578953b54f2c2116b8f1d6d032) |
| Lasna | 8722040 | 09:07:03 | `PoolReactive` adds the order to its book (`Decided`, code 13) | [`0x35a3ca2526c2f2be64a3b22100a3f9c01fb38861ac0a68b762e6c36cd6750eb0`](https://lasna.reactscan.net/tx/0x35a3ca2526c2f2be64a3b22100a3f9c01fb38861ac0a68b762e6c36cd6750eb0) |
| **Unichain Sepolia** | **68226805** | **09:07:13** | **origin**: a swap leaves the pool at 63,831.89, at the stop | [`0x740881ba337a7f7f1512c9bf7c9777696252e8f632c69690144e3b6d3091f6e9`](https://sepolia.uniscan.xyz/tx/0x740881ba337a7f7f1512c9bf7c9777696252e8f632c69690144e3b6d3091f6e9) |
| **Lasna** | **8722048** | **09:07:12** | **reactive**: `react()` reads the swap, finds the stop crossed and requests the close (`Decided`, code 2) | [`0xc57adb162e3e24510ec3a283aef79214ff3576792696376fa2a1183058c1f8d1`](https://lasna.reactscan.net/tx/0xc57adb162e3e24510ec3a283aef79214ff3576792696376fa2a1183058c1f8d1) |
| **Unichain Sepolia** | **68226807** | **09:07:15** | **callback**: the vault sells the tBTC at 63,799.65, 5.1 bps under the crossing swap's price (the fee is 5), **2 s after the crossing swap** | [`0xa973872277a6a0bd9440d81e67922ef6d00df0139585e4bd44c36813213807a3`](https://sepolia.uniscan.xyz/tx/0xa973872277a6a0bd9440d81e67922ef6d00df0139585e4bd44c36813213807a3) |
| Lasna | 8722050 | 09:07:14 | `PoolReactive` finishes the order from `PositionClosed` (`Decided`, code 10) | [`0x1976be1fadff6fd917cec53d3bcf9cec9dba469b2e63e6f91ff8e648f16004ca`](https://lasna.reactscan.net/tx/0x1976be1fadff6fd917cec53d3bcf9cec9dba469b2e63e6f91ff8e648f16004ca) |

All on 2026-11-19. Lasna's block clock reads about a second ahead of Unichain's, so a reaction can show a second
before its origin; block numbers give the order. The crossing swap was one of our aligning swaps
([where the prices come from](#what-this-does-not-show)), which is why it stopped at Binance's price, a fraction of a
basis point past the stop.

## Run a loop yourself

Any wallet with a little Unichain Sepolia ETH for gas can arm a loop on the vault's own test stock:

```bash
cast send 0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3 "tryout(bytes32,uint8)" \
  $(cast --format-bytes32-string ETHUSDT) 1 \
  --rpc-url https://sepolia.unichain.org --account <your testnet account>
```

`1` is LONG and `2` is SHORT; `BTCUSDT` and `SOLUSDT` work too. The vault sets the stop and the target 15 bps either
side of the pool's price. When a swap moves the pool past either level, the close swap pays you the output: tUSD for a
LONG, the asset for a SHORT. `python3 tools/pool_loops.py` then lists your loop with its three hashes. A market holds
four open orders at most (`OrdersFull` otherwise), shared by every wallet; our own script keeps one of them armed per
market. An order stays until it closes or its owner cancels it, so a wallet that parked four orders far from the
price would block new ones on that market; a mainnet version needs a cap per owner.

## Every loop, timed

`python3 tools/pool_loops.py` reads every `PositionClosed` of the vault from a public RPC, finds the swap that crossed
the level (the vault records its block, straight from the reactive contract's callback) and the decision on Lasna, and
times each loop by block timestamps. Standard library and public endpoints only, no key. Run on 2026-12-01:

```
316 loops: crossing swap to closing swap p50 2.0 s, p90 3 s, max 3 s; fill vs level median -10.5 bps, vs the crossing swap's price median -5.0 bps (the pool fee is 5 bps)
```

All 316 loops, each with its three hashes, are in [`docs/loops.md`](docs/loops.md). The last five:

| # | Market | Side | Level | vs level (bps) | vs crossing (bps) | Seconds | Crossing swap | Lasna decision | Closing swap |
|--:|:--|:--|:--|--:|--:|--:|:--|:--|:--|
| 312 | ETHUSDT | LONG | stop 1,700.98 | -11.5 | -5.0 | 2 | [`0x28ffcdeb…`](https://sepolia.uniscan.xyz/tx/0x28ffcdeb0e7b405a80c6e883f383a167729c0a2d8cf38d63adeca79397217865) | [`0x84dbe162…`](https://lasna.reactscan.net/tx/0x84dbe162e92c453e7b7f51bcc7d8d7ae59c9f66439340e0dbb61c7382f0fc281) | [`0x46a5d168…`](https://sepolia.uniscan.xyz/tx/0x46a5d168a7db045787d29f4c782dae29d7a5e82d2a32522de4f2caee8c89ff5b) |
| 313 | SOLUSDT | SHORT | stop 73.26 | -22.8 | -5.0 | 2 | [`0x87624bae…`](https://sepolia.uniscan.xyz/tx/0x87624bae839e97642ac020a4de4b32a0c13387f6ef8eb0ed41f5a38b390da6d9) | [`0x56ff06fd…`](https://lasna.reactscan.net/tx/0x56ff06fdbf5efb2aec04a70d0d4d98b6c975704924cbc2c799346bd749ff0c16) | [`0x41df323c…`](https://sepolia.uniscan.xyz/tx/0x41df323cbbf0c3b6fc7c9fa6e29db1a66d623ca488a668fe2811abc6461f3012) |
| 314 | BTCUSDT | SHORT | target 61,143.16 | +20.1 | -5.0 | 2 | [`0xc589393e…`](https://sepolia.uniscan.xyz/tx/0xc589393ec5dbc96662d05bee110af9d540d96bcd2e2c8eca500b8730e03f0d1f) | [`0x3f8fa33c…`](https://lasna.reactscan.net/tx/0x3f8fa33c8be7686a4d1bd1d292a5f4ede03a0041ca41517818b8a139007ca423) | [`0xc3924aab…`](https://sepolia.uniscan.xyz/tx/0xc3924aab21249497431392988810bc98eddc0e58e14075e0c3d200ef6a0a5ef5) |
| 315 | ETHUSDT | SHORT | target 1,705.54 | +8.5 | -5.0 | 2 | [`0xa7c9a2aa…`](https://sepolia.uniscan.xyz/tx/0xa7c9a2aac0d9de47b825619a49bde93fec50a6806fde58e03efb2410effbf16d) | [`0x75aa5edd…`](https://lasna.reactscan.net/tx/0x75aa5edda3446490b610cbd74a72dcb81452d3b545e139eb60c849110d82f7be) | [`0x5a192e45…`](https://sepolia.uniscan.xyz/tx/0x5a192e4526802a9315efb3410a7acf7e8c58831eb34910c9de13acb6e3bc0d2e) |
| 316 | SOLUSDT | LONG | stop 73.45 | -10.4 | -5.0 | 2 | [`0x7c8cadc4…`](https://sepolia.uniscan.xyz/tx/0x7c8cadc4a443cbac5182e2030ed5e03d2b0acc850cea42449a49a89198ff43c6) | [`0x8fd2faf5…`](https://lasna.reactscan.net/tx/0x8fd2faf5be7cde1ab69c209c1cd47c2bbe4e596e196e148367b984e18af30ba3) | [`0xa6004fe3…`](https://sepolia.uniscan.xyz/tx/0xa6004fe301c71457d97ed076f51fff918885c1f7dbdaec6ae85a74b9bc1d176a) |

- **One to three seconds, never more.** Unichain makes a block a second. The loop takes two or three (245 of 316 took
  two, 70 took three, one took one): the crossing
  swap, `react()` on Lasna about a second later, the closing swap in the next block or the one after.
- **The close costs the fee.** Against the price the crossing swap left in the pool, every close filled 5.0 to
  5.2 bps worse: the pool's 0.05% fee and at most a tenth of a basis point of price impact. Nobody else trades these
  pools, so here the wait cost nothing; on a busy pool, the seconds cost what [the next section](#what-the-seconds-are-worth) measures.
- **The rest is the crossing swap.** Against the level, fills range from -100.2 to +415.1 bps (median -10.5). The
  difference is the crossing swap itself: an aligning swap moves the pool to Binance's price in one step, so it can
  land past a level, either way. The widest came on 2026-11-20, in a falling market: the first aligning swap after
  19 hours without one moved the pools 6% to 8% at once (BTC 5.6%, SOL 6.3%, ETH 8.2%), and afterwards the
  five-minute checks found drifts of up to a percent. A pool with many small swaps crosses its levels in small steps.

## What the seconds are worth

A close that lands seconds after the touch still finds the market near the level; a late one fills wherever the market
has gone. `tools/seconds.py` replays every stop and target the AI desk set from 2026-10-17 to 2026-11-19 11:00 UTC
against Binance's one-second candles: 562 verdicts, 561 touches (177 targets, 384 stops). For each touch it finds the first second
Binance traded at the level, then reads the market 3 s later (this loop's p90), 7 s and 15 s later (a block, or a
block or two, of Reactive's previous version, about 7 s each), and at the cadences of a keeper or a cron job.

- **Touches are brief.** The price stayed at or beyond the level for a median of 8 seconds; 42% of touches lasted 5
  seconds or less. The level still traded 3 s after the touch on **70%** of them, 7 s after on **52%**, 15 s after on
  **40%**.
- **Late take-profits give the gain back.** In the worst tenth, a take-profit closed 3 s after the touch gives back
  at least 4.4% of its planned gain, 6.9% at 7 s, 9.5% at 15 s, 17.4% at a minute and 24.1% at five.

| Exit after the touch | Target: gain given back, median | worst tenth | Stop: loss beyond the plan, median | worst tenth |
|:--|--:|--:|--:|--:|
| 3 s | -0.4% | 4.4% | 1.0% | 7.9% |
| 7 s | -0.3% | 6.9% | 1.1% | 9.2% |
| 15 s | -0.7% | 9.5% | 0.9% | 12.8% |
| 1 min | 2.1% | 17.4% | -1.2% | 16.2% |
| 5 min | 4.1% | 24.1% | -3.8% | 23.9% |
| 15 min | 9.6% | 31.7% | -7.6% | 37.0% |

Shares are of the move the verdict planned (entry to target, or entry to stop); negative means the exit would have
filled better than the level. The median stop does not get worse with time, since prices often bounce off a stop, but
its bad tail grows. `python3 tools/seconds.py` reruns it from the public ledger and Binance's public candles in about a
minute, with the same cut, since the desk keeps adding verdicts. `--as-of now` takes the whole ledger: on 2026-11-24 that
was 576 verdicts and 574 touches, with the level still trading 3 s after the touch on 69%, 7 s after on 51%.

## Why this needs Reactive Omni

- **About a second to decide.** Omni runs `react()` about a second after the origin event, with instant finality, so
  a close lands two to three seconds after the crossing swap: inside the window where the level still trades on 70% of
  touches. Reactive's previous version, at about 7 s a block, would land after nearly half of them (48%) had already
  moved on.
- **No hook, and no cooperation from the pool.** A Uniswap v4 hook could close a position inside the very swap that
  crosses its level, a block sooner, but only in a pool created with that hook, paid for by every trader's swap and
  running inside it. `PoolReactive` follows pools that never opted in (the vault refuses pools with a hook): the
  decision runs on Lasna, paid by the contract, and a trader's swap carries no extra code.
- **No keeper.** A keeper bot needs a server that watches every block, a funded key, and trust that it fires and
  fires on time. Here the trigger is the pool's own event, the decision is public code, and the vault accepts a close
  from nothing but the Reactive callback proxy on behalf of this contract.
- **Across chains, with no bridge between them.** The same contract opens positions on Unichain for AI verdicts
  sealed on Base Sepolia (our Worker publishes the desk's verdicts there): one reactive contract reads both origin
  chains and calls back the destination, with no message bridge in between.

## Safety rules, in the contracts

- **Callbacks are checked twice.** `DexVault.open` and `DexVault.close` accept a call only from the Reactive callback
  proxy on Unichain Sepolia (`onlyServiceProvider`,
  [`0x775c9B990ADe401060B78D0e98684eEf8d2466C1`](https://sepolia.uniscan.xyz/address/0x775c9B990ADe401060B78D0e98684eEf8d2466C1))
  and only when the first argument, which the network fills with the reactive contract that asked, is our
  `PoolReactive` (`onlyCallbackSender`). Live: a `close()` sent straight from the deployer wallet reverted on-chain
  ([`0x6c558d869708b54a72d6c84f7d0a22e0673c07aee3fc125b769b720f63b457d7`](https://sepolia.uniscan.xyz/tx/0x6c558d869708b54a72d6c84f7d0a22e0673c07aee3fc125b769b720f63b457d7),
  block 68228697, status 0).
- **`react()` takes only what it subscribed to.** It runs only for the system contract (`onlySystem`) and routes
  each log by chain, contract and topic: the board on Base Sepolia, the PoolManager's `Swap` for a known pool id, the
  vault's six events. Anything else reverts with `UnexpectedLog`. The subscriptions already filter by chain, contract,
  topic 0 and, for swaps, the pool id, so the network does not deliver such a log; the revert is the second line, and
  tests feed it forged logs.
- **Bounded work per swap.** At most eight live verdict positions and four orders per market, so one swap's
  `react()` checks at most twelve positions. Each callback carries 600,000 gas; a close swap uses about 224,000
  ([order 9's](https://sepolia.uniscan.xyz/tx/0xa973872277a6a0bd9440d81e67922ef6d00df0139585e4bd44c36813213807a3) used 223,630).
- **Orders are checked against the pool.** The vault refuses levels on the wrong side of the pool's price and markets
  without a pool; a market must have tUSD on one side and no hook, and is set once per symbol (the vault checks) and
  once per pool (the reactive contract checks).
- **A failed close can be retried, and an order can always be withdrawn.** Pausing blocks new opens only. A close that
  cannot fill whole emits `CloseFailed`, and anyone can retry it (`retryClose`); a callback delivered twice closes once
  (`CloseIgnored`). The vault reports business problems as events instead of reverting, so the reactive contract
  learns how every callback ended; a failed close stays Closing on Lasna until a retry closes it. What the contracts cannot repair is a message that never arrives: on 2026-11-23 the
  close callback for order 57 and the open callback for verdict 876 never reached the vault, and orders 11 and 12 were
  never registered on Lasna. Canceling an order clears it on both sides, so on 2026-11-24 we cancelled 11, 12 and 57,
  and `tools/tryout_keeper.py` now cancels and re-arms any of its orders still open after four hours. Verdict 876 still
  holds one of SOL's eight verdict slots on Lasna.
- **An order is its owner's.** Only the owner can cancel it, a deposit goes back on cancel, and a close pays the
  owner, never the vault.

## What this does not show

- **The prices are ours to move.** The pools and their liquidity are ours: tBTC, tETH, tSOL and tUSD are test tokens
  only the deployer can mint, so no other wallet holds enough to move a pool, and every crossing so far came from our
  own swaps. `tools/align_pools.py` reads Binance's price every five minutes and swaps a pool to it through
  `PoolMirror` past 20 bps of drift while an order is open on that market (or a desk position anywhere), and past
  100 bps while nothing is; `tools/tryout_keeper.py` holds a pool to 20 bps right before arming an order on it. It picks
  no outcome: it moves the pool to the market's price, and whether that crosses a level is decided on Lasna, from the
  swap. On a real pool, traders' swaps do this job.
- **So the loops measure the loop:** the seconds from a crossing swap to the close and what the close costs, not how
  deep a real market is.
- **The orders are ours too, so far.** `tools/tryout_keeper.py` keeps one tryout armed per market, re-armed at most every two
  hours (two, re-armed every two minutes, during the runs through 2026-11-20 that produced 33 of these 316 loops), so the loop runs often enough to give a distribution; `tryout` is open to [any wallet](#run-a-loop-yourself).
- **The seconds study is off-chain**, on the AI desk's own levels and Binance's candles.

## Funding through judging

Every event `react()` handles costs `PoolReactive` about 0.012 lREACT on Lasna: each swap in a followed pool
(aligning or closing), each order armed, each close confirmed. A loop is about four of them. Measured on 2026-11-19, the aligner at 20 bps spent about 0.16 lREACT an hour on a volatile evening. The deployer tops the contract up from the public faucet, 0.05 Sepolia ETH a day, which bridges to about 5 lREACT, and keeps a reserve on Lasna for judging. On 2026-11-19 our own aligner ran the contract into debt for about six hours; since then `tools/align_pools.py` and `tools/tryout_keeper.py` stand down while it holds less than 0.3 lREACT, so our own scripts can no longer run it dry. In the 24 hours to 2026-12-04, with larger swings, aligning every pool at 20 bps cost about 8 lREACT, more than the faucet gives, much of it on swaps with no order open; since that day those wait for 100 bps. Replayed on the Binance prices logged on 12-03 and 12-04, the new rule makes about 143 aligning swaps a day where the old one made about 443. The balance
and the debt are public:

```bash
cast balance 0x75db007e69e8525E304AEE259fc00992e4844e62 --rpc-url https://lasna-rpc.rnk.dev/ --ether
cast call 0x8888888888888888888888888888888888888888 "debts(address)(uint256)" \
  0x75db007e69e8525E304AEE259fc00992e4844e62 --rpc-url https://lasna-rpc.rnk.dev/
```

## Tested like it matters

- **96 Foundry tests.** [`test/LoopSim.sol`](test/LoopSim.sol) runs an Omni loop inside Foundry: it records
  subscriptions, delivers subscribed events to `react()` and callbacks through the proxy with the first argument set
  to the reactive contract, the way the network does (the official test library is not migrated to Omni yet; any
  Omni project can copy it). 40 tests run against the real Uniswap v4 PoolManager on a fork of Unichain Sepolia: 26
  drive the pool-driven loop through LoopSim (closes on pool swaps, opens priced on the pool's last swap, the open's
  own swap not closing it, unknown pools and forged logs refused, tryouts, orders, cancels, caps, duplicate verdicts,
  the decisions of a close and of a full market) and 14 the vault's swaps. 56 run locally, with no fork: 38 drive the
  paper loop through LoopSim, 10 the latency probe ([`src/probe/`](src/probe)) and 8 the price math (`DexMath`). CI
  runs both on every push.
- **Mutation testing.** [`tools/mutate.py`](tools/mutate.py) breaks one thing at a time (a comparison flipped, a sign
  swapped, a condition negated, a guard disabled) and checks that a test fails. The paper contracts: 135 of 135
  killed ([`docs/mutation.txt`](docs/mutation.txt)). The swap contracts as first deployed (v3-DEX, 2026-11-17): 89 of
  96 ([`docs/mutation-dex.txt`](docs/mutation-dex.txt)), the other 7 equivalent (a zero amount that is a no-op, an
  amount that cannot be zero, a zero fill that only a failed swap reports). The pool loop (`PoolReactive` and `DexVault`, fork tests
  on): 163 of 167 killed ([`docs/mutation-pool.txt`](docs/mutation-pool.txt)), the other 4 equivalent (a sequence
  number no position has, a zero fill that only a failed swap reports, an amount that cannot be zero). Its first
  run killed 143; each survivor then got a test (11 new) or was shown equivalent.

## Live on testnet

| Contract | Chain | Address |
|:--|:--|:--|
| `PoolReactive` | Reactive Lasna | [`0x75db007e69e8525E304AEE259fc00992e4844e62`](https://lasna.reactscan.net/address/0x75db007e69e8525E304AEE259fc00992e4844e62) |
| `DexVault` | Unichain Sepolia | [`0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3`](https://sepolia.uniscan.xyz/address/0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3) |
| Uniswap v4 `PoolManager` | Unichain Sepolia | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://sepolia.uniscan.xyz/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Reactive callback proxy | Unichain Sepolia | [`0x775c9B990ADe401060B78D0e98684eEf8d2466C1`](https://sepolia.uniscan.xyz/address/0x775c9B990ADe401060B78D0e98684eEf8d2466C1) |
| `PoolMirror` (aligning swaps) | Unichain Sepolia | [`0x4Da9Eb1087ed30DFfAdE2dbD7B6fA0e4eE59CCA9`](https://sepolia.uniscan.xyz/address/0x4Da9Eb1087ed30DFfAdE2dbD7B6fA0e4eE59CCA9) |
| tUSD, tBTC, tETH, tSOL | Unichain Sepolia | [`0xEb9f738d…`](https://sepolia.uniscan.xyz/address/0xEb9f738d6d43A2E7ab4d289fB70836B127DDd395), [`0xe9A36B7C…`](https://sepolia.uniscan.xyz/address/0xe9A36B7C3695F1E0b0dbe017F206c11170463B38), [`0xc9aC254f…`](https://sepolia.uniscan.xyz/address/0xc9aC254f40055DB14b907Df608Ee6F8f8532242e), [`0xDb7e456E…`](https://sepolia.uniscan.xyz/address/0xDb7e456ECf8b29dA57A14C72bB4e7b8CE884c169) |
| `VerdictBoard` (AI verdicts) | Base Sepolia | [`0x3bd9c1D3A048aAa726bAB7AAEc6ca7FC8cCb1594`](https://sepolia.basescan.org/address/0x3bd9c1D3A048aAa726bAB7AAEc6ca7FC8cCb1594) |

Every address, with the pools' keys, is in [`deployments/v4pool.json`](deployments/v4pool.json).

## History: two earlier designs

The pool-driven loop is the third design. The earlier two, paper positions (deployed as v1, v2 and v3; v2 has the
loops) and v3-DEX, are still on-chain with their own records, and every loop belongs to exactly one design:

| Deployment | What drives the close | Loops | Where |
|:--|:--|:--|:--|
| **v4-pool (current)**, since 2026-11-19 | the pool's own `Swap` event | 316 | this README, [`deployments/v4pool.json`](deployments/v4pool.json) |
| v3-DEX, 2026-11-17 to 2026-11-19 | Binance price ranges our Worker sent to Base Sepolia | 2 AI-verdict loops: 858 (SOL LONG, stop) and 860 (ETH SHORT, target), 2 s and 3 s from the Base event to the swap | [`deployments/v3dex.json`](deployments/v3dex.json) |
| v2 paper, since 2026-11-12 | the same price ranges, closing paper positions at Binance's prices | 20 (11 opens, 9 closes; 5.5 s median from Binance's trade to the close) | [`docs/paper-v2.md`](docs/paper-v2.md) and the [live proof page](https://tally-reactive-bridge.andrifullstackdev.workers.dev/) |

- **v2** proved the loop on real prices with paper money. [`docs/paper-v2.md`](docs/paper-v2.md) keeps its README,
  with its proof page and its audit of every price range against Binance; it keeps running.
- **v3-DEX** made every close a real swap, but a relay we run still decided when a price arrived, so the critical
  second lived off-chain. The pool-driven loop removes the relay. v3-DEX is paused, with one position (862) still
  open.
- **The AI desk stays as one input.** [Tally Desk](https://github.com/AndriyAmaro/tally-desk), an autonomous
  paper-trading agent, seals its verdicts to the board on Base Sepolia, and `PoolReactive` opens a position on
  Unichain for each LONG or SHORT one. Eleven of its verdicts have opened positions on this vault and closed, each two to three seconds after the swap that crossed: four at their targets, seven at their stops. The first three, SHORT on BTC, ETH and SOL, closed at their targets on 2026-11-20 ([BTC](https://sepolia.uniscan.xyz/tx/0x4921464b87b1496b7abfcdd2b0d96457a1171ea84e2da1e3bff0a51b3982c65e), [ETH](https://sepolia.uniscan.xyz/tx/0xbf98a365269636a879b63dc2339d0a46662cd7a0e0e7d4981614912edd2fc422), [SOL](https://sepolia.uniscan.xyz/tx/0xa4466ce98dafadb7bc575bbc9ecb0360422374cc419bc2e603a0191afa96da9f)).

## Reproduce

```bash
git clone --recurse-submodules https://github.com/AndriyAmaro/tally-reactive && cd tally-reactive
forge test                                              # 56 local tests; the fork tests skip without DEX_FORK
DEX_FORK=1 forge test --match-path 'test/*.fork.t.sol'  # 40 tests against the real Uniswap v4 PoolManager
python3 tools/pool_loops.py                             # every pool-driven loop, timed, with its three hashes
python3 tools/seconds.py                                # every stop and target the desk set, against Binance's 1 s candles
DEX_FORK=1 python3 tools/mutate.py src/PoolReactive.sol src/DexVault.sol   # mutation testing (on a copy: it rewrites files)
python3 tools/trace.py 842                              # a paper-deployment loop through both chains
python3 tools/audit_ranges.py                           # the paper deployment's price ranges against Binance
```

`api.binance.com` refuses US addresses; the Python tools then read the same candles from Binance's public market-data
mirror (`data-api.binance.vision`).

Deploy your own: `script/deploy-v3dex.sh pools` creates the test tokens, the mirror and one v4 pool per symbol at
Binance's price, and writes them to `deployments/v3dex.json`; then `script/deploy-v3dex.sh poolloop` deploys
`PoolReactive` on Lasna and `DexVault` on Unichain Sepolia on top of those pools, adds the markets and wires the two.
It needs Foundry and a testnet key file (`KEY_FILE`, JSON `{"data": {"private_key": "0x..."}}`, never printed) with
test gas on Lasna and Unichain Sepolia.

## Repository map

| Path | What it is |
|:--|:--|
| `src/PoolReactive.sol` | the reactive contract on Lasna: the order book, closes on pool swaps, opens on AI verdicts |
| `src/DexVault.sol` | the callback contract on Unichain: positions and orders as real Uniswap v4 swaps |
| `src/dex/` | the v4 interfaces, `DexMath` (prices from `sqrtPriceX96`), `PoolMirror` (aligning swaps), `TestToken` |
| `src/Verdicts.sol` | the shared rules: levels, the stop-first check, results |
| `src/TallyReactive.sol`, `src/PaperVault.sol`, `src/PriceFeed.sol`, `src/VerdictBoard.sol` | the paper deployment (v2), and the board the AI verdicts still enter through |
| `src/probe/` | the latency probe: a minimal origin, reactive and receiver for timing one Omni hop |
| `test/` | Foundry tests, the fork tests and the loop simulator |
| `script/` | deployment: `deploy-v3dex.sh` (pools, then the pool loop) and the earlier deployments' scripts |
| `tools/` | `pool_loops.py` (every loop, timed), `seconds.py` (what the seconds are worth), `align_pools.py` and `tryout_keeper.py` (the scripts behind the crossings and the orders), `mutate.py`, and the paper deployment's `trace.py` and `audit_ranges.py` |
| `services/bridge-worker/` | the Cloudflare Worker that publishes the AI desk's verdicts (and v2's price ranges) |
| `site/` | the live page: static files that read the chains from the browser, deployed as a Cloudflare Worker with assets (`build_data.py` makes its snapshot from `docs/loops.md`) |
| `deployments/`, `bench/`, `docs/` | addresses of every deployment, measured loops, the paper deployment's README and figures |

## Disclosure

Built by Andri Amaro with the help of an AI coding agent. Tally Desk, the decision source, is an earlier project used
as a dependency, which the rules allow; everything in this repository was written during the buildathon.

License: [MIT](LICENSE).
