// The proof journal: every event of the loop, on both chains, decoded once and kept, so the public page can show each
// verdict's path (sealed, decided, opened, ranged, closed) with its transactions without scanning the chains per view.
// Pure: no network, no key. The Worker feeds it logs; the tests feed it fixtures.
import { decodeEventLog, hexToString, parseAbi } from "viem";

export const EVENTS_ABI = parseAbi([
  "event VerdictSealed(uint256 indexed seq, bytes32 indexed symbol, uint8 action, uint256 entry, uint256 stop, uint256 target, uint256 size, bytes32 dossierHash)",
  "event PriceRange(bytes32 indexed symbol, uint256 low, uint256 high, uint256 close, uint256 fromTime, uint256 toTime, bytes32 source)",
  "event PositionOpened(uint256 indexed seq, bytes32 indexed symbol, uint8 side, uint256 entry, uint256 markAtOpen, uint256 size, bytes32 dossierHash, uint256 verdictBlock, uint256 openedBlock, uint256 openedAt)",
  "event OpenRejected(uint256 indexed seq, bytes32 indexed symbol, uint8 reason)",
  "event PositionClosed(uint256 indexed seq, bytes32 indexed symbol, uint8 reason, uint256 exit, uint256 triggerPrice, int256 pnl, uint256 triggerBlock, uint256 closedBlock)",
  "event CloseIgnored(uint256 indexed seq, bytes32 indexed symbol)",
  "event Decided(uint256 indexed seq, bytes32 indexed symbol, uint8 indexed what, uint256 originBlock)",
  // v3-DEX: what the Uniswap v4 pool did for an open or a close, and a close it could not fill
  "event Filled(uint256 indexed seq, bytes32 indexed symbol, bool opening, uint256 base, uint256 quote, uint256 price)",
  "event CloseFailed(uint256 indexed seq, bytes32 indexed symbol, uint8 reason)",
]);

export const BLOCK_S = { base: 0.2, lasna: 1, unichain: 1 };
export const ACTION_NAMES = ["FLAT", "LONG", "SHORT", "WATCH_REVERSAL"];
export const DECIDED = {
  1: "open requested", 2: "close at stop", 3: "close at target", 4: "skipped: not a position", 5: "skipped: paused",
  6: "skipped: full", 7: "skipped: duplicate", 8: "skipped: no vault", 9: "open confirmed", 10: "finished",
  11: "gap in price coverage flagged", 12: "skipped: price range from before the open",
};
// The loop's own order. A position only moves forward through it, so steps sort by stage, then by time; time alone
// would not do, because the two chains' clocks differ by a second or so (Lasna's ran behind Base's for 842).
const STAGE = { VerdictSealed: 0, "open requested": 1, PositionOpened: 2, OpenRejected: 2, "open confirmed": 3,
  "gap in price coverage flagged": 4, "skipped: price range from before the open": 4, PriceRange: 4.5, "close at stop": 5,
  "close at target": 5, PositionClosed: 6, CloseIgnored: 6, finished: 7 };

const fixed8 = (v) => Number(v) / 1e8;
const text32 = (b) => hexToString(b, { size: 32 }).replace(/\0+$/, "");

/** One log as a plain JSON row ({chain, block, logIndex, tx, time, name, ...fields}), or null if it is not ours. */
export function decodeRow(chain, log, time) {
  let ev;
  try {
    ev = decodeEventLog({ abi: EVENTS_ABI, data: log.data, topics: log.topics });
  } catch {
    return null;
  }
  const a = ev.args;
  const row = { chain, block: Number(log.blockNumber), logIndex: Number(log.logIndex), tx: log.transactionHash, time, name: ev.eventName };
  if ("seq" in a) row.seq = Number(a.seq);
  if ("symbol" in a) row.symbol = text32(a.symbol);
  switch (ev.eventName) {
    case "VerdictSealed":
      return { ...row, action: ACTION_NAMES[a.action] ?? String(a.action), entry: fixed8(a.entry), stop: fixed8(a.stop),
        target: fixed8(a.target), size: fixed8(a.size), dossierHash: a.dossierHash };
    case "PriceRange":
      return { ...row, low: fixed8(a.low), high: fixed8(a.high), close: fixed8(a.close), fromTime: Number(a.fromTime),
        toTime: Number(a.toTime), source: text32(a.source) };
    case "PositionOpened":
      return { ...row, markAtOpen: fixed8(a.markAtOpen), loopBlocks: Number(a.openedBlock - a.verdictBlock), openedAt: Number(a.openedAt) };
    case "OpenRejected":
      return { ...row, reason: a.reason };
    case "PositionClosed":
      return { ...row, reason: a.reason === 1 ? "stop" : "target", exit: fixed8(a.exit), triggerPrice: fixed8(a.triggerPrice),
        pnl: fixed8(a.pnl), triggerBlock: Number(a.triggerBlock), loopBlocks: Number(a.closedBlock - a.triggerBlock) };
    case "Decided":
      return { ...row, what: DECIDED[a.what] ?? `code ${a.what}`, originBlock: Number(a.originBlock) };
    case "Filled":
      return { ...row, opening: a.opening, base: fixed8(a.base), quote: fixed8(a.quote), price: fixed8(a.price) };
    case "CloseFailed":
      return { ...row, reason: a.reason === 1 ? "stop" : "target" };
    default:
      return row;
  }
}

// a fill comes right after the open or the close it carried out; a failed close, before the close that retried it
const stageOf = (r) => r.name === "Filled" ? (r.opening ? 2.1 : 6.1) : r.name === "CloseFailed" ? 5.9
  : STAGE[r.name === "Decided" ? r.what : r.name] ?? 9;

/**
 * Seconds from an origin event to the callback it caused. On one chain, blocks are exact (Base Sepolia: 0.2 s each);
 * across chains (v3: Base Sepolia to Unichain Sepolia) the two chains' block timestamps are compared, to the second.
 */
function loopSeconds(origin, callback) {
  if (callback.chain === "base") return round(callback.loopBlocks * BLOCK_S.base);
  return origin ? callback.time - origin.time : null;
}

/**
 * The page's model from the journal rows: one entry per sealed verdict with its steps in loop order (including the
 * price range that closed it) and the measured loop times, newest first, and the price ranges per symbol, newest first.
 */
export function buildProof(rows) {
  const bySeq = new Map();
  const ranges = {};
  for (const r of rows) {
    if (r.name === "PriceRange") (ranges[r.symbol] ??= []).push(r);
    else if (r.seq !== undefined) (bySeq.get(r.seq) ?? bySeq.set(r.seq, []).get(r.seq)).push(r);
  }
  const verdicts = [...bySeq.entries()].map(([seq, all]) => {
    let steps = all;
    const closing = steps.find((s) => s.name === "PositionClosed");
    const trigger = closing && ranges[closing.symbol]?.find((r) => r.block === closing.triggerBlock);
    if (trigger) steps.push(trigger); // the range that touched the level, shown in the position's loop
    // after v3 took over, v2's reactive contract (paused) still answers each verdict with a skip: not part of the loop
    if (steps.some((s) => s.what === "open requested")) steps = steps.filter((s) => s.what !== "skipped: paused");
    steps.sort((x, y) => stageOf(x) - stageOf(y) || x.time - y.time || x.block - y.block);
    const sealed = steps.find((s) => s.name === "VerdictSealed");
    const opened = steps.find((s) => s.name === "PositionOpened");
    const closed = steps.find((s) => s.name === "PositionClosed");
    const status = closed ? `closed at ${closed.reason}` : opened ? "open"
      : steps.some((s) => s.name === "OpenRejected") ? "rejected"
      : steps.find((s) => s.name === "Decided" && s.what.startsWith("skipped"))?.what ?? "sealed";
    return {
      seq, symbol: sealed?.symbol ?? steps[0].symbol, action: sealed?.action, entry: sealed?.entry, stop: sealed?.stop,
      target: sealed?.target, size: sealed?.size, dossierHash: sealed?.dossierHash, status,
      openLoopS: opened ? loopSeconds(sealed, opened) : null,
      closeLoopS: closed ? loopSeconds(trigger, closed) : null,
      exit: closed?.exit ?? null, pnl: closed?.pnl ?? null, steps,
      openFill: steps.find((s) => s.name === "Filled" && s.opening)?.price ?? null,
      closeFill: steps.find((s) => s.name === "Filled" && !s.opening)?.price ?? null,
    };
  });
  verdicts.sort((x, y) => y.seq - x.seq);
  for (const list of Object.values(ranges)) list.sort((x, y) => y.toTime - x.toTime);
  return { verdicts, ranges };
}

/**
 * Every closed position, timed from the first second Binance traded at the level to the block that closed it. The
 * second is known when the fast watch sent the range (it keeps it); a range from the minute cron has none, so its
 * close is listed without that time.
 */
export function closesOf(verdicts) {
  const list = verdicts.flatMap((v) => {
    const closed = v.steps.find((s) => s.name === "PositionClosed");
    if (!closed) return [];
    const range = v.steps.find((s) => s.name === "PriceRange");
    const touchAt = range?.fast?.touchAt ?? null;
    // a paper vault exits at the level; DexVault at the pool's price, and its edge says what the seconds cost
    const level = closed.reason === "stop" ? v.stop ?? closed.exit : v.target ?? closed.exit;
    const fill = v.closeFill;
    const edgeBps = fill === null || !level ? null : Math.round(((v.action === "SHORT" ? level - fill : fill - level) / level) * 1e5) / 10;
    return [{
      seq: v.seq, symbol: v.symbol, action: v.action, reason: closed.reason, level, fill, edgeBps, pnl: closed.pnl,
      closeChain: closed.chain,
      touchAt, rangeAt: range?.time ?? null, closedAt: closed.time, rangeTx: range?.tx ?? null, closeTx: closed.tx,
      tradeToCloseS: touchAt === null ? null : closed.time - touchAt, by: touchAt === null ? "minute cron" : "fast watch",
    }];
  });
  const timed = list.map((c) => c.tradeToCloseS).filter((s) => s !== null).sort((a, b) => a - b);
  const mid = timed.length >> 1;
  const median = timed.length === 0 ? null : timed.length % 2 ? timed[mid] : (timed[mid - 1] + timed[mid]) / 2;
  return { list, timed: timed.length, median, max: timed.at(-1) ?? null };
}

const round = (s) => Math.round(s * 100) / 100;
