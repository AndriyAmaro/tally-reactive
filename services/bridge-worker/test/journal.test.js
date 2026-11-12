import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { buildProof, closesOf, decodeRow } from "../src/journal.js";

// The four live v2 events of dossier 842 on 2026-11-12, as eth_getLogs returned them.
const fixture = JSON.parse(readFileSync(new URL("./fixtures/journal-842.json", import.meta.url)));
const rows = fixture.map(({ chain, log, time }) => decodeRow(chain, log, time));

test("decodeRow reads the verdict, the reactive decisions and the open of dossier 842", () => {
  const sealed = rows.find((r) => r.name === "VerdictSealed");
  assert.deepEqual(
    { seq: sealed.seq, symbol: sealed.symbol, action: sealed.action, entry: sealed.entry, stop: sealed.stop, target: sealed.target },
    { seq: 842, symbol: "SOLUSDT", action: "SHORT", entry: 83.68, stop: 85.005357, target: 81.029287 },
  );
  assert.equal(sealed.block, 57651177);
  assert.deepEqual(rows.filter((r) => r.name === "Decided").map((r) => r.what), ["open requested", "open confirmed"]);
  assert.equal(rows.find((r) => r.name === "PositionOpened").loopBlocks, 5);
  assert.equal(decodeRow("base", { ...fixture[0].log, topics: ["0x" + "11".repeat(32)] }, 0), null, "not one of ours");
});

test("buildProof puts 842's steps in loop order and measures the open", () => {
  const { verdicts } = buildProof([...rows].reverse());
  assert.equal(verdicts.length, 1);
  const v = verdicts[0];
  assert.equal(v.status, "open");
  assert.equal(v.openLoopS, 1);
  assert.equal(v.closeLoopS, null);
  assert.deepEqual(v.steps.map((s) => s.what ?? s.name), ["VerdictSealed", "open requested", "PositionOpened", "open confirmed"]);
});

test("buildProof closes a position, names skipped verdicts and lists ranges newest first", () => {
  const base = { chain: "base", tx: "0x", logIndex: 0 };
  const { verdicts, ranges } = buildProof([
    ...rows,
    { ...base, block: 57700000, time: 1794470000, name: "PriceRange", symbol: "SOLUSDT", fromTime: 1794452160, toTime: 1794466560, low: 82, high: 84, close: 83, source: "binance" },
    { ...base, block: 57700100, time: 1794470020, name: "PriceRange", symbol: "SOLUSDT", fromTime: 1794466560, toTime: 1794469980, low: 80.9, high: 83, close: 81, source: "binance" },
    { ...base, chain: "lasna", block: 8150000, time: 1794470021, name: "Decided", seq: 842, symbol: "SOLUSDT", what: "close at target" },
    { ...base, block: 57700110, time: 1794470022, name: "PositionClosed", seq: 842, symbol: "SOLUSDT", reason: "target", exit: 81.029287, pnl: 200, triggerBlock: 57700100, loopBlocks: 10 },
    { ...base, block: 57700000, time: 1794470000, name: "VerdictSealed", seq: 843, symbol: "BTCUSDT", action: "FLAT" },
    { ...base, chain: "lasna", block: 8150001, time: 1794470001, name: "Decided", seq: 843, symbol: "BTCUSDT", what: "skipped: not a position" },
  ]);
  assert.deepEqual(verdicts.map((v) => [v.seq, v.status]), [[843, "skipped: not a position"], [842, "closed at target"]]);
  assert.equal(verdicts[1].closeLoopS, 2);
  assert.equal(verdicts[1].pnl, 200);
  assert.deepEqual(verdicts[1].steps.slice(-3).map((s) => s.what ?? s.name), ["PriceRange", "close at target", "PositionClosed"]);
  assert.equal(verdicts[1].steps.at(-3).low, 80.9, "the range that touched the target");
  assert.deepEqual(ranges.SOLUSDT.map((r) => r.toTime), [1794469980, 1794466560]);
});

test("closesOf times 842 and 843 from the first Binance second at the target to the closing block", () => {
  const verdicts = JSON.parse(readFileSync(new URL("./fixtures/closes-842-843.json", import.meta.url)));
  const closes = closesOf(verdicts);
  assert.deepEqual(closes.list.map((c) => [c.seq, c.reason, c.by, c.tradeToCloseS]), [[843, "target", "fast watch", 5], [842, "target", "fast watch", 8]]);
  assert.deepEqual([closes.timed, closes.median, closes.max], [2, 6.5, 8]);
  const cron = verdicts.map((v) => ({ ...v, steps: v.steps.map((s) => (s.fast ? { ...s, fast: undefined } : s)) }));
  assert.deepEqual(closesOf(cron).list.map((c) => [c.by, c.tradeToCloseS]), [["minute cron", null], ["minute cron", null]]);
  assert.equal(closesOf(cron).median, null);
});
