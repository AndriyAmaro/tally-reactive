<div align="center">

# Tally Reactive

### Stop-loss and take-profit orders on Uniswap v4, decided by a Reactive contract and closed two to three seconds after the swap that crosses the level

[![Track: Every Second Counts](https://img.shields.io/badge/track-Every%20Second%20Counts-2457d6)](#every-loop-timed)
[![Reactive Omni: Lasna](https://img.shields.io/badge/Reactive%20Omni-Lasna-7b4dc4)](https://lasna.reactscan.net/address/0x75db007e69e8525E304AEE259fc00992e4844e62)
[![Destination: Unichain Sepolia](https://img.shields.io/badge/destination-Unichain%20Sepolia%2C%20Uniswap%20v4-ff007a)](https://sepolia.uniscan.xyz/address/0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3)
[![CI](https://github.com/AndriyAmaro/tally-reactive/actions/workflows/ci.yml/badge.svg)](https://github.com/AndriyAmaro/tally-reactive/actions/workflows/ci.yml)
[![Foundry tests: 96 passing](https://img.shields.io/badge/Foundry%20tests-96%20passing-23784a)](#tested-like-it-matters)
[![License: MIT](https://img.shields.io/badge/license-MIT-555)](LICENSE)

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
  <tr><td align="right"><b>2&nbsp;s&nbsp;/&nbsp;3&nbsp;s</b></td><td>median and p90 from the swap that crossed a stop or a target to the swap that closed the position, over 35 loops on the current deployment (slowest 3 s), by Unichain block timestamps; every loop has its three hashes: the crossing swap, the decision on Lasna, the closing swap</td></tr>
  <tr><td align="right"><b>5&nbsp;bps</b></td><td>what each close paid against the price the crossing swap left in the pool: the pool's 0.05% fee, and nothing for the wait</td></tr>
  <tr><td align="right"><b>70%&nbsp;/&nbsp;52%</b></td><td>of 561 real touches of an AI desk's stops and targets, the share where Binance still traded at the level 3 s after the touch, against 7 s, one block of Reactive's previous version (<a href="#what-the-seconds-are-worth">what the seconds are worth</a>)</td></tr>
  <tr><td align="right"><b>0</b></td><td>relays, keepers or bridges in the close path: the trigger is the pool's own <code>Swap</code> event, and the vault takes a close only from the Reactive callback proxy on behalf of this contract</td></tr>
  <tr><td align="right"><b>96</b></td><td>Foundry tests, 40 of them against the real Uniswap v4 PoolManager on a fork of Unichain Sepolia; CI on every push</td></tr>
</table>

## Quickstart: one loop, end to end

The whole product in three steps, each from your own terminal, no key in this repo and no server of ours:

1. **Arm a tryout order** on the vault's test stock (any wallet with a little Unichain Sepolia ETH for gas; `1` is LONG, `2` is SHORT):
   ```bash
   cast send 0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3 "tryout(bytes32,uint8)" \
     $(cast --format-bytes32-string ETHUSDT) 1 \
     --rpc-url https://sepolia.unichain.org --account <your testnet account>
   ```
   The vault sets a stop and a target 15 bps either side of the pool price.
2. **Wait for a pool swap past either level** (on these test pools, usually our aligner following Binance). A Reactive contract on Lasna reads that swap, decides the close in `react()`, and the vault swaps the position out: three hashes, the crossing swap, the Lasna decision, the closing swap (one real loop, hashed in full, is [one loop, three hashes](#one-loop-three-hashes)).
3. **Time it yourself:** `python3 tools/pool_loops.py` lists every loop with those three hashes and the seconds between the crossing swap and the close, from public RPCs only (full output in [every loop, timed](#every-loop-timed)).

That is the loop the track grades. Everything below it (the AI desk, the two earlier deployments, the price aligner) feeds or precedes this loop and is context, not the close path.

## What the judges asked for, and where it is

| Asked for | Where it is |
|:--|:--|
| **Execution**: the origin, reactive and callback transactions | [one loop with all three full hashes](#one-loop-three-hashes); 35 loops since 2026-11-19, each with its three hashes, from `python3 tools/pool_loops.py` ([every loop](#every-loop-timed)); a live refused callback ([safety](#safety-rules-in-the-contracts)) |
| **Integration**: the reactive contract does the work | `react()` keeps the order book: it follows the PoolManager's `Swap` events filtered by pool id, reads the price from `sqrtPriceX96`, checks every live position stop first and requests the close; it mirrors the vault's orders and positions from the vault's own events, and opens positions for AI verdicts sealed on another chain ([how it works](#how-it-works)) |
| **Usefulness**: a real problem | a stop-loss and a take-profit on an asset you hold (`place`), on a pool that never opted in (no hook), filled two to three seconds after the crossing swap at the pool's fee; what those seconds are worth, on 561 real touches ([measured](#what-the-seconds-are-worth)) |
| **Craft**: readable code, a working demo, docs to follow | 96 tests (40 on a fork), mutation testing, CI, a public script that times every loop from chain data, [limits stated](#what-this-does-not-show), [a loop anyone can run](#run-a-loop-yourself) |
| **Every Second Counts**: a working prototype | live on Unichain Sepolia and Lasna since 2026-11-19 ([contracts](#live-on-testnet)) |
| **Every Second Counts**: latency across the full loop, and why it needs Omni | p50 2 s, p90 3 s from the crossing swap to the closing swap ([every loop](#every-loop-timed)); [why Omni](#why-this-needs-reactive-omni) |

## How it works

Three test markets, BTC, ETH and SOL against a test dollar (tUSD), are Uniswap v4 pools on Unichain Sepolia with the
0.05% fee and no hook. `DexVault` holds positions and orders in them. `PoolReactive`, on Reactive Lasna, decides when
each one closes.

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
   placed, order cancelled) and confirms, finishes or drops each position from them.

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
four open orders at most (`OrdersFull` otherwise); our own script keeps one of them armed per market.

## Every loop, timed

`python3 tools/pool_loops.py` reads every `PositionClosed` of the vault from a public RPC, finds the swap that crossed
the level (the vault records its block, straight from the reactive contract's callback) and the decision on Lasna, and
times each loop by block timestamps. Standard library and public endpoints only, no key. Run on 2026-11-20 20:47 UTC:

```
35 loops: crossing swap to closing swap p50 2 s, p90 3 s, max 3 s; fill vs level median -1.2 bps, vs the crossing swap's price median -5.0 bps (the pool fee is 5 bps)
```

<details>
<summary>All 35 loops, with their three hashes</summary>

| # | Market | Side | Level | vs level | vs crossing | Seconds | Crossing swap | Lasna decision | Closing swap |
|--:|:--|:--|:--|--:|--:|--:|:--|:--|:--|
| 1 | ETHUSDT | SHORT | target 1,803.13 | +4.5 | -5.0 | 3 | [`0x670a9d41…`](https://sepolia.uniscan.xyz/tx/0x670a9d41f3f97a7a7555072c0a510caa567084950f828bff96172f13df071fed) | [`0x5974c304…`](https://lasna.reactscan.net/tx/0x5974c304cfcbeb23ff4e0c5e1ba73b9d7c91725d2b162330deed6964717d3270) | [`0xfa18084e…`](https://sepolia.uniscan.xyz/tx/0xfa18084e8d6f285a3a74a21e30a218de8ef5660c11be9019ebf5b3640a699da7) |
| 2 | SOLUSDT | LONG | stop 74.38 | -11.5 | -5.0 | 3 | [`0x04f52b12…`](https://sepolia.uniscan.xyz/tx/0x04f52b12aac3a8f9b694d69bcf61074ec34a9e79cbf27cba19cd5826f1a796ec) | [`0xfb3612ae…`](https://lasna.reactscan.net/tx/0xfb3612aebd92d25cc70970b7a57b810de59545bc2a46867d4e3e7ac8c72e56d6) | [`0xd92a02ed…`](https://sepolia.uniscan.xyz/tx/0xd92a02ed5f6daf42d5f40b74dfe8673a6495e448e89f27cd67d927614ec093ff) |
| 3 | SOLUSDT | LONG | stop 74.38 | -11.5 | -5.0 | 3 | [`0x04f52b12…`](https://sepolia.uniscan.xyz/tx/0x04f52b12aac3a8f9b694d69bcf61074ec34a9e79cbf27cba19cd5826f1a796ec) | [`0xfb3612ae…`](https://lasna.reactscan.net/tx/0xfb3612aebd92d25cc70970b7a57b810de59545bc2a46867d4e3e7ac8c72e56d6) | [`0x1f69b1b8…`](https://sepolia.uniscan.xyz/tx/0x1f69b1b8c89f5cca77a4f4eb3b8348bb5c85b2053f3c71e328f840f191731d6e) |
| 4 | ETHUSDT | LONG | stop 1,798.71 | -5.9 | -5.0 | 2 | [`0xb1b24a79…`](https://sepolia.uniscan.xyz/tx/0xb1b24a793fe0f8b2dee12622f2795d83b50378904dd144a587206fff0aebb3e6) | [`0x4703120c…`](https://lasna.reactscan.net/tx/0x4703120c12dcd91935f1eac03588bb788afe66916936f68b99b1be2c567b31ce) | [`0x0ad5d3ae…`](https://sepolia.uniscan.xyz/tx/0x0ad5d3aeff33c868a517f8777626985539b502700ac50bb1f9126d107397c538) |
| 5 | SOLUSDT | LONG | target 74.52 | +1.5 | -5.0 | 2 | [`0xcccd34dd…`](https://sepolia.uniscan.xyz/tx/0xcccd34dd2d5df40b700421bdb04071799bbbf803e874e04ab74a01a776520a7f) | [`0x7cc8235a…`](https://lasna.reactscan.net/tx/0x7cc8235ac443e04071445b3d87fbcd84448806c94881cc89d7f4141d93f21093) | [`0x06a6f614…`](https://sepolia.uniscan.xyz/tx/0x06a6f614247fafabd0529acfe7cc196b106b06bda9dc4d28b46f7d173130cc38) |
| 6 | BTCUSDT | LONG | target 63,788.41 | +4.3 | -5.0 | 2 | [`0x3d15d1e2…`](https://sepolia.uniscan.xyz/tx/0x3d15d1e2a673e1419a99e737c387b5d9a5fe91ef8f71083de93916aa2be3bc70) | [`0xc8233f56…`](https://lasna.reactscan.net/tx/0xc8233f567914fe0b7705850496399e5a19e735ea63e7741c778c3bba7c46fadd) | [`0x26098c5a…`](https://sepolia.uniscan.xyz/tx/0x26098c5ae94fc043de236de2d1f961329c3dd90a764e76406cb29116f4ea0c28) |
| 7 | ETHUSDT | LONG | target 1,806.91 | +6.3 | -5.0 | 2 | [`0xb95e5493…`](https://sepolia.uniscan.xyz/tx/0xb95e5493e64109c8c4228b6120be954e56782ca5ff333484fe728aeb08b4e5f7) | [`0x459d974c…`](https://lasna.reactscan.net/tx/0x459d974c50fce0e54bc1c82bf1a134ed612bee6aee8a21b165e6e2f073f0090d) | [`0x07c89364…`](https://sepolia.uniscan.xyz/tx/0x07c89364eef66dfa3c9cb4bce580a42124599a938c06fd9bacc8d719e01f47b6) |
| 8 | BTCUSDT | LONG | stop 63,832.12 | -5.1 | -5.1 | 2 | [`0x740881ba…`](https://sepolia.uniscan.xyz/tx/0x740881ba337a7f7f1512c9bf7c9777696252e8f632c69690144e3b6d3091f6e9) | [`0xc57adb16…`](https://lasna.reactscan.net/tx/0xc57adb162e3e24510ec3a283aef79214ff3576792696376fa2a1183058c1f8d1) | [`0xa9738722…`](https://sepolia.uniscan.xyz/tx/0xa973872277a6a0bd9440d81e67922ef6d00df0139585e4bd44c36813213807a3) |
| 9 | ETHUSDT | SHORT | target 1,806.24 | +2.3 | -5.0 | 2 | [`0x5cf8229b…`](https://sepolia.uniscan.xyz/tx/0x5cf8229b0198d5199a14aaaf75e12983b9fcf54ab3a70402246e0fbb34a5b594) | [`0xcc22f8d2…`](https://lasna.reactscan.net/tx/0xcc22f8d266e939267f590cf93a64b25a24755e1b03dcf464b41b2fbee47eb5de) | [`0xe50099cb…`](https://sepolia.uniscan.xyz/tx/0xe50099cbeb7bbc7573450ff22aef3e743ac12ff8637e90076b020a73a9c67555) |
| 10 | SOLUSDT | LONG | stop 74.54 | -15.5 | -5.0 | 2 | [`0x9a8d7a7f…`](https://sepolia.uniscan.xyz/tx/0x9a8d7a7f1becb0556aeffc1b60fcf04a78cbacf3886c9d138e628f70147fcb30) | [`0xdcdf8745…`](https://lasna.reactscan.net/tx/0xdcdf87451e0726986007e877f5a45e89de6da075b309eee49f854adb4ff17275) | [`0xa3859a79…`](https://sepolia.uniscan.xyz/tx/0xa3859a794bd49fde998431bb0f263b50ebcb58fcae73393615082dcc82b2eaa5) |
| 11 | SOLUSDT | SHORT | stop 74.66 | -14.1 | -5.0 | 3 | [`0xd482eb68…`](https://sepolia.uniscan.xyz/tx/0xd482eb68dc2201f1aeb7881662046cf672a9a146cedf0929470477ec64933208) | [`0x754a5d52…`](https://lasna.reactscan.net/tx/0x754a5d52d2c33d97bf3f13ac721775a3ffc0dda513a5e3d63410cb54f5cfba42) | [`0xd80aa95f…`](https://sepolia.uniscan.xyz/tx/0xd80aa95fc98e5ef8cf9091df3446fa69e2f1ff157e2498a04152598da7d150c0) |
| 12 | SOLUSDT | LONG | stop 74.62 | -12.8 | -5.0 | 2 | [`0x90eac9cf…`](https://sepolia.uniscan.xyz/tx/0x90eac9cf716548b63bd056e8c7e015a1809abd5df988866335395cca09b30ea7) | [`0xeb1d4e9a…`](https://lasna.reactscan.net/tx/0xeb1d4e9aa727b125395f75e8519c19f359151b450823b2f494e48e66cc302d8c) | [`0xa1f54892…`](https://sepolia.uniscan.xyz/tx/0xa1f5489212b45cf9bcf728c925b0ff9c6a096cf3300bcb72d90fbb13d7582bf2) |
| 13 | ETHUSDT | LONG | stop 1,803.95 | -13.4 | -5.0 | 2 | [`0xbbf201b8…`](https://sepolia.uniscan.xyz/tx/0xbbf201b8658242a375f8f0161216122d62ba73645440ea0c76507f9877d8efef) | [`0xe092bd2b…`](https://lasna.reactscan.net/tx/0xe092bd2bcbf1f073d8ff0c74aeb043591aaabccf3516feabd18e01fef2242377) | [`0xa0252176…`](https://sepolia.uniscan.xyz/tx/0xa0252176650aa08cac248775f4406fb528943b0bfd21e41b43e74c14b8406ca6) |
| 14 | ETHUSDT | SHORT | stop 1,805.13 | -12.0 | -5.0 | 2 | [`0xbfe1357a…`](https://sepolia.uniscan.xyz/tx/0xbfe1357a6f2c32a45bad98f38fa958b056431d6e6dd76776653bd0e35b77386f) | [`0x57d23341…`](https://lasna.reactscan.net/tx/0x57d233417c6ce6860b9d0a372701afdf7df6cd18c0c0e392534db8984f956363) | [`0xd50b8038…`](https://sepolia.uniscan.xyz/tx/0xd50b80388fa3b010ebe232c4a25c253e250ed010c198f02470d2d328f32357dc) |
| 15 | SOLUSDT | SHORT | stop 74.67 | -8.8 | -5.0 | 2 | [`0x92757eea…`](https://sepolia.uniscan.xyz/tx/0x92757eea381165c6634d68c1cb01acbab9d9a789b730ecb22a985ae2bf668993) | [`0x2f9e1e5a…`](https://lasna.reactscan.net/tx/0x2f9e1e5a89e7465eadb75837c5afcddb25e690600adf94c647b4c849f9c742f3) | [`0xc0bb9d8c…`](https://sepolia.uniscan.xyz/tx/0xc0bb9d8cf3da238fd48aaafc8f60a7472e9668f5a7042ebaaba65edef34ad03f) |
| 16 | SOLUSDT | LONG | target 74.67 | -1.2 | -5.0 | 2 | [`0x92757eea…`](https://sepolia.uniscan.xyz/tx/0x92757eea381165c6634d68c1cb01acbab9d9a789b730ecb22a985ae2bf668993) | [`0x2f9e1e5a…`](https://lasna.reactscan.net/tx/0x2f9e1e5a89e7465eadb75837c5afcddb25e690600adf94c647b4c849f9c742f3) | [`0x1e3a3828…`](https://sepolia.uniscan.xyz/tx/0x1e3a3828ef689d35a83a2cc3f31d5f13b3db7c782bd53ba25f4158fff7960b5b) |
| 17 | BTCUSDT | LONG | target 63,922.07 | +8.0 | -5.0 | 2 | [`0x17b235d7…`](https://sepolia.uniscan.xyz/tx/0x17b235d7e5e78f5affce1870c293ff0ca788611e82666b94f7ee24fee458e927) | [`0x4fd6938c…`](https://lasna.reactscan.net/tx/0x4fd6938ca14e62f72caaa13ca95901723249575fd992bf4b26e5c071a196eda8) | [`0x123acd67…`](https://sepolia.uniscan.xyz/tx/0x123acd6757b872ce5b0f327b2aef6646f3d54cc24596dc63b3b8b45a1295e98f) |
| 18 | SOLUSDT | SHORT | stop 74.81 | -16.8 | -5.0 | 2 | [`0xb0acdba9…`](https://sepolia.uniscan.xyz/tx/0xb0acdba99bba3d267e1240375447676638dd4d8ddde176908f91c6fd37668b75) | [`0xad0c2e92…`](https://lasna.reactscan.net/tx/0xad0c2e927034a5af1ae2596a0408e9f94d2a5af917efe2e383ad5b3c5cc0d81e) | [`0xa86d99c8…`](https://sepolia.uniscan.xyz/tx/0xa86d99c830a6d27a5f5afd6a3867b305b2e53d4bdacfe786b3636c2c7af04886) |
| 19 | SOLUSDT | LONG | target 74.81 | +6.8 | -5.0 | 3 | [`0xb0acdba9…`](https://sepolia.uniscan.xyz/tx/0xb0acdba99bba3d267e1240375447676638dd4d8ddde176908f91c6fd37668b75) | [`0xad0c2e92…`](https://lasna.reactscan.net/tx/0xad0c2e927034a5af1ae2596a0408e9f94d2a5af917efe2e383ad5b3c5cc0d81e) | [`0xf60f66da…`](https://sepolia.uniscan.xyz/tx/0xf60f66da511e14736049361d5583b435d5f4469928a56665f123f45be4c1cf79) |
| 20 | ETHUSDT | LONG | target 1,809.11 | +18.8 | -5.0 | 2 | [`0x478981d1…`](https://sepolia.uniscan.xyz/tx/0x478981d1dbb292d44ef4f202229579c2916909e55c53d5fd0d9fb98a0d15d165) | [`0x54872f39…`](https://lasna.reactscan.net/tx/0x54872f390a2933eabdc6ddb4b93c97a3f074397609aae322b8ba41e40c1e1abb) | [`0x20c7c872…`](https://sepolia.uniscan.xyz/tx/0x20c7c872987bda578cb669809e32b959377c4d0d1d9591ba2654d1b6848387ef) |
| 21 | ETHUSDT | SHORT | target 1,810.70 | -1.1 | -5.0 | 2 | [`0xa8c32257…`](https://sepolia.uniscan.xyz/tx/0xa8c322572ad73a21a0911d1541a05519095c99de220a897d6251109265ffb2f8) | [`0x06248c24…`](https://lasna.reactscan.net/tx/0x06248c240cc06120fe49f8744f2dd1a41663d6b3c0e6df38efa2308f9900d107) | [`0x681124c2…`](https://sepolia.uniscan.xyz/tx/0x681124c27dc3c3805077214fe42a859b75b1b6ad0c5ad763c8c3100edc09ed9e) |
| 22 | BTCUSDT | SHORT | target 63,909.47 | -2.7 | -5.0 | 2 | [`0x71d7efde…`](https://sepolia.uniscan.xyz/tx/0x71d7efde390454bae9952260601cd49514718b24a4b8d0de07e322a7053ee04f) | [`0x0026b4a3…`](https://lasna.reactscan.net/tx/0x0026b4a31a9c239d0123a67a727866bb5ffa10539e3c0b0d9381c73f80201210) | [`0xaa138623…`](https://sepolia.uniscan.xyz/tx/0xaa1386235a77ac6545816fa8a6c0ab7a8f0aae1c2021b8abec5fe9085fa9a3f4) |
| 23 | SOLUSDT | SHORT | target 74.87 | -2.7 | -5.0 | 2 | [`0x8b93362f…`](https://sepolia.uniscan.xyz/tx/0x8b93362ffab9edb0c6dd69dfb0546a202695ece7785d3258926d7f0cc6e4099d) | [`0x66ed2db4…`](https://lasna.reactscan.net/tx/0x66ed2db419e1f9d5e27ae3b9b75a2ce76c24ff90e4346e52c55ff3699e992995) | [`0xcc0fe47b…`](https://sepolia.uniscan.xyz/tx/0xcc0fe47ba26d4e21c2291bc6037022f0e373b38ec28b54aface780ed2ebc0791) |
| 24 | SOLUSDT | LONG | stop 74.87 | -7.3 | -5.0 | 2 | [`0x8b93362f…`](https://sepolia.uniscan.xyz/tx/0x8b93362ffab9edb0c6dd69dfb0546a202695ece7785d3258926d7f0cc6e4099d) | [`0x66ed2db4…`](https://lasna.reactscan.net/tx/0x66ed2db419e1f9d5e27ae3b9b75a2ce76c24ff90e4346e52c55ff3699e992995) | [`0x4dfcda09…`](https://sepolia.uniscan.xyz/tx/0x4dfcda09837cdd165e0ccbde2da2bddc08aa51ce9c573e09e872abb6c5beab96) |
| 25 | BTCUSDT | SHORT | target 59,765.36 | +197.6 | -5.1 | 3 | [`0xa03d374e…`](https://sepolia.uniscan.xyz/tx/0xa03d374ec0bd9eebcf5e5bf07fa22c7ec08179f1d50ecb620fb38475a5447ecf) | [`0x2d203e05…`](https://lasna.reactscan.net/tx/0x2d203e05b221a388999a4ff1fe45534c8c6b2d31dc8388c97a528f4d91fd5158) | [`0x4921464b…`](https://sepolia.uniscan.xyz/tx/0x4921464b87b1496b7abfcdd2b0d96457a1171ea84e2da1e3bff0a51b3982c65e) |
| 26 | ETHUSDT | SHORT | target 1,682.95 | +415.1 | -5.1 | 2 | [`0xfcd53c42…`](https://sepolia.uniscan.xyz/tx/0xfcd53c42acc42c76dba19e0e7d4666fec339fcf3d4cbfd2ab12e16573c0d9e0f) | [`0x71cf6654…`](https://lasna.reactscan.net/tx/0x71cf66542c57238936e80a164bbe41519ebf732c1d923900abf21439d7d5213f) | [`0xbf98a365…`](https://sepolia.uniscan.xyz/tx/0xbf98a365269636a879b63dc2339d0a46662cd7a0e0e7d4981614912edd2fc422) |
| 27 | SOLUSDT | SHORT | target 69.86 | +203.3 | -5.1 | 2 | [`0x87ece178…`](https://sepolia.uniscan.xyz/tx/0x87ece1782f48cc9d9bee8638566ad4eeed755a2de1ef2039b817ad99199eab0b) | [`0x33154fb6…`](https://lasna.reactscan.net/tx/0x33154fb6a6b59a06f321d452bb7d21a58713a83c4a152c732649a6dba7219f52) | [`0xa4466ce9…`](https://sepolia.uniscan.xyz/tx/0xa4466ce98dafadb7bc575bbc9ecb0360422374cc419bc2e603a0191afa96da9f) |
| 28 | BTCUSDT | LONG | target 58,643.10 | +13.8 | -5.0 | 2 | [`0x8c130ca3…`](https://sepolia.uniscan.xyz/tx/0x8c130ca3d7a6b73507c8b284af97e681abe1e106e1d768fe261d7772bfba1a5b) | [`0xae0195da…`](https://lasna.reactscan.net/tx/0xae0195da40fd2d3f1304ad5e72979061022516d5411f18aa51fda9c98d31fb43) | [`0x9e1c60ab…`](https://sepolia.uniscan.xyz/tx/0x9e1c60ab7638b18ffde3cb20d74396a3448038641b121578dd80fd855b127729) |
| 29 | BTCUSDT | SHORT | target 58,665.27 | +42.2 | -5.0 | 2 | [`0x8aaad59d…`](https://sepolia.uniscan.xyz/tx/0x8aaad59d132bd616fb55a3bdf6c8d8b37ee8cd514a1847f86b35bada75d65cc4) | [`0x1d821bd2…`](https://lasna.reactscan.net/tx/0x1d821bd242d47c000b07325c824b0fc761309d3d76d296cf18b43c3074888e1e) | [`0xcc4d0e82…`](https://sepolia.uniscan.xyz/tx/0xcc4d0e82bd3636009484eea027f3efcc1d864d40423d56eace062afc4da5da64) |
| 30 | ETHUSDT | LONG | stop 1,609.88 | -100.2 | -5.0 | 3 | [`0x9aefbe9d…`](https://sepolia.uniscan.xyz/tx/0x9aefbe9d66b72811a5c2db27abaaca677464b1f8375c24108ffd4d23528b231a) | [`0x79aa3419…`](https://lasna.reactscan.net/tx/0x79aa341978d0a6c90a48c77551a603b0dbe6300ce6d8a07dffa6c448ed39c214) | [`0xd788112b…`](https://sepolia.uniscan.xyz/tx/0xd788112b20de9bedce8b10bea09de16a3e9ea7336ae327327a3462d948f54f00) |
| 31 | SOLUSDT | LONG | stop 68.31 | -58.9 | -5.0 | 2 | [`0x983fde25…`](https://sepolia.uniscan.xyz/tx/0x983fde250f965e63edba2b8f89d6a2ed463ee2ee8d45bac7e19d26640dedb1ab) | [`0x967fd9e2…`](https://lasna.reactscan.net/tx/0x967fd9e2f79c4e2d8e180de1897266856988fd696f36eaad3f64e8d1dfa9d630) | [`0x7ed8ccf9…`](https://sepolia.uniscan.xyz/tx/0x7ed8ccf98256df8b4871e44bf1a82f92dfc39a32af12f7c63c286fa2187afb85) |
| 32 | SOLUSDT | SHORT | target 68.31 | +48.9 | -5.0 | 3 | [`0x983fde25…`](https://sepolia.uniscan.xyz/tx/0x983fde250f965e63edba2b8f89d6a2ed463ee2ee8d45bac7e19d26640dedb1ab) | [`0x967fd9e2…`](https://lasna.reactscan.net/tx/0x967fd9e2f79c4e2d8e180de1897266856988fd696f36eaad3f64e8d1dfa9d630) | [`0xd512c9e0…`](https://sepolia.uniscan.xyz/tx/0xd512c9e0a21aa6c5083a03fdc37dce13e86735fc488552fe260187ccea8c4aaf) |
| 33 | BTCUSDT | LONG | target 58,476.22 | +3.1 | -5.0 | 2 | [`0xe99d99f3…`](https://sepolia.uniscan.xyz/tx/0xe99d99f3c8dd63f5781812364ecdc07e20dbc5ea08721235a18d3413f90689f6) | [`0xc0d18427…`](https://lasna.reactscan.net/tx/0xc0d18427f9032cdb7c97773e96f8a4ce474c4c3902748d8f417922fac90027e9) | [`0xc384e0b7…`](https://sepolia.uniscan.xyz/tx/0xc384e0b783135ecf921ff58a26b3341806f6b96d2662fd6979b65c3aaadf0407) |
| 34 | SOLUSDT | LONG | stop 67.84 | -31.2 | -5.0 | 2 | [`0x3f694f69…`](https://sepolia.uniscan.xyz/tx/0x3f694f69a1f4a84ffb261c171454063b9c2b02ae77d701751c65fb26236d1c36) | [`0xea9d03d1…`](https://lasna.reactscan.net/tx/0xea9d03d12381fe7361e285232f235980bdf4bdfc0cb25fe4b7a981f06767506c) | [`0xfdc4b6e0…`](https://sepolia.uniscan.xyz/tx/0xfdc4b6e0484ee8c3509c5a089009fd447f90436d089c76968a096f4f3f02b54f) |
| 35 | SOLUSDT | SHORT | target 67.84 | +21.3 | -5.0 | 3 | [`0x3f694f69…`](https://sepolia.uniscan.xyz/tx/0x3f694f69a1f4a84ffb261c171454063b9c2b02ae77d701751c65fb26236d1c36) | [`0xea9d03d1…`](https://lasna.reactscan.net/tx/0xea9d03d12381fe7361e285232f235980bdf4bdfc0cb25fe4b7a981f06767506c) | [`0xd72f3854…`](https://sepolia.uniscan.xyz/tx/0xd72f3854e4d003454076b7665ea4e58b1540cb5ccf71cf0c9283318c0c109b7a) |

</details>

- **Two to three seconds, every time.** Unichain makes a block a second. The loop takes two or three: the crossing
  swap, `react()` on Lasna about a second later, the closing swap in the next block or the one after.
- **The close costs the fee.** Against the price the crossing swap left in the pool, every close filled 5.0 to
  5.1 bps worse: the pool's 0.05% fee and at most a tenth of a basis point of price impact. The wait cost nothing.
- **The rest is the crossing swap.** Against the level, fills range from -100.2 to +415.1 bps (median -1.2). The
  difference is the crossing swap itself: an aligning swap moves the pool to Binance's price in one step, so it can
  land past a level, either way. The widest came on 2026-11-20, in a falling market: the first aligning swap after
  19 hours without one moved the pools 6% to 9% at once, and checks five minutes apart later found up to a percent of
  drift. A pool with many small swaps crosses its levels in small steps.

## What the seconds are worth

A close that lands seconds after the touch still finds the market near the level; a late one fills wherever the market
has gone. `tools/seconds.py` replays every stop and target the AI desk set since 2026-10-17 against Binance's
one-second candles: 562 verdicts, 561 touches (177 targets, 384 stops). For each touch it finds the first second
Binance traded at the level, then reads the market 3 s later (this loop's p90), 7 s and 14 s later (one and two
blocks of Reactive's previous version), and at the cadences of a keeper or a cron job.

- **Touches are brief.** The price stayed at or beyond the level for a median of 8 seconds; 42% of touches lasted 5
  seconds or less. The level still traded 3 s after the touch on **70%** of them, 7 s after on **52%**, 14 s after on
  **41%**.
- **Late take-profits give the gain back.** In the worst tenth, a take-profit closed 3 s after the touch gives back
  4.4% of its planned gain, 6.9% at 7 s, 9.5% at 15 s, 17.4% at a minute and 24.1% at five.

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
minute.

## Why this needs Reactive Omni

- **About a second to decide.** Omni runs `react()` about a second after the origin event, with instant finality, so
  a close lands two to three seconds after the crossing swap: inside the window where the level still trades on 70% of
  touches. Reactive's previous version, at about 7 s a block, would land after 52% of them had already moved on.
- **No hook, and no cooperation from the pool.** A Uniswap v4 hook could close a position inside the very swap that
  crosses its level, a block sooner, but only in a pool created with that hook, paid for by every trader's swap and
  running inside it. `PoolReactive` follows pools that never opted in (the vault refuses pools with a hook): the
  decision runs on Lasna, paid by the contract, and a trader's swap carries no extra code.
- **No keeper.** A keeper bot needs a server that watches every block, a funded key, and trust that it fires and
  fires on time. Here the trigger is the pool's own event, the decision is public code, and the vault accepts a close
  from nothing but the Reactive callback proxy on behalf of this contract.
- **Across chains, with no bridge.** The same contract opens positions on Unichain for AI verdicts sealed on Base
  Sepolia: one reactive contract, two origin chains, one destination.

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
  without a pool; a market must have tUSD on one side and no hook, and is set once per symbol and once per pool.
- **A failed close can be retried, and an order can always be withdrawn.** Pausing blocks new opens only. A close that
  cannot fill whole emits `CloseFailed`, and anyone can retry it (`retryClose`); a callback delivered twice closes once
  (`CloseIgnored`). The vault reports business problems as events instead of reverting, so the reactive contract
  learns how every callback ended. What the contracts cannot repair is a message that never arrives: on 2026-11-23 the
  close callback for order 57 and the open callback for verdict 876 never reached the vault, and orders 11 and 12 were
  never registered on Lasna. Cancelling an order clears it on both sides, so on 2026-11-24 we cancelled 11, 12 and 57,
  and `tools/tryout_keeper.py` now cancels and re-arms any of its orders still open after four hours. Verdict 876 still
  holds one of SOL's eight verdict slots on Lasna.
- **An order is its owner's.** Only the owner can cancel it, a deposit goes back on cancel, and a close pays the
  owner, never the vault.

## What this does not show

- **The prices are ours to move.** The pools and their liquidity are ours: tBTC, tETH, tSOL and tUSD are test tokens
  only the deployer can mint, so no other wallet holds enough to move a pool, and every crossing so far came from our
  own swaps. `tools/align_pools.py` reads Binance's price every five minutes and, past 20 bps of drift, swaps the pool
  to it through `PoolMirror`. It picks no outcome: it moves the pool to the market's price, and whether that crosses a
  level is decided on Lasna, from the swap. On a real pool, traders' swaps do this job.
- **So the loops measure the loop:** the seconds from a crossing swap to the close and what the close costs, not how
  deep a real market is.
- **The orders are ours too, so far.** `tools/tryout_keeper.py` keeps one tryout armed per market (two, re-armed every two
  minutes, during the runs that produced most of these loops) so the loop runs often enough to give a distribution; `tryout` is open to [any wallet](#run-a-loop-yourself).
- **The seconds study is off-chain**, on the AI desk's own levels and Binance's candles.

## Funding through judging

Every event `react()` handles costs `PoolReactive` about 0.012 lREACT on Lasna: each swap in a followed pool
(aligning or closing), each order armed, each close confirmed. A loop is about four of them. Measured on 2026-11-19, the aligner at 20 bps spent about 0.16 lREACT an hour on a volatile evening. The deployer tops the contract up from the public faucet, 0.05 Sepolia ETH a day, which bridges to about 5 lREACT, and keeps a reserve on Lasna for judging. On 2026-11-19 our own aligner ran the contract into debt for about six hours; since then `tools/align_pools.py` and `tools/tryout_keeper.py` stand down while it holds less than 0.3 lREACT, so our own scripts can no longer run it dry. The balance
and the debt are public:

```bash
cast balance 0x75db007e69e8525E304AEE259fc00992e4844e62 --rpc-url https://lasna-rpc.rnk.dev/ --ether
cast call 0x8888888888888888888888888888888888888888 "debts(address)(uint256)" \
  0x75db007e69e8525E304AEE259fc00992e4844e62 --rpc-url https://lasna-rpc.rnk.dev/
```

## Tested like it matters

- **96 Foundry tests.** 56 run locally on [`test/LoopSim.sol`](test/LoopSim.sol), which runs an Omni loop inside
  Foundry: it records subscriptions, delivers subscribed events to `react()` and callbacks through the proxy with the
  first argument set to the reactive contract, the way the network does (the official test library is not migrated to
  Omni yet; any Omni project can copy it). 40 run against the real Uniswap v4 PoolManager on a fork of Unichain
  Sepolia: 26 for the pool-driven loop (closes on pool swaps, opens priced on the pool's last swap, the open's own
  swap not closing it, unknown pools and forged logs refused, tryouts, orders, cancels, caps, duplicate verdicts,
  every `Decided` code) and 14 for the vault's swaps. CI runs both on every push.
- **Mutation testing.** [`tools/mutate.py`](tools/mutate.py) breaks one thing at a time (a comparison flipped, a sign
  swapped, a condition negated, a guard disabled) and checks that a test fails. The paper contracts: 135 of 135
  killed ([`docs/mutation.txt`](docs/mutation.txt)). The swap contracts: 89 of 96, the other 7 equivalent (a zero
  amount that is a no-op, an amount that cannot be zero). The pool loop's first run killed 143 of 167; each survivor
  then got a test (11 new) or was shown equivalent, and the confirming rerun is pending.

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

The pool-driven loop is the third deployment. The earlier two are still on-chain with their own records, and every
loop belongs to exactly one design:

| Deployment | What drives the close | Loops | Where |
|:--|:--|:--|:--|
| **v4-pool (current)**, since 2026-11-19 | the pool's own `Swap` event | 35 | this README, [`deployments/v4pool.json`](deployments/v4pool.json) |
| v3-DEX, 2026-11-17 to 2026-11-19 | Binance price ranges our Worker sent to Base Sepolia | 2 AI-verdict loops: 858 (SOL LONG, stop) and 860 (ETH SHORT, target), 2 s and 3 s from the Base event to the swap | [`deployments/v3dex.json`](deployments/v3dex.json) |
| v2 paper, since 2026-11-12 | the same price ranges, closing paper positions at Binance's prices | 20 (11 opens, 9 closes; 5.5 s median from Binance's trade to the close) | [`docs/paper-v2.md`](docs/paper-v2.md) and the [live proof page](https://tally-reactive-bridge.andrifullstackdev.workers.dev/) |

- **v2** proved the loop on real prices with paper money. [`docs/paper-v2.md`](docs/paper-v2.md) keeps its README,
  with its proof page and its audit of every price range against Binance; it keeps running.
- **v3-DEX** made every close a real swap, but a relay we run still decided when a price arrived, so the critical
  second lived off-chain. The pool-driven loop removes the relay. v3-DEX is paused, with one position (862) still
  open.
- **The AI desk stays as one input.** [Tally Desk](https://github.com/AndriyAmaro/tally-desk), an autonomous
  paper-trading agent, seals its verdicts to the board on Base Sepolia, and `PoolReactive` opens a position on
  Unichain for each LONG or SHORT one. Three of its verdicts, SHORT on BTC, ETH and SOL, opened positions on this vault and closed at their targets on 2026-11-20 ([BTC](https://sepolia.uniscan.xyz/tx/0x4921464b87b1496b7abfcdd2b0d96457a1171ea84e2da1e3bff0a51b3982c65e), [ETH](https://sepolia.uniscan.xyz/tx/0xbf98a365269636a879b63dc2339d0a46662cd7a0e0e7d4981614912edd2fc422), [SOL](https://sepolia.uniscan.xyz/tx/0xa4466ce98dafadb7bc575bbc9ecb0360422374cc419bc2e603a0191afa96da9f)), each two to three seconds after the swap that crossed.

## Reproduce

```bash
git clone --recurse-submodules https://github.com/AndriyAmaro/tally-reactive && cd tally-reactive
forge test                                              # 56 local tests; the fork tests skip without DEX_FORK
DEX_FORK=1 forge test --match-path 'test/*.fork.t.sol'  # 40 tests against the real Uniswap v4 PoolManager
python3 tools/pool_loops.py                             # every pool-driven loop, timed, with its three hashes
python3 tools/seconds.py                                # every stop and target the desk set, against Binance's 1 s candles
python3 tools/mutate.py src/PoolReactive.sol src/DexVault.sol   # mutation testing (on a copy: it rewrites files)
python3 tools/trace.py 842                              # a paper-deployment loop through both chains
python3 tools/audit_ranges.py                           # the paper deployment's price ranges against Binance
```

`api.binance.com` refuses US addresses; the Python tools then read the same candles from Binance's public market-data
mirror (`data-api.binance.vision`).

Deploy your own: `script/deploy-v3dex.sh poolloop` deploys `PoolReactive` on Lasna and `DexVault` on Unichain Sepolia
on top of the pools, adds the markets and wires the two. The key is read from a file outside the repository and never
printed.

## Repository map

| Path | What it is |
|:--|:--|
| `src/PoolReactive.sol` | the reactive contract on Lasna: the order book, closes on pool swaps, opens on AI verdicts |
| `src/DexVault.sol` | the callback contract on Unichain: positions and orders as real Uniswap v4 swaps |
| `src/dex/` | the v4 interfaces, `DexMath` (prices from `sqrtPriceX96`), `PoolMirror` (aligning swaps), `TestToken` |
| `src/Verdicts.sol` | the shared rules: levels, the stop-first check, results |
| `src/TallyReactive.sol`, `src/PaperVault.sol`, `src/PriceFeed.sol`, `src/VerdictBoard.sol` | the paper deployment (v2), and the board the AI verdicts still enter through |
| `test/` | Foundry tests, the fork tests and the loop simulator |
| `tools/` | `pool_loops.py` (every loop, timed), `seconds.py` (what the seconds are worth), `align_pools.py` and `tryout_keeper.py` (the scripts behind the crossings and the orders), `mutate.py`, and the paper deployment's `trace.py` and `audit_ranges.py` |
| `services/bridge-worker/` | the Cloudflare Worker that publishes the AI desk's verdicts (and v2's price ranges) |
| `deployments/`, `bench/`, `docs/` | addresses of every deployment, measured loops, the paper deployment's README and figures |

## Disclosure

Built by Andri Amaro with the help of an AI coding agent. Tally Desk, the decision source, is an earlier project used
as a dependency, which the rules allow; everything in this repository was written during the buildathon.

License: [MIT](LICENSE).
