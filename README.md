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
  <tr><td align="right"><b>2&nbsp;s&nbsp;/&nbsp;3&nbsp;s</b></td><td>median and p90 from the swap that crossed a stop or a target to the swap that closed the position, over 68 loops on the current deployment (slowest 3 s), by Unichain block timestamps; every loop has its three hashes: the crossing swap, the decision on Lasna, the closing swap</td></tr>
  <tr><td align="right"><b>5&nbsp;bps</b></td><td>what each close paid against the price the crossing swap left in the pool: the pool's 0.05% fee, and nothing for the wait</td></tr>
  <tr><td align="right"><b>70%&nbsp;/&nbsp;52%</b></td><td>of 561 real touches of an AI trading desk's stops and targets, the share where Binance still traded at the level 3 s after the touch, against 7 s, one block of Reactive's previous version (<a href="#what-the-seconds-are-worth">what the seconds are worth</a>)</td></tr>
  <tr><td align="right"><b>0</b></td><td>relays, keepers or bridges in the close path: the trigger is the pool's own <code>Swap</code> event, and the vault takes a close only from the Reactive callback proxy on behalf of this contract</td></tr>
  <tr><td align="right"><b>96</b></td><td>Foundry tests, 40 of them against the real Uniswap v4 PoolManager on a fork of Unichain Sepolia; CI on every push</td></tr>
</table>

## Quickstart: one loop, end to end

The whole product in three steps, each from your own terminal, with no key in this repo:

1. **Arm a tryout order** on the vault's test stock (any wallet with a little Unichain Sepolia ETH for gas; `1` is LONG, `2` is SHORT):
   ```bash
   cast send 0xA3A18819AAB2015d060BE4E63Cc6FA5fa4872Dc3 "tryout(bytes32,uint8)" \
     $(cast --format-bytes32-string ETHUSDT) 1 \
     --rpc-url https://sepolia.unichain.org --account <your testnet account>
   ```
   The vault sets a stop and a target 15 bps either side of the pool price.
2. **Wait for a pool swap past either level.** On these test pools that swap usually comes from our aligner, a script that swaps a pool back to Binance's price once it has drifted more than 20 bps, checking every five minutes, so on a quiet market the wait can be an hour or more ([where the prices come from](#what-this-does-not-show)). A Reactive contract on Lasna reads that swap, decides the close in `react()`, and the vault swaps the position out: three hashes, the crossing swap, the Lasna decision, the closing swap (one real loop, hashed in full, is [one loop, three hashes](#one-loop-three-hashes)).
3. **Time it yourself:** `python3 tools/pool_loops.py` lists every loop with those three hashes and the seconds between the crossing swap and the close, from public RPCs only (full output in [every loop, timed](#every-loop-timed)).

That is the loop the track grades. Everything below it (the AI desk, the two earlier deployments, the price aligner) feeds or precedes this loop and is context, not the close path.

## What the judges asked for, and where it is

| Asked for | Where it is |
|:--|:--|
| **Execution**: the origin, reactive and callback transactions | [one loop with all three full hashes](#one-loop-three-hashes); 68 loops since 2026-11-19, each with its three hashes, from `python3 tools/pool_loops.py` ([every loop](#every-loop-timed)); a live refused callback ([safety](#safety-rules-in-the-contracts)) |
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
times each loop by block timestamps. Standard library and public endpoints only, no key. Run on 2026-11-24 22:32 UTC:

```
68 loops: crossing swap to closing swap p50 2.0 s, p90 3 s, max 3 s; fill vs level median -8.1 bps, vs the crossing swap's price median -5.0 bps (the pool fee is 5 bps)
```

<details>
<summary>All 68 loops, with their three hashes</summary>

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
| 36 | ETHUSDT | SHORT | stop 1,596.93 | -20.2 | -5.0 | 2 | [`0x7ec3e60c…`](https://sepolia.uniscan.xyz/tx/0x7ec3e60c70f61fb61eff28b3c655da18858c4a42a0acd6c6bf7b0c60986f10d8) | [`0x29bd67f8…`](https://lasna.reactscan.net/tx/0x29bd67f8d8a65b7168554dfeb0e8186aa27452db4d93ca556c6aed7c36f542c6) | [`0xef5f8778…`](https://sepolia.uniscan.xyz/tx/0xef5f8778c5d3f0d587e415473efc23d2e00a5aec91e31d40563a98aca9b813b7) |
| 37 | SOLUSDT | LONG | stop 67.56 | -27.0 | -5.0 | 2 | [`0xe5b1b753…`](https://sepolia.uniscan.xyz/tx/0xe5b1b75347dc3b24eb2059fcdf6cfdce2842fbfd445f417b7d83f16630c92405) | [`0xa5ea7366…`](https://lasna.reactscan.net/tx/0xa5ea736691dcbec828341328645ce885d8e3e7d2822141d3aa03cf9014682896) | [`0xaf024c9a…`](https://sepolia.uniscan.xyz/tx/0xaf024c9a7f3c915120b7586246a04047c5723063ca93a61fed3c074f2646a0c3) |
| 38 | SOLUSDT | SHORT | stop 69.19 | -11.2 | -5.0 | 2 | [`0x1bb259cb…`](https://sepolia.uniscan.xyz/tx/0x1bb259cbd8dcb0d85d2b799ac1da5c15dab1ae4dbc9770fab15e5601b5c7fbf3) | [`0x05fe2c89…`](https://lasna.reactscan.net/tx/0x05fe2c896f529485c0afd7f115928833ab4220d3f456dbb20cd46d0c92825ac8) | [`0x7adffd46…`](https://sepolia.uniscan.xyz/tx/0x7adffd46bf2a5191e10dfe68533818ab651aa7c89e92d10495791536806ab965) |
| 39 | SOLUSDT | SHORT | stop 69.09 | -17.5 | -5.0 | 3 | [`0xe6c060ce…`](https://sepolia.uniscan.xyz/tx/0xe6c060ce9248e9c929daa4c599d41bdef8410396250e055d33b3bc38d3476b29) | [`0x15389efc…`](https://lasna.reactscan.net/tx/0x15389efc86f44fe5b8285c8dab2b5aab526100573c1b598143096a770db37f3c) | [`0x9b2b008a…`](https://sepolia.uniscan.xyz/tx/0x9b2b008a968cd47f4c3c2c2437c738d70a5c05f9b6ef5b3fe56182d0372bc872) |
| 40 | SOLUSDT | LONG | stop 69.04 | -10.3 | -5.0 | 2 | [`0x4c2a82c8…`](https://sepolia.uniscan.xyz/tx/0x4c2a82c8f4d95ef34fe54d1a1e0fd292248479ae40cd05bfdb92a7dc8fd1062f) | [`0x59a16754…`](https://lasna.reactscan.net/tx/0x59a1675426c50af30e4f62a59d3a04906437cdce6866a93874f4c2f0a4981660) | [`0xdb76e3aa…`](https://sepolia.uniscan.xyz/tx/0xdb76e3aa7d486e80d7f27a545fdfd15cc16732823342bfe118581168ae2b709b) |
| 41 | BTCUSDT | SHORT | stop 60,175.54 | -39.6 | -5.1 | 2 | [`0x8387324e…`](https://sepolia.uniscan.xyz/tx/0x8387324e4a695b7276ea3ac689d3ec18daba41f50b8937a938c5c9596e11aa06) | [`0xde294252…`](https://lasna.reactscan.net/tx/0xde294252df1e956d5ed55454d2bc9bd3eb81fd49bf28858f9f0a36590e18e45e) | [`0x1af33ad9…`](https://sepolia.uniscan.xyz/tx/0x1af33ad9cb1e89a95ba130e91878e392eae498965b72bc24c3d2e69400e96a4b) |
| 42 | ETHUSDT | SHORT | stop 1,678.09 | -59.8 | -5.0 | 2 | [`0xf37e0367…`](https://sepolia.uniscan.xyz/tx/0xf37e0367f006f3e02478d1b5bd8fd963a054705eeb5222f0673664cc14350524) | [`0x915c545f…`](https://lasna.reactscan.net/tx/0x915c545faf39d282df2e408bcf6c8b9baf1e510313099003e0b7b6e09872f060) | [`0xdb125d25…`](https://sepolia.uniscan.xyz/tx/0xdb125d25c677823a08ea1f7982928b4102eab1daca14d802e0ca313dfe2e2dd6) |
| 43 | SOLUSDT | SHORT | stop 70.30 | -12.8 | -5.0 | 3 | [`0xe4c7fa4d…`](https://sepolia.uniscan.xyz/tx/0xe4c7fa4d76c4568e264283d87c0059f1823e051fc7cc07db1d0b474fc5c3ac61) | [`0xb6ece81f…`](https://lasna.reactscan.net/tx/0xb6ece81f4c4f1ad7b7fb0133bc958c354673a413b73decaf9483ba475f372ba0) | [`0x8660c098…`](https://sepolia.uniscan.xyz/tx/0x8660c098410cc13072cf2ccb765a9c9c3d03fda4828a13ff3615b97df0e6374c) |
| 44 | SOLUSDT | LONG | stop 70.24 | -11.3 | -5.0 | 2 | [`0xb159612c…`](https://sepolia.uniscan.xyz/tx/0xb159612cbed41838fa1f08dd335ffb96c8fdd27541a7e5e682473f3a498bfaac) | [`0xfb8eb801…`](https://lasna.reactscan.net/tx/0xfb8eb8013e60bcfc18ca993d51f3fc756ed550ebdabd97076ed1d1cf7aec4fde) | [`0x5483d6f8…`](https://sepolia.uniscan.xyz/tx/0x5483d6f82f0427498edded82f66bd8d1f12f7f2a731b3102c822eee31077c979) |
| 45 | SOLUSDT | SHORT | target 69.54 | +13.1 | -5.0 | 2 | [`0x75f13d76…`](https://sepolia.uniscan.xyz/tx/0x75f13d76937c527c4653b82b2960ff45afa4232c189194b1cb87467cad6e69a0) | [`0x51af59a4…`](https://lasna.reactscan.net/tx/0x51af59a4521eb7107513c8fe2f7b84ba94b696d7eef1d748fadab6491505685c) | [`0xbfffb615…`](https://sepolia.uniscan.xyz/tx/0xbfffb6157a60a53b97fe3a8f26a690b9b1c97105ac8b498c6ec8c4273ae0eb23) |
| 46 | BTCUSDT | LONG | stop 59,344.43 | -6.6 | -5.1 | 2 | [`0x35207332…`](https://sepolia.uniscan.xyz/tx/0x352073322841132b6761e035020aa36928228c565d2c819aac99d8f963b98752) | [`0x944fd4f4…`](https://lasna.reactscan.net/tx/0x944fd4f498fdbdb318523cfaabfcf18b31096f1de168f41dd3319411a1af9496) | [`0x138ba187…`](https://sepolia.uniscan.xyz/tx/0x138ba18775952eccc4d54278445df781ceba91e07b809c0ec7d9a43cfb8a5194) |
| 47 | SOLUSDT | LONG | stop 69.35 | -18.8 | -5.0 | 2 | [`0x53bf01a8…`](https://sepolia.uniscan.xyz/tx/0x53bf01a884605092116792bac9f90e0cbee09cd553ad67f710881ead64a7699d) | [`0x358dfc3e…`](https://lasna.reactscan.net/tx/0x358dfc3e7cc78ea5543537ce7190d146db522d37147f5220855f67ff89186680) | [`0x955e0102…`](https://sepolia.uniscan.xyz/tx/0x955e0102883ee2a928306dfd8381b28ac337dc6d1b13a3838c379b55362a8300) |
| 48 | SOLUSDT | LONG | stop 69.03 | -31.8 | -5.0 | 2 | [`0x36069713…`](https://sepolia.uniscan.xyz/tx/0x3606971379b10ea61307cefed63acbf1fc5fdaca62bfa6549d80ad6fbd142007) | [`0xfe8faf1b…`](https://lasna.reactscan.net/tx/0xfe8faf1be584b3186acdaf9f589be1b4f820d4cd999b75eee57d500a520cc4c2) | [`0x91ea69e3…`](https://sepolia.uniscan.xyz/tx/0x91ea69e3bacc3b633fb2e5b2589d78d87656e53b882fa2b6a0e2de195cd6738f) |
| 49 | SOLUSDT | SHORT | stop 69.13 | -17.5 | -5.0 | 2 | [`0x54ac2eea…`](https://sepolia.uniscan.xyz/tx/0x54ac2eeaab659422cb8aa0b0a194734140a2ea6972b7ca21118712c38d40d728) | [`0x5e81d956…`](https://lasna.reactscan.net/tx/0x5e81d956bba8c897a3b1ab0d850260c01d7859740a5315bac235b727934cd690) | [`0x4914c60d…`](https://sepolia.uniscan.xyz/tx/0x4914c60df474c2c6253c02fbb9f4962e913825233256f5302b5edb98e2f3631d) |
| 50 | ETHUSDT | SHORT | stop 1,674.61 | -6.0 | -5.1 | 2 | [`0x53f8bd6f…`](https://sepolia.uniscan.xyz/tx/0x53f8bd6f4a9cdc04451a455c7c017b470390a771e51a22c61fdd7cf395b91252) | [`0x49b0dd6e…`](https://lasna.reactscan.net/tx/0x49b0dd6e674f2318ab089af49204dce05f6ded518bcf144930038dc2927c9703) | [`0xc518d688…`](https://sepolia.uniscan.xyz/tx/0xc518d6880b685f99ddfc7217da4379a51471e58b7c3b83eea19ac3452a0fb6a5) |
| 51 | SOLUSDT | LONG | stop 69.76 | -10.0 | -5.0 | 2 | [`0x86c0f9d1…`](https://sepolia.uniscan.xyz/tx/0x86c0f9d1e67048bc4a5f45e110573f11eb4ec2ae214cc50d47e7d59fbb549a4c) | [`0x2bf027a3…`](https://lasna.reactscan.net/tx/0x2bf027a323bd95fae36a602f158860e9104bd8ea7df0efc1da0a9669ce1b92ae) | [`0xb6c094d7…`](https://sepolia.uniscan.xyz/tx/0xb6c094d77361736e3dc17622c724b89d7d29d1a09edbe152dc2383106c4e527b) |
| 52 | SOLUSDT | SHORT | stop 70.57 | -15.5 | -5.0 | 2 | [`0xbb08c3aa…`](https://sepolia.uniscan.xyz/tx/0xbb08c3aadb9a39c3267355a36728629a5163b1a9d7f0556d35354fce2a45eecc) | [`0x4bf93e52…`](https://lasna.reactscan.net/tx/0x4bf93e52df00b46da7c24155f92338cd6b0733209ad58694c8ccdc28813354b6) | [`0x2898fd9d…`](https://sepolia.uniscan.xyz/tx/0x2898fd9d4cc3a8a146be6a18218a5d8ec4c63e295bf6cb6997894cdc86dd84c5) |
| 53 | SOLUSDT | LONG | stop 70.23 | -19.9 | -5.0 | 2 | [`0x068e0f09…`](https://sepolia.uniscan.xyz/tx/0x068e0f098b0f3e7f71c0098009f5a2f70ff888a210f4c394af32e9bc8810dadf) | [`0x3aa1599a…`](https://lasna.reactscan.net/tx/0x3aa1599aec54fe3fb53104f5a34503b5763a85ed2dbf116d7a6ae5e55e655f7e) | [`0x7d064fae…`](https://sepolia.uniscan.xyz/tx/0x7d064faeb419819639875c6a3105b3fffc183ef04b728f2daf7c8891de5809c9) |
| 54 | SOLUSDT | SHORT | stop 70.32 | -18.5 | -5.0 | 2 | [`0xca53f675…`](https://sepolia.uniscan.xyz/tx/0xca53f67527d64e5ac7aa915fb33ed4da96e365ff30c536729392db43ce8e4462) | [`0xf342bc6c…`](https://lasna.reactscan.net/tx/0xf342bc6cb497735b4914411fdc90bb409b5278b12455d16ce9ad0555ca6f3d96) | [`0x72da4d68…`](https://sepolia.uniscan.xyz/tx/0x72da4d684f4925685cc050a50eb7ec5a85bc732e494a934a75f78cd1687666d8) |
| 55 | SOLUSDT | LONG | stop 70.48 | -18.3 | -5.0 | 2 | [`0xfeb5a9b3…`](https://sepolia.uniscan.xyz/tx/0xfeb5a9b32f264df2fa881d3f2b0b7ce9b41d5f621722e9252d6e30d0d6d6a542) | [`0x174507fd…`](https://lasna.reactscan.net/tx/0x174507fd7cf889f45fc102076f446656527778c24657efd4310e65de67e9ceb0) | [`0x79162a8f…`](https://sepolia.uniscan.xyz/tx/0x79162a8fce1567fa16d48b719193dcc6354dfd8afd6fcf9997ae57e0eb196590) |
| 56 | SOLUSDT | SHORT | target 70.26 | +1.3 | -5.0 | 2 | [`0xd959c6e1…`](https://sepolia.uniscan.xyz/tx/0xd959c6e143862ad205e20b8982beaa6411fcd31d718caed9e3c7d4751262c9d5) | [`0xa42d1d0c…`](https://lasna.reactscan.net/tx/0xa42d1d0c5e9af1b2491b7404a634d8a2f6dcb481937b3381c4af3532f8e1c85a) | [`0x5ca9406a…`](https://sepolia.uniscan.xyz/tx/0x5ca9406ab2452db83c25f91f943a1b41a141192eeb49379c8eef395ccd82339b) |
| 57 | SOLUSDT | LONG | target 70.15 | +4.3 | -5.0 | 2 | [`0x0a8dc660…`](https://sepolia.uniscan.xyz/tx/0x0a8dc660652709b41410d43139008a534986127534bf14961fb507341ae60c1e) | [`0x8d22fec9…`](https://lasna.reactscan.net/tx/0x8d22fec95962f35a370565e038f637eb8a1dceb3fe211d13d2e935717721bd12) | [`0x5ba73cf8…`](https://sepolia.uniscan.xyz/tx/0x5ba73cf88a40930f605952ab483003710483bf19c7da8e8507df89d2bb3ff215) |
| 58 | SOLUSDT | SHORT | stop 70.21 | -25.6 | -5.0 | 2 | [`0x2b9110fb…`](https://sepolia.uniscan.xyz/tx/0x2b9110fba15dc96d22c67598682928aee142f6e5abcfb51faf227a09cecc689a) | [`0x266b11ee…`](https://lasna.reactscan.net/tx/0x266b11eebf2f9aaf08060983c95eaee1a4db09da1710b310ea26d4204b7f1c99) | [`0xa00d8898…`](https://sepolia.uniscan.xyz/tx/0xa00d8898b6c057a964ce10a85a96431a486d1acaa3e11d1f812bbff349563a83) |
| 59 | SOLUSDT | LONG | stop 70.53 | -14.1 | -5.0 | 3 | [`0xb3232ec5…`](https://sepolia.uniscan.xyz/tx/0xb3232ec506e066aed65a7e4be9a272641b51c9f30f5bcb7e7fb5d393cda210df) | [`0x30ed3045…`](https://lasna.reactscan.net/tx/0x30ed3045ef3f0bd8f790b13c9ba086b65e87b984a2667e8a1189151e47521af5) | [`0x983f1567…`](https://sepolia.uniscan.xyz/tx/0x983f156796778b84e7c3fbba5a49426197e6be6f6bf0c237fefa25c66552e823) |
| 60 | SOLUSDT | SHORT | stop 70.23 | -17.1 | -5.0 | 3 | [`0x8b6319b4…`](https://sepolia.uniscan.xyz/tx/0x8b6319b48199e8bdffdd237484a9b9233c6fbcdd254f8ef017361521d7a152dc) | [`0x47af8f85…`](https://lasna.reactscan.net/tx/0x47af8f8514f28244dec2374ed2a8c172538feb2a512f725cf98ea9d03229f573) | [`0x06c9edf2…`](https://sepolia.uniscan.xyz/tx/0x06c9edf2d498345b4238f5d3e38d4758b4754d79d5c76b67ae61d05a8b6ff64c) |
| 61 | BTCUSDT | SHORT | stop 61,607.28 | -13.2 | -5.1 | 2 | [`0xcb6d67b9…`](https://sepolia.uniscan.xyz/tx/0xcb6d67b9ed661d027a872ecf4e38f096d5e79f59a1c493fe5dfabbb713350d46) | [`0x7b1f77f1…`](https://lasna.reactscan.net/tx/0x7b1f77f1c25a8dd327812d6323b5c865457aec2aaaf13b0ca1d95e3533589b9b) | [`0xb0807f09…`](https://sepolia.uniscan.xyz/tx/0xb0807f099e2d6e54ddf2097f2ca76fe0a9cccde69bc50c5dd26b5b5242bbaf0c) |
| 62 | SOLUSDT | LONG | target 71.49 | +6.6 | -5.0 | 3 | [`0x55cea0a0…`](https://sepolia.uniscan.xyz/tx/0x55cea0a0c66572a351eaa7036194c44d8d664660b1550788c006842ead208c86) | [`0xc5f8b4df…`](https://lasna.reactscan.net/tx/0xc5f8b4df5343ba5c22555f4faae0cd4bc9ce2689830c7526c49985b5fb3913e6) | [`0xb7c235f6…`](https://sepolia.uniscan.xyz/tx/0xb7c235f665819100cc18b0af4e3b003b61f559e328ebde10836de070dea5db85) |
| 63 | SOLUSDT | SHORT | stop 71.86 | -27.6 | -5.0 | 3 | [`0xc1423ad1…`](https://sepolia.uniscan.xyz/tx/0xc1423ad1ca862f553ed2ab2be4aa434401d0a46366723973bcf8ac77b3ac6030) | [`0xc0afeefa…`](https://lasna.reactscan.net/tx/0xc0afeefa92fcf1d8095c8460b178db1aa45a67f1acfb0ad776cba80ee4b6ed64) | [`0x43fcebf5…`](https://sepolia.uniscan.xyz/tx/0x43fcebf5156450f49cfe438d73e4002b6700cd7697d85790ea7d6f6f896e382b) |
| 64 | SOLUSDT | LONG | target 72.34 | +9.9 | -5.1 | 2 | [`0x6c53d244…`](https://sepolia.uniscan.xyz/tx/0x6c53d244956fde7aa188663d783b5313fd7c890e6fe0758dd920ce821742a138) | [`0xb982016f…`](https://lasna.reactscan.net/tx/0xb982016fa3e819b5e973f67fd42e630d2c3eb120f2d5fcdb1d4adcb3b4b33758) | [`0x4508cf6e…`](https://sepolia.uniscan.xyz/tx/0x4508cf6eadda00352fd7c59325a5545c516138763951985111f306c77e8cc3c8) |
| 65 | SOLUSDT | LONG | target 72.61 | +4.8 | -5.0 | 2 | [`0x770f9f7d…`](https://sepolia.uniscan.xyz/tx/0x770f9f7dba9a771d93e117f5eeac0d43b2f379f5ad7a95dfb3440df538d63e56) | [`0x4c75d3ee…`](https://lasna.reactscan.net/tx/0x4c75d3eeba0f93696109f470556870a863df6650c0ab523655c633a92c8d7c72) | [`0x9458e5d6…`](https://sepolia.uniscan.xyz/tx/0x9458e5d6e7332b9d2d87e1fd834f6a0178f70584df097efae09b121a193b4e8a) |
| 66 | BTCUSDT | LONG | target 59,646.85 | +11.3 | -5.0 | 2 | [`0x278f2b58…`](https://sepolia.uniscan.xyz/tx/0x278f2b58a394789b3a45fc1810bd191eb50241cb8a77db5ad3c3a914588a2440) | [`0xd21304ef…`](https://lasna.reactscan.net/tx/0xd21304ef968930089e9f02416b7db67292bae755780b271c4a7fc83640a5e83b) | [`0x4209d890…`](https://sepolia.uniscan.xyz/tx/0x4209d890d987495efd75a8a4c0d64e09c7de1fbb5c2084bc913460cc3a0fb55f) |
| 67 | ETHUSDT | LONG | target 1,673.29 | +24.8 | -5.0 | 3 | [`0xea96faa8…`](https://sepolia.uniscan.xyz/tx/0xea96faa8c162342e4ca829ff1d472be61a9e3f3f12d5f1696a92e5ff3576b7b7) | [`0xc6fcbeaf…`](https://lasna.reactscan.net/tx/0xc6fcbeafee017965941f90826cad1b2354e952fe76b94fdd33906d51ca1387f4) | [`0x73aa6cf9…`](https://sepolia.uniscan.xyz/tx/0x73aa6cf99f9fb85c48f8d065b07dc7e1f1a80fdddd3f855a4342b3ea9a5fcd20) |
| 68 | SOLUSDT | LONG | target 69.19 | +26.3 | -5.0 | 2 | [`0xe4ea3999…`](https://sepolia.uniscan.xyz/tx/0xe4ea39992b76a7393b4df0a616d963d25ae8926544ad0364847a0fe4ded05620) | [`0xd8ca87bf…`](https://lasna.reactscan.net/tx/0xd8ca87bf8f542cf5c06131e1562f4136c79e30a64d0ab4b36215d069aa9257b6) | [`0xc5da5afe…`](https://sepolia.uniscan.xyz/tx/0xc5da5afe9b3c8aa11f857841ccce170fd0769ee1c511ed92f532dcfa0514e338) |

</details>

- **Two to three seconds, every time.** Unichain makes a block a second. The loop takes two or three: the crossing
  swap, `react()` on Lasna about a second later, the closing swap in the next block or the one after.
- **The close costs the fee.** Against the price the crossing swap left in the pool, every close filled 5.0 to
  5.1 bps worse: the pool's 0.05% fee and at most a tenth of a basis point of price impact. Nobody else trades these
  pools, so here the wait cost nothing; on a busy pool, the seconds cost what [the next section](#what-the-seconds-are-worth) measures.
- **The rest is the crossing swap.** Against the level, fills range from -100.2 to +415.1 bps (median -8.1). The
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
  own swaps. `tools/align_pools.py` reads Binance's price every five minutes and, past 20 bps of drift, swaps the pool
  to it through `PoolMirror`. It picks no outcome: it moves the pool to the market's price, and whether that crosses a
  level is decided on Lasna, from the swap. On a real pool, traders' swaps do this job.
- **So the loops measure the loop:** the seconds from a crossing swap to the close and what the close costs, not how
  deep a real market is.
- **The orders are ours too, so far.** `tools/tryout_keeper.py` keeps one tryout armed per market, re-armed at most every two
  hours (two, re-armed every two minutes, during the runs through 2026-11-20 that produced 33 of these 68 loops), so the loop runs often enough to give a distribution; `tryout` is open to [any wallet](#run-a-loop-yourself).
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
| **v4-pool (current)**, since 2026-11-19 | the pool's own `Swap` event | 68 | this README, [`deployments/v4pool.json`](deployments/v4pool.json) |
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
| `deployments/`, `bench/`, `docs/` | addresses of every deployment, measured loops, the paper deployment's README and figures |

## Disclosure

Built by Andri Amaro with the help of an AI coding agent. Tally Desk, the decision source, is an earlier project used
as a dependency, which the rules allow; everything in this repository was written during the buildathon.

License: [MIT](LICENSE).
