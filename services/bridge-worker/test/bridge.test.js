import { test } from "node:test";
import assert from "node:assert/strict";
import { PRICE_SOURCES, dossiersFromTail, fixed8, publishArgs, shouldReport, symbol32 } from "../src/bridge.js";

test("every price source builds its URL and reads its own answer (samples from 2026-11-11)", () => {
  const samples = {
    binance: { symbol: "ETHUSDT", price: "2071.90000000" },
    okx: { code: "0", data: [{ instId: "ETH-USDT", last: "2071.8" }] },
    kraken: { error: [], result: { ETHUSDT: { c: ["2071.95000", "0.00004878"] } } },
    coinbase: { price: "2072.93", bid: "2071.52" },
  };
  const read = Object.fromEntries(PRICE_SOURCES.map((s) => [s.name, fixed8(s.read(samples[s.name]))]));
  assert.deepEqual(read, { binance: 207190000000n, okx: 207180000000n, kraken: 207195000000n, coinbase: 207293000000n });
  const urls = Object.fromEntries(PRICE_SOURCES.map((s) => [s.name, s.url("BTCUSDT")]));
  assert.match(urls.okx, /instId=BTC-USDT$/);
  assert.match(urls.kraken, /pair=XBTUSDT$/);
  assert.match(urls.coinbase, /products\/BTC-USDT\/ticker$/);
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

test("shouldReport follows the feed's 0.20% rule and the hourly heartbeat", () => {
  assert.equal(shouldReport(0n, 0n, 1n, 100n), true);
  assert.equal(shouldReport(200000000000n, 1000n, 200300000000n, 1100n), false); // 0.15%
  assert.equal(shouldReport(200000000000n, 1000n, 200400000000n, 1100n), true); // 0.20%
  assert.equal(shouldReport(200000000000n, 1000n, 200000000001n, 4600n), true); // an hour later
});

test("dossiersFromTail drops the partial first line and keeps new seqs in order", () => {
  const text = 'eq": 838}\n{"seq": 841}\n{"seq": 840}\n{"seq": 839}\n';
  assert.deepEqual(dossiersFromTail(text, 840).map((d) => d.seq), [840, 841]);
});
