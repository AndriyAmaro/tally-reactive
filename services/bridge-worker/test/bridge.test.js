import { test } from "node:test";
import assert from "node:assert/strict";
import { CANDLE_SOURCES, HEARTBEAT_S, alignTarget, binanceKlines, dossiersFromTail, fastRange, fastWindow, fixed8, hit, isqrt, nearLevel, planRange, priceOfSqrt, publishArgs, rangeOf, sqrtPriceOf, symbol32, topUp, windowPieces } from "../src/bridge.js";

test("every candle source builds its URL and reads its own answer (samples from 2026-11-12)", () => {
  const binance = CANDLE_SOURCES.find((s) => s.name === "binance");
  assert.equal(CANDLE_SOURCES[0], binance, "the ledger's own source comes first");
  const b = [[1794438780000, "2040.01", "2040.50", "2035.83", "2036.40", "812.1", 1794438839999, "0", 100, "0", "0", "0"]];
  assert.deepEqual(binance.read(b), [{ t: 1794438780, h: 204050000000n, l: 203583000000n, c: 203640000000n }]);
  assert.throws(() => binance.read({ code: 0, msg: "Service unavailable from a restricted location" }), /restricted/);
  assert.match(binance.url("ETHUSDT", 1794438780), /^https:\/\/api-gcp\.binance\.com\/api\/v3\/klines\?symbol=ETHUSDT&interval=1m&startTime=1794438780000&limit=1000$/);
  const kraken = CANDLE_SOURCES.find((s) => s.name === "kraken");
  const coinbase = CANDLE_SOURCES.find((s) => s.name === "coinbase");
  const k = { error: [], result: { ETHUSDT: [[1794451320, "2056.34", "2058.13", "2056.34", "2058.13", "2056.41", "1.48", 3]], last: 1794451260 } };
  assert.deepEqual(kraken.read(k), [{ t: 1794451320, h: 205813000000n, l: 205634000000n, c: 205813000000n }]);
  assert.throws(() => kraken.read({ error: ["EGeneral:Too many requests"], result: {} }), /Too many requests/);
  const cb = [[1794451440, 2058.51, 2058.98, 2058.6, 2058.7, 4.35], [1794451380, 2057.1, 2057.9, 2057.2, 2057.5, 1.1]];
  assert.deepEqual(coinbase.read(cb).map((c) => c.t), [1794451380, 1794451440]); // oldest first
  assert.equal(coinbase.read(cb)[1].l, 205851000000n);
  assert.match(kraken.url("BTCUSDT", 1794451320), /pair=XBTUSDT&interval=1&since=1794451260$/);
  assert.match(coinbase.url("ETHUSDT", 1794451320, 1794451500), /ETH-USDT\/candles\?granularity=60&start=2026-11-12T02:42:00Z&end=2026-11-12T02:45:00Z$/);
});

test("fixed8 is exact on the ledger's numbers", () => {
  assert.equal(fixed8(2083.75), 208375000000n);
  assert.equal(fixed8(2107.155356), 210715535600n);
  assert.equal(fixed8(4.27252625), 427252625n);
  assert.equal(fixed8("2075.85000000"), 207585000000n);
  assert.equal(fixed8(0.10233783), 10233783n);
  assert.throws(() => fixed8(-1));
  assert.throws(() => fixed8(1e-9)); // exponent notation is refused, never silently misread
});

test("symbol32 matches the bytes32 the contracts index", () => {
  assert.equal(symbol32("ETHUSDT"), "0x4554485553445400000000000000000000000000000000000000000000000000");
});

test("publishArgs carries levels for positions and zeros otherwise", () => {
  const short = { seq: 841, hash: "f9fb4f61d00d824608b3edd41d443c9fe7fa9579f28f5f2729e082ce02f78192",
    evidence: { symbol: "ETHUSDT" }, verdict: { action: "SHORT", entry: 2083.75, stop: 2107.155356, take_profit: 2036.939287, size: 4.27252625 } };
  assert.deepEqual(publishArgs(short), [841n, symbol32("ETHUSDT"), 2, 208375000000n, 210715535600n, 203693928700n, 427252625n,
    "0xf9fb4f61d00d824608b3edd41d443c9fe7fa9579f28f5f2729e082ce02f78192"]);
  const watch = { ...short, verdict: { action: "WATCH_REVERSAL", entry: 1, stop: 1, take_profit: 1, size: 1 } };
  assert.deepEqual(publishArgs(watch).slice(2, 7), [3, 0n, 0n, 0n, 0n]);
  assert.throws(() => publishArgs({ ...short, verdict: { action: "BUY" } }));
});

test("hit is the contract's candle rule, stop first", () => {
  assert.equal(hit(2, 2030n, 2050n, 2107n, 2036n), 2); // short: the low reached the target
  assert.equal(hit(2, 2030n, 2110n, 2107n, 2036n), 1); // both: the stop wins
  assert.equal(hit(1, 94n, 99n, 95n, 110n), 1); // long: the low fell through the stop
  assert.equal(hit(1, 96n, 99n, 95n, 110n), 0);
});

// A SHORT like dossier 841, covered from T; minutes of ETH between the levels unless a test says otherwise.
const T = 1_800_000_000;
const short841 = { side: 2, coveredUntil: T, stop: 210715535600n, target: 203693928700n };
const minutes = (from, count, low = 205000000000n, high = 206000000000n) =>
  Array.from({ length: count }, (_, i) => ({ t: from + 60 * i, l: low, h: high, c: (low + high) / 2n }));

test("planRange waits while the range touches nothing", () => {
  assert.equal(planRange({ feedCoveredUntil: 0, positions: [short841], candles: minutes(T, 30), nowS: T + 30 * 60 + 5 }), null);
  assert.equal(planRange({ feedCoveredUntil: 0, positions: [], candles: minutes(T, 30), nowS: T + 1805 }), null);
});

test("planRange reports a wick to the target over every minute since the coverage, closed minutes only", () => {
  const candles = [...minutes(T, 9), { t: T + 540, l: 203600000000n, h: 205500000000n, c: 205400000000n }, ...minutes(T + 600, 1)];
  const plan = planRange({ feedCoveredUntil: 0, positions: [short841], candles, nowS: T + 600 + 30 }); // T + 600 still open
  assert.deepEqual(plan, { from: T, to: T + 600, low: 203600000000n, high: 206000000000n, close: 205400000000n, why: "touch" });
});

test("planRange sends a heartbeat range after four quiet hours", () => {
  const plan = planRange({ feedCoveredUntil: T, positions: [short841], candles: minutes(T, 240), nowS: T + HEARTBEAT_S + 1 });
  assert.equal(plan.why, "heartbeat");
  assert.equal(plan.to - plan.from, HEARTBEAT_S);
});

test("planRange ends a range where a newer position starts, so the two never share a minute", () => {
  const newer = { side: 1, coveredUntil: T + 600, stop: 1n, target: 999999999999999n };
  const plan = planRange({ feedCoveredUntil: T, positions: [short841, newer], candles: minutes(T, 20), nowS: T + 1200 });
  assert.deepEqual([plan.from, plan.to, plan.why], [T, T + 600, "open"]);
  const after = planRange({ feedCoveredUntil: T + 600, positions: [{ ...short841, coveredUntil: T + 600 }, newer],
    candles: [...minutes(T + 600, 5), { t: T + 900, l: 203000000000n, h: 205000000000n, c: 204000000000n }], nowS: T + 960 });
  assert.deepEqual([after.from, after.to, after.why], [T + 600, T + 960, "touch"]);
});

test("planRange starting mid-minute after a fast range covers the seconds to the next minute from one-second candles", () => {
  const from = T + 600 + 37; // a fast range closed another position at T + 600 + 37
  const position = { ...short841, coveredUntil: T };
  const quiet = planRange({ feedCoveredUntil: from, positions: [position], candles: minutes(T + 660, 5), nowS: T + 960 });
  assert.equal(quiet, null); // nothing touched, nothing to send yet
  const head = [{ t: from + 5, l: 203600000000n, h: 205500000000n, c: 205000000000n }]; // the wick is in the head only
  const plan = planRange({ feedCoveredUntil: from, positions: [position], candles: minutes(T + 660, 5), head, nowS: T + 960 });
  assert.deepEqual([plan.from, plan.to, plan.low, plan.why], [from, T + 960, 203600000000n, "touch"]);
});

test("planRange ends a range where the candles end, when a source caps its answer", () => {
  const capped = [...minutes(T, 999), { t: T + 999 * 60, l: 203000000000n, h: 205000000000n, c: 204000000000n }]; // 1000 candles
  const plan = planRange({ feedCoveredUntil: T, positions: [short841], candles: capped, nowS: T + 1200 * 60 });
  assert.deepEqual([plan.from, plan.to, plan.why], [T, T + 1000 * 60, "touch"]);
  const quiet = planRange({ feedCoveredUntil: T, positions: [short841], candles: minutes(T, 1000), nowS: T + 1200 * 60 });
  assert.deepEqual([quiet.to, quiet.why], [T + 1000 * 60, "heartbeat"]);
});
test("planRange starts at the newest position when the feed is behind, and at the data when the data starts late", () => {
  const late = { ...short841, coveredUntil: T + 3600 };
  const touch = [{ t: T + 3600, l: 203000000000n, h: 205000000000n, c: 204000000000n }];
  assert.equal(planRange({ feedCoveredUntil: T, positions: [late], candles: touch, nowS: T + 3660 }).from, T + 3600);
  const gap = [{ t: T + 600, l: 203000000000n, h: 205000000000n, c: 204000000000n }];
  assert.equal(planRange({ feedCoveredUntil: 0, positions: [short841], candles: gap, nowS: T + 660 }).from, T + 600);
});

// Dossier 842: SHORT SOLUSDT, stop 85.005357, target 81.029287, covered from 1794452160.
const short842 = { side: 2, coveredUntil: 1794452160, stop: 8500535700n, target: 8102928700n };
const sec = (t, l, h, c = l) => ({ t, l, h, c });

test("nearLevel arms within 0.50% of a stop or a target, not farther", () => {
  assert.equal(nearLevel([short842], 8295000000n), false); // 82.95: 2.4% above the target
  assert.equal(nearLevel([short842], 8143000000n), true); // 81.43: 0.49% above the target
  assert.equal(nearLevel([short842], 8460000000n), true); // 84.60: 0.48% under the stop
  assert.equal(nearLevel([], 8143000000n), false);
});

test("fastWindow sends at the first touched second, from the coverage to the last settled second", () => {
  const T = 1794452160;
  const seconds = [sec(T + 100, 8110000000n, 8120000000n), sec(T + 101, 8102000000n, 8111000000n), sec(T + 102, 8105000000n, 8106000000n)];
  assert.deepEqual(fastWindow({ feedCoveredUntil: 0, positions: [short842], seconds, nowS: T + 105 }), { from: T, to: T + 103, touchAt: T + 101 });
  assert.equal(fastWindow({ feedCoveredUntil: 0, positions: [short842], seconds, nowS: T + 104 }).to, T + 102, "a second is read once settled");
  assert.equal(fastWindow({ feedCoveredUntil: 0, positions: [short842], seconds, nowS: T + 103 }), null, "the touched second is still settling");
  assert.equal(fastWindow({ feedCoveredUntil: 0, positions: [short842], seconds: [seconds[0]], nowS: T + 103 }), null, "no touch");
  const early = [sec(T + 30, 8100000000n, 8110000000n)];
  assert.equal(fastWindow({ feedCoveredUntil: 0, positions: [short842], seconds: early, nowS: T + 40 }), null, "under a minute: wait");
  const newer = { ...short842, coveredUntil: T + 60 };
  assert.equal(fastWindow({ feedCoveredUntil: 0, positions: [short842, newer], seconds, nowS: T + 103 }), null, "split first");
  assert.equal(fastWindow({ feedCoveredUntil: T + 90, positions: [short842], seconds, nowS: T + 160 }), null, "under a minute since the feed");
});

test("fastRange adds the seconds already read and waits when the range misses the touch (dossier 846)", () => {
  // SHORT ETHUSDT, target 1820.915713: at 16:12:01 UTC Binance's 16:11 one-minute candle still read low 1821.47 and
  // close 1822, while its 16:11:59 one-second candle had traded at 1820.00
  const T = 1794672660;
  const short846 = { side: 2, coveredUntil: T - 60, stop: 190000000000n, target: 182091571300n };
  const window = { from: T - 60, to: T + 60, touchAt: T + 59 };
  const stale = [sec(T - 60, 182300000000n, 182500000000n), { t: T, l: 182147000000n, h: 182400000000n, c: 182200000000n }];
  const seconds = [sec(T + 58, 182110000000n, 182130000000n), { t: T + 59, l: 182000000000n, h: 182120000000n, c: 182005000000n }];
  assert.deepEqual(fastRange(window, [short846], stale, seconds), { low: 182000000000n, high: 182500000000n, close: 182005000000n });
  assert.equal(fastRange(window, [short846], stale, []), null, "the stale minute alone misses the touch: wait");
  assert.equal(fastRange(window, [short846], stale, [sec(T - 61, 181000000000n, 181000000000n)]), null, "a second before the window does not count");
});

test("windowPieces fetches whole minutes as 1m and the edges as 1s; rangeOf merges them", () => {
  assert.deepEqual(windowPieces(1794452160, 1794452263), [["1m", 1794452160, 1794452220], ["1s", 1794452220, 1794452263]]);
  assert.deepEqual(windowPieces(1794452170, 1794452340), [["1s", 1794452170, 1794452220], ["1m", 1794452220, 1794452340]]);
  assert.deepEqual(windowPieces(1794452170, 1794452230), [["1s", 1794452170, 1794452220], ["1s", 1794452220, 1794452230]]);
  assert.deepEqual(rangeOf([sec(1, 5n, 9n, 6n), sec(2, 4n, 7n, 5n)]), { low: 4n, high: 9n, close: 5n });
  assert.match(binanceKlines("SOLUSDT", "1s", 1794452220, 1794452263), /interval=1s&startTime=1794452220000&endTime=1794452262999&limit=1000$/);
});

test("topUp refills a low contract only while the wallet keeps its gas reserve", () => {
  assert.equal(topUp(5n, 10n, 20n, 100n, 5n), 20n);
  assert.equal(topUp(10n, 10n, 20n, 100n, 5n), 0n); // not low
  assert.equal(topUp(5n, 10n, 20n, 24n, 5n), 0n); // the wallet would drop under its reserve
  assert.equal(topUp(5n, 10n, 20n, 25n, 5n), 20n);
});

test("dossiersFromTail drops the partial first line and keeps new seqs in order", () => {
  const text = 'eq": 838}\n{"seq": 841}\n{"seq": 840}\n{"seq": 839}\n';
  assert.deepEqual(dossiersFromTail(text, 840).map((d) => d.seq), [840, 841]);
});

test("pool prices match the chain: the BTC pool was initialized at 64,231.81 and reads back sqrtPriceX96 20079581818803586711148048517320", () => {
  // tBTC 0xe9A3… sorts below tUSD 0xEb9f…, so the asset is token0
  assert.equal(sqrtPriceOf(6423181000000n, true), 20079581818803586711148048517320n);
  assert.equal(priceOfSqrt(20079581818803586711148048517320n, true), 6423180999999n); // one unit of floor rounding
  for (const [price, token0] of [[184585000000n, true], [7300000000n, false], [6500000000000n, false]]) {
    const back = priceOfSqrt(sqrtPriceOf(price, token0), token0);
    assert.ok(back <= price && price - back <= price / 10000000n + 1n, `${price} -> ${back}`);
  }
  assert.equal(isqrt(0n), 0n);
  assert.equal(isqrt(3n), 1n);
  assert.equal(isqrt(4n), 2n);
  assert.equal(isqrt(10n ** 40n), 10n ** 20n);
});

test("a pool is aligned only when it drifts more than 0.10% from the exchange, and then to the exchange's price", () => {
  const pool = sqrtPriceOf(6500000000000n, true); // 65,000
  assert.equal(alignTarget(pool, 6505000000000n, true), null, "0.077% off: left alone");
  assert.equal(alignTarget(pool, 6494000000000n, true), null);
  assert.equal(alignTarget(pool, 6508000000000n, true), sqrtPriceOf(6508000000000n, true), "0.12% off: aligned");
  assert.equal(alignTarget(pool, 6491000000000n, true), sqrtPriceOf(6491000000000n, true));
  const flipped = sqrtPriceOf(7300000000n, false); // the asset as token1
  assert.equal(alignTarget(flipped, 7300500000n, false), null);
  assert.equal(alignTarget(flipped, 7310000000n, false), sqrtPriceOf(7310000000n, false));
});
