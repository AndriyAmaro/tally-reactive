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

test("buildProof times a v3 loop across chains by block time and drops v2's paused skip", () => {
  const sealed = { chain: "base", block: 100, logIndex: 0, tx: "0x1", time: 1000, name: "VerdictSealed", seq: 900, symbol: "ETHUSDT", action: "SHORT" };
  const paused = { chain: "lasna", block: 50, logIndex: 0, tx: "0x2", time: 1001, name: "Decided", seq: 900, what: "skipped: paused" };
  const asked = { chain: "lasna", block: 50, logIndex: 1, tx: "0x3", time: 1001, name: "Decided", seq: 900, what: "open requested" };
  const opened = { chain: "unichain", block: 7, logIndex: 0, tx: "0x4", time: 1003, name: "PositionOpened", seq: 900, loopBlocks: 99999 };
  const range = { chain: "base", block: 200, logIndex: 0, tx: "0x5", time: 2000, name: "PriceRange", symbol: "ETHUSDT", fromTime: 1020, toTime: 1990 };
  const closed = { chain: "unichain", block: 9, logIndex: 0, tx: "0x6", time: 2002, name: "PositionClosed", seq: 900, symbol: "ETHUSDT",
    reason: "target", triggerBlock: 200, loopBlocks: 99999 };
  const [v] = buildProof([sealed, paused, asked, opened, range, closed]).verdicts;
  assert.equal(v.openLoopS, 3); // 1003 - 1000, not 99999 blocks of mixed chains
  assert.equal(v.closeLoopS, 2);
  assert.equal(v.status, "closed at target");
  assert.ok(!v.steps.some((s) => s.what === "skipped: paused"));
});

test("a v3-DEX position shows its two swaps, the fill against the level and the chain that closed it", () => {
  const sealed = { chain: "base", block: 100, logIndex: 0, tx: "0x1", time: 1000, name: "VerdictSealed", seq: 901, symbol: "BTCUSDT",
    action: "LONG", entry: 65000, stop: 64000, target: 66000 };
  const opened = { chain: "unichain", block: 7, logIndex: 1, tx: "0x4", time: 1002, name: "PositionOpened", seq: 901, loopBlocks: 0 };
  const boughtFill = { chain: "unichain", block: 7, logIndex: 0, tx: "0x4", time: 1002, name: "Filled", seq: 901, opening: true, base: 0.2, quote: 13006.5, price: 65032.5 };
  const range = { chain: "base", block: 200, logIndex: 0, tx: "0x5", time: 2000, name: "PriceRange", symbol: "BTCUSDT", fromTime: 1020, toTime: 1990 };
  const soldFill = { chain: "unichain", block: 9, logIndex: 0, tx: "0x6", time: 2002, name: "Filled", seq: 901, opening: false, base: 0.2, quote: 13190.1, price: 65950.5 };
  const closed = { chain: "unichain", block: 9, logIndex: 1, tx: "0x6", time: 2002, name: "PositionClosed", seq: 901, symbol: "BTCUSDT",
    reason: "target", exit: 65950.5, pnl: 183.6, triggerBlock: 200, loopBlocks: 0 };
  const { verdicts } = buildProof([closed, soldFill, range, boughtFill, opened, sealed]);
  const [v] = verdicts;
  assert.deepEqual(v.steps.map((s) => s.name), ["VerdictSealed", "PositionOpened", "Filled", "PriceRange", "PositionClosed", "Filled"]);
  assert.equal(v.openFill, 65032.5);
  assert.equal(v.closeFill, 65950.5);
  const [c] = closesOf(verdicts).list;
  assert.equal(c.level, 66000, "the level is the target, not the fill");
  assert.equal(c.fill, 65950.5);
  assert.equal(c.edgeBps, -7.5, "a long that sold 49.5 below its target: 7.5 bps worse");
  assert.equal(c.closeChain, "unichain");
  const paper = closesOf(buildProof(rows).verdicts).list[0];
  if (paper) assert.equal(paper.fill, null);
});

test("decodeRow reads DexVault's Filled event", async () => {
  const { encodeAbiParameters, encodeEventTopics, parseAbiParameters, toHex } = await import("viem");
  const { EVENTS_ABI } = await import("../src/journal.js");
  const topics = encodeEventTopics({ abi: EVENTS_ABI, eventName: "Filled", args: { seq: 901n, symbol: toHex("BTCUSDT", { size: 32 }) } });
  const data = encodeAbiParameters(parseAbiParameters("bool,uint256,uint256,uint256"), [true, 20000000n, 1300650000000n, 6503250000000n]);
  const r = decodeRow("unichain", { data, topics, blockNumber: 7n, logIndex: 0n, transactionHash: "0x4" }, 1002);
  assert.deepEqual({ name: r.name, seq: r.seq, symbol: r.symbol, opening: r.opening, base: r.base, quote: r.quote, price: r.price },
    { name: "Filled", seq: 901, symbol: "BTCUSDT", opening: true, base: 0.2, quote: 13006.5, price: 65032.5 });
});
