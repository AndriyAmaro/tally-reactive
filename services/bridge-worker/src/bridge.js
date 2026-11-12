// Pure helpers of the bridge, shared by the Worker and its tests. No network, no key.

export const SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"];
export const ACTIONS = { FLAT: 0, LONG: 1, SHORT: 2, WATCH_REVERSAL: 3 };
export const OPEN = 2; // TallyReactive.State.Open
export const MINUTE = 60;
export const HEARTBEAT_S = 4 * 3600; // a range at least every 4 hours while a position is open (240 candles)
const CANDLE_LIMIT = 300; // Coinbase serves at most 300 candles per request

const iso = (t) => new Date(t * 1000).toISOString().replace(".000Z", "Z");

export const BINANCE_KLINES = "https://api-gcp.binance.com/api/v3/klines?";

/**
 * One-minute candles for USDT pairs, tried in order, as { t, h, l, c } with 8-decimal prices. Binance first: the
 * ledger's levels and its own stop and target checks use Binance candles, so the same source gives the same touches.
 * Binance answers US data centers with HTTP 451, so its requests go through a relay pinned to Europe (`relay`).
 * Kraken (every minute, even without a trade) and Coinbase (skips empty minutes, newest first) are the fallbacks;
 * the source of every range is written on-chain with it.
 */
export const CANDLE_SOURCES = [
  {
    name: "binance",
    relay: true,
    url: (s, from) => `${BINANCE_KLINES}symbol=${s}&interval=1m&startTime=${from * 1000}&limit=1000`,
    read: (j) => {
      if (!Array.isArray(j)) throw new Error(j?.msg ?? "unexpected answer");
      return j.map(([t, , h, l, c]) => ({ t: t / 1000, h: fixed8(h), l: fixed8(l), c: fixed8(c) }));
    },
  },
  {
    name: "kraken",
    url: (s, from) => `https://api.kraken.com/0/public/OHLC?pair=${s.replace(/^BTC/, "XBT")}&interval=1&since=${from - MINUTE}`,
    read: (j) => {
      if (j.error?.length) throw new Error(j.error.join(", "));
      return Object.values(j.result).find(Array.isArray).map(([t, , h, l, c]) => ({ t: Number(t), h: fixed8(h), l: fixed8(l), c: fixed8(c) }));
    },
  },
  {
    name: "coinbase",
    url: (s, from, to) => `https://api.exchange.coinbase.com/products/${s.replace("USDT", "-USDT")}/candles?granularity=60`
      + `&start=${iso(Math.max(from, to - CANDLE_LIMIT * MINUTE))}&end=${iso(to)}`,
    read: (j) => j.map(([t, l, h, , c]) => ({ t, h: fixed8(h), l: fixed8(l), c: fixed8(c) })).sort((a, b) => a.t - b.t),
  },
];

/** 8-decimal fixed point from a JSON number or a decimal string, exact (no float arithmetic). */
export function fixed8(value) {
  const text = typeof value === "string" ? value : String(value);
  if (!/^\d+(\.\d+)?$/.test(text)) throw new Error(`not a plain positive decimal: ${text}`);
  const [whole, frac = ""] = text.split(".");
  const digits = frac.padEnd(9, "0");
  let n = BigInt(whole + digits.slice(0, 8));
  if (digits[8] >= "5") n += 1n; // round half up on the 9th decimal; ledger values carry at most 8
  return n;
}

/** A symbol as a left-aligned bytes32, the way the contracts index it. */
export function symbol32(symbol) {
  const hex = [...new TextEncoder().encode(symbol)].map((b) => b.toString(16).padStart(2, "0")).join("");
  return `0x${hex.padEnd(64, "0")}`;
}

/** The arguments of VerdictBoard.publish for one sealed dossier. */
export function publishArgs(dossier) {
  const v = dossier.verdict;
  const action = ACTIONS[v.action];
  if (action === undefined) throw new Error(`unknown action ${v.action} in dossier ${dossier.seq}`);
  const position = action === ACTIONS.LONG || action === ACTIONS.SHORT;
  const levels = position ? [fixed8(v.entry), fixed8(v.stop), fixed8(v.take_profit), fixed8(v.size)] : [0n, 0n, 0n, 0n];
  return [BigInt(dossier.seq), symbol32(dossier.evidence.symbol), action, ...levels, `0x${dossier.hash}`];
}

/** Verdicts.hit: which level a range [low, high] touched, the stop first. 0 none, 1 stop, 2 target. */
export function hit(side, low, high, stop, target) {
  if (side === ACTIONS.LONG) return low <= stop ? 1 : high >= target ? 2 : 0;
  if (side === ACTIONS.SHORT) return high >= stop ? 1 : low <= target ? 2 : 0;
  return 0;
}

/**
 * The range to report for one symbol now, or null. It starts where the coverage of the open positions ends and
 * stops at the last closed minute, or earlier at the coverage start of a newer position, so a range never mixes
 * prices from before a position's open. It is sent only when it touches a level ("touch"), when it must end at a
 * newer position's start ("open"), or after HEARTBEAT_S ("heartbeat"); otherwise it keeps growing. If the source's
 * candles start late, the range starts with them, so the gap is visible on-chain instead of hidden.
 *
 * positions: open positions as { side, coveredUntil, stop, target } (times in seconds, prices 8-decimal BigInt).
 */
export function planRange({ feedCoveredUntil, positions, candles, nowS }) {
  if (positions.length === 0) return null;
  const starts = [...new Set(positions.map((p) => p.coveredUntil))].sort((a, b) => a - b);
  const from = Math.max(feedCoveredUntil, starts[0]);
  const end = Math.floor(nowS / MINUTE) * MINUTE;
  const next = starts.find((t) => t > from);
  const to = next !== undefined && next < end ? next : end;
  const window = candles.filter((c) => c.t >= from && c.t + MINUTE <= to);
  if (window.length === 0) return null;
  const start = window[0].t > from + 2 * MINUTE ? window[0].t : from;
  let low = window[0].l, high = window[0].h;
  for (const c of window) {
    if (c.l < low) low = c.l;
    if (c.h > high) high = c.h;
  }
  const touched = positions.some((p) => p.coveredUntil <= start && hit(p.side, low, high, p.stop, p.target) !== 0);
  const why = touched ? "touch" : to === next ? "open" : to - start >= HEARTBEAT_S ? "heartbeat" : null;
  return why && { from: start, to, low, high, close: window.at(-1).c, why };
}

/**
 * How much to send to a contract that pays for the loop (the reactive contract in lREACT, the vault in ETH): `amount`
 * when its balance is under `low` and the wallet keeps `reserve` for its own gas afterwards, otherwise nothing.
 */
export function topUp(balance, low, amount, walletBalance, reserve) {
  return balance < low && walletBalance >= amount + reserve ? amount : 0n;
}

/** Dossiers from the tail of the ledger (a byte range may start mid-line: the first partial line is dropped). */
export function dossiersFromTail(text, fromSeq) {
  const lines = text.split("\n").slice(1).filter(Boolean);
  return lines.map((l) => JSON.parse(l)).filter((d) => d.seq >= fromSeq).sort((a, b) => a.seq - b.seq);
}
