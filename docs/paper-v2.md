<div align="center">

# Tally Reactive, paper deployment (v2)

### AI trading verdicts, executed by Reactive Network contracts and closed seconds after the market touches a level

[![Track: Every Second Counts](https://img.shields.io/badge/track-Every%20Second%20Counts-2457d6)](#the-5-second-close)
[![Reactive Omni: Lasna](https://img.shields.io/badge/Reactive%20Omni-Lasna-7b4dc4)](https://lasna.reactscan.net/address/0xD0520576dC13cF7c913563e18A84B521AE07251c)
[![Destination: Base Sepolia](https://img.shields.io/badge/destination-Base%20Sepolia%20(200%20ms%20blocks)-0052ff)](https://sepolia.basescan.org/address/0x76541B1516d8EF923bcab4A7A19626b498eE8cc9)
[![CI](https://github.com/AndriyAmaro/tally-reactive/actions/workflows/ci.yml/badge.svg)](https://github.com/AndriyAmaro/tally-reactive/actions/workflows/ci.yml)
[![Foundry tests: 48 passing](https://img.shields.io/badge/Foundry%20tests-48%20passing-23784a)](#tested-like-it-matters)
[![Mutants: 135 of 135 killed](https://img.shields.io/badge/mutants-135%2F135%20killed-23784a)](#tested-like-it-matters)
[![License: MIT](https://img.shields.io/badge/license-MIT-555)](../LICENSE)

**[Live proof page](https://tally-reactive-bridge.andrifullstackdev.workers.dev/)** &nbsp;|&nbsp;
[For the judges](#what-the-judges-asked-for-and-where-it-is) &nbsp;|&nbsp;
[The 5-second close](#the-5-second-close) &nbsp;|&nbsp;
[What the seconds are worth](#what-the-seconds-are-worth) &nbsp;|&nbsp;
[Audit the bridge](#dont-trust-the-bridge-audit-every-range) &nbsp;|&nbsp;
[Why Reactive Omni](#why-this-needs-reactive-omni) &nbsp;|&nbsp;
[Reproduce](#reproduce)

</div>

> [!NOTE]
> This was the project README until 2026-11-19, kept as it stood that day (its counts and test numbers are from
> then). It describes the paper deployment on Base Sepolia, which keeps running and keeps its own record. The
> current deployment, where the pool's own swaps drive the close on Uniswap v4, is in the [README](../README.md).


<br>

<table>
  <tr><td align="right"><b>5.5&nbsp;s</b></td><td>median from Binance's first trade at a stop or target to the closed position on Base Sepolia, over the 8 closes the fast watch caught, 4 to 8 s each (the figure the live proof page computes); a ninth waited 3 minutes for the minute cron, a bridge bug the public audit caught, now fixed</td></tr>
  <tr><td align="right"><b>4%&nbsp;/&nbsp;25%</b></td><td>of its planned gain a take-profit gives back when it closes 5 minutes after the touch (median / one in ten), measured on 173 real touches of the AI desk's targets; closed 5 seconds after, the median keeps it all (<a href="#what-the-seconds-are-worth">what the seconds are worth</a>)</td></tr>
  <tr><td align="right"><b>1.2&nbsp;s</b></td><td>median Reactive loop from a price range on Base Sepolia, through Lasna, to the closed position (9 real closes); opens land 1.0 to 2.6 s after their verdict (11 real opens)</td></tr>
  <tr><td align="right"><b>36&nbsp;/&nbsp;38</b></td><td>price ranges on-chain that match Binance's candles to the 8th decimal, checked by a public script; the other 2 were read before Binance had finished its candles, and the bridge now waits for them</td></tr>
  <tr><td align="right"><b>135&nbsp;/&nbsp;135</b></td><td>mutants of the five contracts killed by the test suite</td></tr>
  <tr><td align="right"><b>9&nbsp;/&nbsp;9</b></td><td>real positions closed on-chain by the AI ledger's own candle rule, the stop checked first: six at their target, three at their stop</td></tr>
</table>

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="img/loop-dark.png">
  <img src="img/loop-light.png" width="100%" alt="One verdict, end to end: dossier 843, SHORT BTCUSDT, drawn as a map of three rails (off-chain, Base Sepolia, Reactive Lasna). The AI desk decides SHORT (bull 2.48 against bear 6.87); the verdict is sealed on Base Sepolia; the reactive contract requests the open; the position opens 2.0 s after the verdict; 4 h 39 min later Binance trades at the target, the fast watch sends the range 3 s after the trade, the reactive contract closes at target, and the position closes at 72,462.022858 for +200.00, 5 s after the Binance trade. Every on-chain step shows its block and transaction.">
</picture>
<br><sub>Drawn from the <a href="https://tally-reactive-bridge.andrifullstackdev.workers.dev/">live proof page</a> (<code>/api/proof</code>); the source is <a href="img/loop.html"><code>img/loop.html</code></a>.</sub>
</p>

## What the judges asked for, and where it is

| Asked for | Where it is |
|:--|:--|
| **Execution**: reactive transactions and callbacks on-chain | 20 real loops since 2026-11-12 (11 positions opened, 9 closed), every step a transaction on Base Sepolia or Lasna: [the closes](#the-5-second-close), [one verdict end to end](#one-verdict-end-to-end), any loop with `python3 tools/trace.py <seq>` or [`?seq=843`](https://tally-reactive-bridge.andrifullstackdev.workers.dev/?seq=843) |
| **Integration**: the reactive contract does real work | `react()` decides: which verdicts open a position (LONG or SHORT only, no repeat, eight live per symbol at most, none while paused), which range closes one (the ledger's candle rule, stop first), and where coverage has a gap; the vault obeys only its callbacks ([safety rules](#safety-rules-in-the-contracts)) |
| **Usefulness**: a real problem | for anyone who runs a trading agent or a signal service and wants each call opened and closed by its own rule, on time, in public: an AI agent's verdicts become positions closed seconds after the market touches a level, with no keeper bot and no touch lost between two reports ([why it needs Reactive Omni](#why-this-needs-reactive-omni)) |
| **Craft**: readable code, a working demo, docs to follow | 48 Foundry tests, 135 of 135 mutants killed, 26 Worker tests, CI on every push; a [live proof page](https://tally-reactive-bridge.andrifullstackdev.workers.dev/), a public [audit of every price](#dont-trust-the-bridge-audit-every-range), every check [reproducible from a clone](#reproduce) |
| **Every Second Counts**: a working prototype on Base Sepolia | running on its own since 2026-11-12, on real Binance prices ([contracts](#live-on-testnet)) |
| **Every Second Counts**: latency across the full loop, and why it needs Omni | open 1.0 to 2.6 s after its verdict, close 1.0 to 2.8 s after its range (5 to 14 Base blocks); 4 to 8 s from Binance's trade to the closed position on eight of nine touches ([measured](#measured-not-claimed)); what those seconds are worth, on 556 touches of the desk's levels: a take-profit 5 minutes late gives back a median 4% of its gain ([replayed](#what-the-seconds-are-worth)) |

## How it works

[Tally Desk](https://github.com/AndriyAmaro/tally-desk) is an autonomous paper-trading agent that has been running on
its own for weeks: open-weight models argue each decision, a checker tests every claim, a judge rules, and a rules
engine turns the argument into a verdict that is sealed into a hash-chained ledger three times a day.

**Tally Reactive is the layer that acts on those verdicts.** A reactive contract on Reactive Lasna opens a paper
position on Base Sepolia for each sealed LONG or SHORT verdict, closes it when the market touches its stop or its
target, and keeps its view in step with the vault through the vault's own events. Every execution carries the hash of
the dossier that decided it, every loop is timed, and the stop and target rule is the ledger's own candle rule,
checked on-chain.

**Why paper money on a real market.** A testnet pool's price is whatever its last swap made it, so a real swap there
would be a real transaction at a meaningless price, and a stop-loss timed from it would measure a market nobody
trades. Tally keeps the market real and the money paper: positions open and close at the prices Binance actually
traded, by the rule the AI desk's ledger uses, so every touch, every second and every result can be checked against an
exchange. Going live means a vault whose `open` and `close` swap on a DEX instead of recording; the reactive contract
and its rules stay as they are.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="img/how-dark.png">
  <img src="img/how-light.png" width="100%" alt="How it works, in nine steps across four rails (Tally Desk ledger, Worker, Base Sepolia, Reactive Lasna). A verdict opens a position: 1, the Worker reads a new sealed dossier from the ledger; 2, it calls VerdictBoard.publish, which emits VerdictSealed; 3, the event reaches the reactive contract, whose rules run in code (LONG or SHORT only, no repeat, at most eight live per symbol, none while paused); 4, its callback PaperVault.open emits PositionOpened; 5, the reactive contract records the open position. The market closes it: 6, the Worker calls PriceFeed.report, every minute and within seconds of a touch; 7, the reactive contract checks whether the range touched a level, stop first; 8, its callback PaperVault.close emits PositionClosed; 9, the position is finished. Solid arrows are transactions, dashed arrows are events delivered to the reactive contract, the dotted arrow is an off-chain read.">
</picture>
</p>

The bridge decides no outcome: it copies what the ledger sealed and the candles the exchange printed, and every range
it sends can be [audited against Binance](#dont-trust-the-bridge-audit-every-range). What it does set is the timing
(when a range goes out, and so most of the seconds from a trade to its close). Opening and closing are decided
on-chain, by `TallyReactive`, from events.

## The 5-second close

The first two positions reached their targets within 17 seconds of each other on 2026-11-12, four more on
2026-11-14, two hit their stops on 2026-11-15, and one more on 2026-11-16; the fast watch caught eight of the nine. Times are Binance's
one-second candles (the first second that traded at the level) and Base Sepolia block times. The clock starts at a
trade on a real market, not at a swap in a test pool: from the range landing on-chain to the closed position took 1
to 3 seconds; the rest is the time it takes to see the trade.

| Dossier | Level | First trade at the level | Range on-chain | Position closed | Trade to close |
|:--|--:|:--|:--|:--|--:|
| 843 SHORT BTCUSDT | target 72,462.02 | 13:09:48, low 72,446.20 | 13:09:51 ([`0xbcbef518…`](https://sepolia.basescan.org/tx/0xbcbef5189da9c05fcb276d2b1601f50bfd821fab30fd1716e768c9354c7f9f2b)) | 13:09:53 ([`0xf9103714…`](https://sepolia.basescan.org/tx/0xf910371465275159d2ac0354a601f90cffecccc03464bffbff5cc3785ae48670)) | **5 s** |
| 842 SHORT SOLUSDT | target 81.03 | 13:10:05, low 80.89 | 13:10:11 ([`0xa95e129c…`](https://sepolia.basescan.org/tx/0xa95e129cc51dafcc43086a8b6cb589c03e1bf6506f69a2ff8e0ed0fa719498cb)) | 13:10:13 ([`0xdbc50493…`](https://sepolia.basescan.org/tx/0xdbc5049307502d8d2d0553b3e23b1cb464cd5438e77b5090b92fa26d7a229613)) | **8 s** |
| 844 SHORT SOLUSDT | target 77.17 | 11-14 01:32:44, low 77.12 | 01:32:48 ([`0x6d865efe…`](https://sepolia.basescan.org/tx/0x6d865efe39fe8190b33807ddace4bbaac3e5cf43cd5fcd7f7860911108102f4f)) | 01:32:49 ([`0x64fb6e91…`](https://sepolia.basescan.org/tx/0x64fb6e914802e98fd2e9906984903b92fd53df2fd2ff3767b7ee54b20f285524)) | **5 s** |
| 845 SHORT BTCUSDT | target 66,902.92 | 11-14 03:32:00, low 66,722.74 | 03:32:03 ([`0xa9d6d528…`](https://sepolia.basescan.org/tx/0xa9d6d528bd8286ee0397b6495a4e32d894e4a00fc305f06e3c41dbf3a97512ef)) | 03:32:04 ([`0xe2142e59…`](https://sepolia.basescan.org/tx/0xe2142e59f7fa02c76af2c05c38af8bc2a8c83b4d72cd71d5be070846571cde5f)) | **4 s** |
| 846 SHORT ETHUSDT | target 1,820.92 | 11-14 16:11:59, low 1,820.00 | 16:14:58, minute cron ([`0x722a63c5…`](https://sepolia.basescan.org/tx/0x722a63c569727274a276130fd4fa83c1242fff18b8524ea0b0ad9defcb2cdeca)) | 16:15:00 ([`0x5e2aeb36…`](https://sepolia.basescan.org/tx/0x5e2aeb36e15585d25733ea02e71dfceb0e7e1192c4a4d14f85975374a3b00603)) | 181 s |
| 847 SHORT SOLUSDT | target 72.72 | 11-14 16:12:16, low 72.70 | 16:12:18 ([`0xc34e5484…`](https://sepolia.basescan.org/tx/0xc34e54841aabf9b179a35e540c44b29750d06bc3b17cffefa806205297ff2b5f)) | 16:12:21 ([`0x5ef65b54…`](https://sepolia.basescan.org/tx/0x5ef65b54811c41648af6212943566f9b4ec534e942853a885adc26f1034869a5)) | **5 s** |
| 849 SHORT SOLUSDT | stop 70.54 | 11-15 02:15:54, high 70.55 | 02:16:01 ([`0x56d82930…`](https://sepolia.basescan.org/tx/0x56d82930b422f73132774e82002643b83e792a918cb582a536086916fa0e03a0)) | 02:16:02 ([`0x002a4e1e…`](https://sepolia.basescan.org/tx/0x002a4e1ee30200ebf9fbd6b3ae6e268a8f932ba2db24c1aa5b0b0b8ab83939e2)) | **8 s** |
| 848 SHORT ETHUSDT | stop 1,823.69 | 11-15 03:01:26, high 1,824.06 | 03:01:31 ([`0x4d76e553…`](https://sepolia.basescan.org/tx/0x4d76e553830f98566875197874212bff7c1ed71b1e8a37667c92d425afcd6f90)) | 03:01:32 ([`0xb973e564…`](https://sepolia.basescan.org/tx/0xb973e5642fd2feabe308ed07b6799a2c663d4b14439f4bad7be75a0ef7f58306)) | **6 s** |
| 851 SHORT ETHUSDT | stop 1,847.04 | 11-16 14:33:31, high 1,847.08 | 14:33:35 ([`0x3195f458…`](https://sepolia.basescan.org/tx/0x3195f4587685fb54230fef1f37ab21a62130f34907a9ae4dbb2254b85acbd17c)) | 14:33:37 ([`0xd89c49b1…`](https://sepolia.basescan.org/tx/0xd89c49b1e78b17afd8e518718389ef721d2628ba8f89dcb6581d48d38e1fa2c4)) | **6 s** |

Close 846 is the one miss, and the bug was mine. The fast watch saw Binance trade at the target at 16:11:59 and sent a
range ([`0x82a283df…`](https://sepolia.basescan.org/tx/0x82a283df2dc9042b1de778d1a0caf57398acd684f771a8159844ba55f1f136d9))
two seconds later, but it read the last minute's candle before Binance had finished it: the range on-chain says low
1,821.47 where Binance now says 1,820.00, so it missed the touch and the position waited for the minute cron. Measured
afterwards, Binance kept changing one-second candles for up to 1.5 s after they closed (124 of 771 younger reads, none
of 2,979 older ones). Since commit `047990a` the fast watch reads a second 2 s after it closes, which adds about two
seconds to a close, and it never sends a range without the touch it saw. Closes 848 and 849, the first two after the
fix and the first two at a stop, took 6 and 8 seconds, and their ranges match Binance. Close 851, the third stop,
took 6.

> [!NOTE]
> Bitcoin traded below 843's target for **two seconds** (13:09:48 and 13:09:49) and was back above it at 13:09:50. A
> bridge that reported one price a minute, like this project's first deployment, would have needed luck to see it.
> The range carries the low of every second it covers, so the contract saw the touch and closed the position. Each
> close is +200.00, the result the ledger's paper rules give for a target.

The proof page keeps this table live, with every close since the deployment and the median and slowest times.

### One verdict, end to end

Dossier 842 of the ledger: SHORT SOLUSDT, entry 83.68, stop 85.005357, target 81.029287, size 75.45139742. From the
sealed verdict to the closed position (`python3 tools/trace.py 842` prints the same steps from public RPCs, and the
proof page opens this loop at [`?seq=842`](https://tally-reactive-bridge.andrifullstackdev.workers.dev/?seq=842)):

| Chain | Block | Step | Transaction |
|:--|--:|:--|:--|
| Base Sepolia | 57651177 | verdict sealed on the board | [`0xb27b7803…`](https://sepolia.basescan.org/tx/0xb27b78035104b1a69e75bdf9de8f6b3e1208200c0e04f60def957456621e71aa) |
| Lasna | 8132036 | reactive contract decides: open requested | [`0xf3d9d68e…`](https://lasna.reactscan.net/tx/0xf3d9d68e435ce230c39c3b7f9456b34b8eb64d09c987dc989aa98bff1ea357c0) |
| Base Sepolia | 57651182 | vault opens the position, **5 blocks (1.0 s) after the verdict** | [`0x845b9f6b…`](https://sepolia.basescan.org/tx/0x845b9f6b57cfb464dae53c7396fbfd7d002ed7471588b0f9793242b77deb9fc7) |
| Lasna | 8132037 | reactive contract confirms the open; price coverage starts | [`0xfcad8515…`](https://lasna.reactscan.net/tx/0xfcad8515293702cf86866f3e6b7c57219b30cd4aace807faa2eda57c5095cd29) |
| Base Sepolia | 57835715 | fast watch reports the range: Binance traded at 80.89 at 13:10:05 UTC, below the target | [`0xa95e129c…`](https://sepolia.basescan.org/tx/0xa95e129cc51dafcc43086a8b6cb589c03e1bf6506f69a2ff8e0ed0fa719498cb) |
| Lasna | 8166780 | reactive contract decides: close at target | [`0x43ca7ea2…`](https://lasna.reactscan.net/tx/0x43ca7ea226248edb989bc59ec3b0bbd1cb9a7c6b5ec54b8f145d0d5655ada126) |
| Base Sepolia | 57835721 | vault closes at 81.029287, **+200.00**, 6 blocks (1.2 s) after the range | [`0xdbc50493…`](https://sepolia.basescan.org/tx/0xdbc5049307502d8d2d0553b3e23b1cb464cd5438e77b5090b92fa26d7a229613) |
| Lasna | 8166781 | reactive contract confirms: position finished | [`0xae983253…`](https://lasna.reactscan.net/tx/0xae983253e8214d23e08df71448f57a6268249c48cf4e9bbebed59bc78df2b6b7) |

Block numbers give the order. Times shown on the proof page are each chain's block timestamps, and Lasna's
clock can read about a second ahead of Base Sepolia's, so a reaction may show a second before its origin.

Between the open and the touch, two 4-hour heartbeat ranges moved 842's coverage without touching a level (the first:
low 82.50, high 83.55, [`0x2715b615…`](https://sepolia.basescan.org/tx/0x2715b6151f66841d094b0372fc8a40c1b47244f2628f93f25a42c990dbffc8d7)).
842 was sealed at 00:51 UTC, two hours before this deployment; Binance's one-minute candles show no touch of either
level between the sealing and the open (low 82.94, high 83.92), so opening it late changes nothing.

## What the seconds are worth

A paper position closes at its level by the ledger's rule, however late the close comes. A real exit would not: it
fills at whatever the market trades when the order lands. To put a number on the seconds, `tools/seconds.py` replays
every stop and target the AI desk has set since 2026-10-17 against Binance's one-second candles: 558 verdicts, 556
touches (173 targets, 383 stops). For each touch it finds the first second Binance traded at the level, then reads the
market 5 seconds later (this project's median close), 15 seconds later (about where the same exit would land
if Reactive waited a ~7 s block or two, as on its previous version), 1 and 5 minutes later (the usual cadences of a keeper or a cron
job that polls), and 15 minutes later.

| Exit after the touch | Target: gain given back, median | one in ten, at least | Stop: loss beyond the plan, median | one in ten, at least |
|:--|--:|--:|--:|--:|
| 5 s | -0.4% | 5.7% | 1.1% | 8.3% |
| 15 s | -0.5% | 9.6% | 0.9% | 12.8% |
| 1 min | 2.2% | 17.6% | -1.2% | 16.2% |
| 5 min | 4.1% | 25.4% | -3.8% | 24.0% |
| 15 min | 9.3% | 30.3% | -7.6% | 37.1% |

Shares are of the move the verdict planned: entry to target (a median 183 basis points) or entry to stop (102).
Negative means the exit would have filled better than the level.

- **Touches are brief.** The price stayed at or beyond the level for a median of 8 seconds; 42% of touches lasted 5
  seconds or less, 60% 15 seconds or less, and 84% a minute or less. Bitcoin's touch of 843's target lasted two.
- **A late take-profit gives the profit back.** Closed 5 seconds after the touch, the median target exit keeps all of
  its planned gain. A keeper that looks once a minute gives back a median 2.2% of it, one that looks every 5 minutes
  4.1%, and one exit in ten gives back a quarter or more. Even 15 seconds late, one exit in ten gives back 9.6%, against
  5.7% at 5 seconds.
- **A late stop-loss is a gamble.** The median stop exit does not get worse with time (prices often bounce off a
  stop), but the bad tail grows: one exit in ten loses at least 8% more than planned after 5 seconds, 13% after 15,
  16% after a minute, 24% after five.

`python3 tools/seconds.py` reruns it from the public ledger and Binance's public candles in about a minute; the numbers
move as the desk adds verdicts.

## Why this needs Reactive Omni

- **The key that reports prices does not pick outcomes.** The Worker's testnet key posts sealed verdicts and price
  ranges; as the contracts' owner it can also pause new opens (never a close) and withdraw unused gas money. It
  cannot open or close a position: the vault does that only on a callback from the Reactive proxy on behalf of
  `TallyReactive`, and that contract decides by the ledger's own rule. The key could still report a false range (the
  feed checks a range's shape, not the market), but that lie would stay on-chain for good and fail
  `tools/audit_ranges.py`, which checks every range against Binance. A keeper bot doing the same job would pick
  outcomes in private; here every input is public and auditable, and the decision is code on Lasna.
- **Fast enough to act on a market.** Omni runs `react()` about a second after the origin event, with instant
  finality, so the real loops on Base Sepolia land in 5 to 14 blocks: an open 1.0 to 2.6 s after its verdict, a close
  1.0 to 2.8 s after its range (20 loops so far). On eight of the nine real touches, the positions closed 4
  to 8 seconds (median 5.5) after Binance first traded at the level, and most of that was the time to see the trade, not the chain.
  On the previous version's ~7 s blocks, a block or two of waiting would push that exit toward 15 s: by then 60% of the
  desk's touches were over, and one take-profit exit in ten gave back 9.6% of its gain instead of 5.7%
  ([what the seconds are worth](#what-the-seconds-are-worth)).
- **Driven by events, with no polling.** Verdicts, ranges and the vault's own confirmations are events; the reactive
  contract keeps its view of each position in step with the vault from them.
- **Why not a keeper contract on Base?** Here the feed and the vault share Base Sepolia, so the fair comparison is a
  contract that checks the candle rule inside `PriceFeed.report()`: the same trust, and about a second faster. What
  the reactive contract adds is a decision that lives apart from both. It reads the board, the feed and the vault's own
  confirmations as events, keeps its view of every position in step with them, and the vault takes orders from
  nothing else; neither the feed nor the vault knows the other exists, and a vault on another chain Reactive reaches
  would be served the same way, with no bridge. We kept one chain to measure the loop on Base's 200 ms blocks; the
  second it costs is in the table below.

## What the first live run taught us

The first deployment ([`deployments/base_sepolia-v1.json`](../deployments/base_sepolia-v1.json)) carried single prices:
one price a minute, reported after a 0.20% move. It opened dossier 841 (SHORT ETHUSDT, target 2036.939287) **7
blocks (1.4 s) after the verdict was sealed**, and then it missed the close:

- At 23:13 UTC on 2026-11-11, Binance printed a low of **2035.83**, below the target. By the ledger's rule (a
  candle's low or high touching a level), position 841 closed at its target for +200.00.
- The v1 feed saw 2040.75 that minute, and the 0.20% rule held back anything closer. The vault kept 841 open.
- Reporting every 0.20% move also cost about 8 reactive transactions an hour: the reactive contract spent its
  0.5 lREACT in about 4 hours, went into debt, and stopped receiving events until the debt was covered.

So v2 reports **ranges**: the low, the high and the close of every minute between `fromTime` and `toTime`. A range
holds every price touched in its window, so no touch can fall between two reports, and the contract applies the
ledger's own candle rule to it. The data comes from **Binance**, the ledger's own source: Kraken's low in the same
minute was 2036.99, five cents above the target, so even the right rule on another exchange's candles would have
missed it.

## The price path

- **Coverage.** Each position is covered from the first whole minute after its open. A range is applied to a
  position only from its coverage on, so a price from before the open can never close it (it is refused and flagged,
  code 12). A range that leaves time unchecked is still applied, and the gap is flagged on Lasna (code 11).
- **When a range is sent.** The Worker grows the range minute by minute and sends it only when it touches a level,
  when a newer position needs its own start, or every 4 hours while a position is open. Gaps and fallbacks are
  visible on-chain, so the bridge can be lazy but it cannot be selective without leaving a trace.
- **Fast watch.** When the last minute traded within 0.50% of a stop or a target, the Worker arms a watch that reads
  one-second candles every second, for every armed symbol at once, and sends the range at the first touched second
  instead of waiting for the minute to close. The range still covers every second since the coverage (whole minutes
  from 1m candles, the edges from 1s candles), so the contract's rules do not change. The second Binance traded at
  the level is kept, and the page shows the time from that trade to the close.
- **A range that starts mid-minute.** A fast range ends at a second, so the next range can start mid-minute; the
  Worker fills those seconds from Binance's one-second candles. A fallback source has no such candles, so its range
  starts at the next minute and the reactive contract flags the gap (code 11).
- **Source.** Binance klines, fetched by a Cloudflare Durable Object pinned to Europe (Binance answers US data
  centers with HTTP 451). Kraken and Coinbase are fallbacks, and every `PriceRange` names its source.
- **Bounds in the contract.** Ranges never overlap or rewind, span at least a minute, and cannot end more than two
  minutes past the block's time (room for clock skew).

### Don't trust the bridge: audit every range

The Worker is the one part of the loop that is not a contract, so every range it sends can be checked against the
exchange. `python3 tools/audit_ranges.py` reads each `PriceRange` from the feed's events on Base Sepolia, rebuilds its
window from Binance's public candles with the same rule (whole minutes from 1m candles, partial minutes from 1s
candles) and compares the low, the high and the close to the 8th decimal. Standard library and public endpoints
only, no key, about a minute (run on 2026-11-17):

```
symbol   from (UTC)     to (UTC)       source   result
SOLUSDT  11-12 02:56:00 11-12 06:57:00 binance  matches (low 82.5, high 83.55, close 82.59)
SOLUSDT  11-12 06:57:00 11-12 10:57:00 binance  matches (low 82.58, high 83.5, close 82.97)
BTCUSDT  11-12 08:31:00 11-12 12:31:00 binance  matches (low 72734.71, high 73631.64, close 72881.22)
BTCUSDT  11-12 12:31:00 11-12 13:09:49 binance  matches (low 72446.2, high 73029.94, close 72446.2)
SOLUSDT  11-12 10:57:00 11-12 13:10:09 binance  matches (low 80.82, high 83.07, close 80.85)
SOLUSDT  11-13 17:41:00 11-13 21:41:00 binance  matches (low 79.03, high 80.59, close 79.23)
SOLUSDT  11-13 21:41:00 11-14 01:32:45 binance  matches (low 77.12, high 79.29, close 77.16)
BTCUSDT  11-13 22:06:00 11-14 02:06:00 binance  matches (low 67865.0, high 68485.12, close 68256.01)
BTCUSDT  11-14 02:06:00 11-14 03:32:01 binance  matches (low 66722.74, high 68295.7, close 66784.29)
ETHUSDT  11-14 02:36:00 11-14 06:36:00 binance  matches (low 1878.75, high 1916.85, close 1905.83)
ETHUSDT  11-14 06:36:00 11-14 10:36:00 binance  matches (low 1889.5, high 1919.76, close 1907.68)
ETHUSDT  11-14 10:36:00 11-14 14:36:00 binance  matches (low 1845.0, high 1912.68, close 1852.54)
SOLUSDT  11-14 10:41:00 11-14 14:42:00 binance  matches (low 73.71, high 76.06, close 74.0)
ETHUSDT  11-14 14:36:00 11-14 16:12:00 binance  DIFFERS: low on-chain 1821.47 Binance 1820.0, close on-chain 1822.0 Binance 1820.05  0x82a283df2dc9042b1de778d1a0caf57398acd684f771a8159844ba55f1f136d9
SOLUSDT  11-14 14:42:00 11-14 16:12:17 binance  DIFFERS: low on-chain 72.71 Binance 72.7  0xc34e54841aabf9b179a35e540c44b29750d06bc3b17cffefa806205297ff2b5f
ETHUSDT  11-14 16:12:00 11-14 16:14:00 binance  matches (low 1815.35, high 1829.28, close 1828.42)
ETHUSDT  11-14 21:41:00 11-15 01:41:00 binance  matches (low 1712.0, high 1795.03, close 1717.79)
SOLUSDT  11-15 02:12:00 11-15 02:15:57 binance  matches (low 69.86, high 70.55, close 70.52)
ETHUSDT  11-15 01:41:00 11-15 03:01:27 binance  matches (low 1711.08, high 1824.06, close 1824.06)
BTCUSDT  11-15 09:41:00 11-15 13:41:00 binance  matches (low 65184.35, high 65800.75, close 65414.0)
...      (18 more ranges to 11-17 05:41, all matching)

38 ranges, 2 differ from Binance
```

A bridge that invented a touch, hid one, or shifted a window would show up here as a difference. Two did: the fast
ranges of 2026-11-14 16:12 read candles Binance was still filling in, the miss that [close 846](#the-5-second-close)
explains. They stay on-chain as they are; the bridge now reads a second only once Binance has stopped changing it.

## Measured, not claimed

**Loop latency** (origin event, `react()` on Lasna, callback on the destination). The real loops, each with its
blocks and transactions on the proof page:

| Loop | Loops | Blocks | Seconds | Median |
|:--|--:|--:|--:|--:|
| verdict sealed to position opened | 11 | 5 to 13 | 1.0 to 2.6 s | 1.8 s |
| range on-chain to position closed | 9 | 5 to 14 | 1.0 to 2.8 s | 1.2 s |

Before the first verdict, a synthetic probe (`src/probe`: a ping on Base Sepolia, `react()` on Lasna, a pong
callback, no business logic) measured the bare loop with `tools/bench.py`, which records the three transaction
hashes of every loop in [`bench/`](../bench/):

| Destination | Block time | Loops | p50 | p95 | max |
|:--|--:|--:|--:|--:|--:|
| Base Sepolia | 0.2 s | 22 | 1.6 s | 2.0 s | 2.2 s |

On Base Sepolia, with 200 ms blocks, the probe's loop lands in 5 to 11 blocks and the real ones in 5 to 14. Once a
range that touches a level reaches the chain, the close follows in about a second, with no keeper bot. Near a level,
the fast watch sends that range a few seconds after Binance trades at it: on eight of the nine live touches, 2 to 7
seconds, and **4 to 8 seconds (median 5.5) from the trade to the closed position**. Farther away, the minute cron sends it within a
minute or two of the touch. The proof page keeps a running table of every close with its seconds.

**Cost of one position:** four reactive transactions (verdict, open confirmed, range at a level, close confirmed) and
two callbacks (open, close), asserted by a test. Measured on Lasna: about 0.0122 lREACT per reactive transaction
(about 122k gas at 100 gwei). Between touches, a symbol with open positions costs one range every 4 hours, so the
cost follows the positions and the market, not the clock: a heartbeat range costs the reactive contract 0.0126
lREACT, so a quiet symbol costs about 0.076 lREACT a day. The v1 price rule cost about 2.3 lREACT a day.

## Same result as the ledger

The vault applies the ledger's paper rules: entry at the verdict's entry, exit at the stop or the target (the stop
first if one range touches both), result `(exit - entry) * direction * size`, in 8-decimal fixed point. A test replays
dossier 841 and gets exactly the ledger's numbers: **+200.00000007** at the target, **-99.9999979** at the stop,
including a wick to the target that closes back inside the range.

One difference is by design: the ledger checks hourly candles and the vault checks minute candles. If both levels are
touched inside the same hour, the ledger counts the stop; the vault knows which minute came first.

## Safety rules, in the contracts

- Callbacks are accepted only from the Reactive callback proxy **and** only on behalf of our reactive contract.
- Verdicts come from one publisher, in strictly increasing sequence, with the stop and target on the right sides.
- `react()` accepts logs only from the board, the feed and the vault, on the expected chain; a forged close from any
  other contract is refused.
- Prices come from one reporter, as well-formed ranges that never overlap or rewind; each names its source.
- Pausing blocks new positions only; a close always goes through, so a pause can never trap a position.
- At most eight live positions per symbol, which bounds the loop a range runs inside `react()`.
- A callback delivered twice closes the position once; the vault reports the repeat as an event.
- The vault reports business problems as events instead of reverting, so the reactive contract learns the outcome of
  every callback that runs. A callback that never runs (the vault in debt) leaves its position waiting in Opening or
  Closing, which is why the Worker covers debt and keeps the vault funded.
- Unspent test funds can be withdrawn by the owner; debt can be covered by anyone.

## Tested like it matters

- **48 Foundry tests** drive the whole loop: verdicts, opens, ranges, closes at the stop and at the target, wicks,
  gaps, pauses, caps, forged logs, repeated callbacks and the candle rule at a level exactly.
- **[`test/LoopSim.sol`](../test/LoopSim.sol) runs an Omni loop inside Foundry.** The official test library is not
  migrated to Omni yet, so the simulator records subscriptions, delivers subscribed events to `react()`, and delivers
  callbacks through the proxy with the first argument set to the reactive contract, the way the network does, until
  the loop settles. It remembers every log, so a test can assert that a flag was raised. Any Omni project can copy it.
- **Mutation testing: 135 of 135 mutants killed** (the full run: [`docs/mutation.txt`](mutation.txt); a 136th
  does not compile). [`tools/mutate.py`](../tools/mutate.py) breaks one thing at a time in
  the five contracts (a comparison flipped or loosened, a sign swapped, a condition negated, a guard disabled) and
  checks that a test fails. The first run killed 108 and named 25 survivors: the candle rule at a level exactly,
  levels at the entry, the trigger price reported, forged logs, a repeated callback and four constructor guards that
  a test meant to cover but never reached. Each one has a test now.
- **26 tests of the Worker's pure logic**, on the first live verdicts and closes.

## Live on testnet

| Contract | Chain | Address |
|:--|:--|:--|
| `VerdictBoard` | Base Sepolia | [`0x3bd9c1D3A048aAa726bAB7AAEc6ca7FC8cCb1594`](https://sepolia.basescan.org/address/0x3bd9c1D3A048aAa726bAB7AAEc6ca7FC8cCb1594) |
| `PriceFeed` | Base Sepolia | [`0xB69ADFC80f8Bf34c741E394be2d63625F11b4b86`](https://sepolia.basescan.org/address/0xB69ADFC80f8Bf34c741E394be2d63625F11b4b86) |
| `PaperVault` | Base Sepolia | [`0x76541B1516d8EF923bcab4A7A19626b498eE8cc9`](https://sepolia.basescan.org/address/0x76541B1516d8EF923bcab4A7A19626b498eE8cc9) |
| `TallyReactive` | Reactive Lasna | [`0xD0520576dC13cF7c913563e18A84B521AE07251c`](https://lasna.reactscan.net/address/0xD0520576dC13cF7c913563e18A84B521AE07251c) |

The **[live proof page](https://tally-reactive-bridge.andrifullstackdev.workers.dev/)** shows every verdict since the
deployment, its loop drawn across both chains with a link to each transaction, and the measured time to open and to
close; every closed position, timed from the trade to the close; why the agent decided (the analysts' claims, the
checker, the judge, the models and their cost), with a button that recomputes the dossier's hash in your browser and
compares it with the hash sealed on-chain; what the system has done unattended; the price ranges sent per symbol; and
the balances and debts of both paying contracts. The Worker indexes the contracts' events from public RPCs into a
journal (a Durable Object) every 2 minutes, so a page view reads one stored snapshot and never an RPC; the raw data is
at [`/api/proof`](https://tally-reactive-bridge.andrifullstackdev.workers.dev/api/proof).

## Reproduce

```bash
git clone --recurse-submodules https://github.com/AndriyAmaro/tally-reactive && cd tally-reactive
forge test                                          # 48 tests, the full loop included
python3 tools/trace.py 842                          # one verdict through both chains, from public RPCs
python3 tools/trace.py 841 --deployment base_sepolia-v1   # the first loop, on the retired deployment
python3 tools/audit_ranges.py                       # every on-chain price range against Binance's candles
python3 tools/seconds.py                            # every stop and target the desk set, against Binance's 1 s candles
python3 tools/mutate.py src/*.sol                   # mutation testing (run it on a copy: it rewrites files)
python3 tools/bench.py --net base_sepolia --pings 20     # needs the testnet key: sends pings
(cd services/bridge-worker && npm ci && npm test)   # the Worker's pure logic (26 tests)
```

`api.binance.com` refuses US addresses; the Python tools then read the same candles from Binance's public
market-data mirror (`data-api.binance.vision`).

Deploy your own: `script/deploy.sh` (board, feed and vault on Base Sepolia, the reactive contract on Lasna, then the
vault wired in). The key is read from a file outside the repository and never printed.

### Plug in your own agent

Nothing on-chain knows about Tally Desk. Any decision source that can sign a transaction can drive the loop: deploy
your own set, then have your agent call `VerdictBoard.publish(seq, symbol, action, entry, stop, target, size,
dossierHash)` once per decision, with a strictly increasing `seq`, an action (0 flat, 1 long, 2 short, 3 watch),
8-decimal prices and the SHA-256 of whatever document justifies the decision. The board refuses levels on the wrong
side of the entry; the reactive contract applies the risk rules, opens the position and closes it on the price ranges.
In the Worker, `pendingDossiers` and `publishArgs` are the only code that reads Tally Desk's ledger.

## Repository map

| Path | What it is |
|:--|:--|
| `src/TallyReactive.sol` | the reactive contract on Lasna: opens, closes, confirms, tracks price coverage |
| `src/PaperVault.sol` | the callback contract: paper positions with the ledger's rules |
| `src/VerdictBoard.sol`, `src/PriceFeed.sol` | where verdicts and price ranges enter the destination chain |
| `src/Verdicts.sol` | the shared rules: levels, the candle rule, result |
| `src/probe/` | the latency probe (ping, react, pong) |
| `test/` | Foundry tests and the loop simulator |
| `services/bridge-worker/` | the Cloudflare Worker: the bridge every minute, the Binance relay and fast watch, the proof journal and page |
| `tools/` | `trace.py` (one verdict, both chains), `audit_ranges.py` (every range against Binance), `seconds.py` (what the seconds are worth), `mutate.py` (mutation testing), `bench.py` (latency), `deploy_blocks.py` |
| `deployments/`, `bench/` | public addresses (v2 and the retired v1) and measured loops |
| `img/` | the README figures: HTML sources, `render.py` (headless Chrome at 2x) and the PNGs |

## Disclosure

Built by Andri Amaro with the help of an AI coding agent. Tally Desk, the decision source, is an earlier project used
as a dependency, which the rules allow; everything in this repository was written during the buildathon.

License: [MIT](../LICENSE).
