import { test } from "node:test";
import assert from "node:assert/strict";
import { CANDLE_SOURCES, HEARTBEAT_S, dossiersFromTail, fixed8, hit, planRange, publishArgs, symbol32, topUp } from "../src/bridge.js";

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

test("planRange starts at the newest position when the feed is behind, and at the data when the data starts late", () => {
  const late = { ...short841, coveredUntil: T + 3600 };
  const touch = [{ t: T + 3600, l: 203000000000n, h: 205000000000n, c: 204000000000n }];
  assert.equal(planRange({ feedCoveredUntil: T, positions: [late], candles: touch, nowS: T + 3660 }).from, T + 3600);
  const gap = [{ t: T + 600, l: 203000000000n, h: 205000000000n, c: 204000000000n }];
  assert.equal(planRange({ feedCoveredUntil: 0, positions: [short841], candles: gap, nowS: T + 660 }).from, T + 600);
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
