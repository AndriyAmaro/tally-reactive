// Pure helpers of the bridge, shared by the Worker and its tests. No network, no key.

export const SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"];
export const ACTIONS = { FLAT: 0, LONG: 1, SHORT: 2, WATCH_REVERSAL: 3 };
export const OPEN = 2; // TallyReactive.State.Open
export const MINUTE = 60;
export const HEARTBEAT_S = 4 * 3600; // a range at least every 4 hours while a position is open (240 candles)
const CANDLE_LIMIT = 300; // Coinbase serves at most 300 candles per request

const iso = (t) => new Date(t * 1000).toISOString().replace(".000Z", "Z");

export const BINANCE_KLINES = "https://api-gcp.binance.com/api/v3/klines?";

/** Binance klines of one interval ("1s" or "1m") in [from, to), as the URL the relay accepts. */
export const binanceKlines = (symbol, interval, from, to) =>
  `${BINANCE_KLINES}symbol=${symbol}&interval=${interval}&startTime=${from * 1000}&endTime=${to * 1000 - 1}&limit=1000`;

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
 * candles start late, the range starts with them, so the gap is visible on-chain instead of hidden; if they stop early
 * (a source caps a request at 1000 candles, about 16 hours), the range ends with them and the next run goes on.
 *
 * A fast range ends mid-minute, so the next range can start mid-minute: `head` holds the one-second candles from
 * there to the next whole minute, which the one-minute candles do not cover on their own.
 *
 * positions: open positions as { side, coveredUntil, stop, target } (times in seconds, prices 8-decimal BigInt).
 */
export function planRange({ feedCoveredUntil, positions, candles, head = [], nowS }) {
  if (positions.length === 0) return null;
  const starts = [...new Set(positions.map((p) => p.coveredUntil))].sort((a, b) => a - b);
  const from = Math.max(feedCoveredUntil, starts[0]);
  const end = Math.floor(nowS / MINUTE) * MINUTE;
  const next = starts.find((t) => t > from);
  const to = next !== undefined && next < end ? next : end;
  const window = candles.filter((c) => c.t >= from && c.t + MINUTE <= to);
  if (window.length === 0) return null;
  const start = window[0].t > from + 2 * MINUTE ? window[0].t : from;
  const reach = Math.min(to, window.at(-1).t + MINUTE); // never claim time the candles do not reach
  let low = window[0].l, high = window[0].h;
  for (const c of [...head.filter((k) => k.t >= from && k.t < window[0].t), ...window]) {
    if (c.l < low) low = c.l;
    if (c.h > high) high = c.h;
  }
  const touched = positions.some((p) => p.coveredUntil <= start && hit(p.side, low, high, p.stop, p.target) !== 0);
  const why = touched ? "touch" : reach === next ? "open" : reach - start >= HEARTBEAT_S ? "heartbeat" : null;
  return why && { from: start, to: reach, low, high, close: window.at(-1).c, why };
}

// The fast watch: while the price is near a level, a Durable Object checks one-second candles every few seconds and
// sends the range the moment a level is touched, instead of waiting for the minute to close and the next cron run.
export const ARM_BPS = 50n; // arm when the last price is within 0.50% of a stop or a target
// Binance keeps changing a one-second candle for up to 1.5 s after it closes (124 of 771 reads younger than that
// changed later, none of 2,979 older ones): a range read sooner can miss a price, as two fast ranges did on 11-14
export const SETTLE_S = 2;

/** Whether `price` is within ARM_BPS of any position's stop or target (8-decimal BigInt prices). */
export function nearLevel(positions, price) {
  const near = (level) => (level > price ? level - price : price - level) * 10_000n <= level * ARM_BPS;
  return positions.some((p) => near(p.stop) || near(p.target));
}

/** The low, high and close of candles of any interval, oldest first. */
export function rangeOf(candles) {
  let low = candles[0].l, high = candles[0].h;
  for (const c of candles) {
    if (c.l < low) low = c.l;
    if (c.h > high) high = c.h;
  }
  return { low, high, close: candles.at(-1).c };
}

/**
 * The window of a fast range at a touch, from one-second candles, or null. It starts where the positions' coverage
 * ends and ends after the last settled second (closed SETTLE_S ago); null when nothing touched a level, when the
 * window is under the contract's one-minute minimum (it grows on the next check), or when a newer position's coverage
 * starts inside it (the minute cron splits the range there first, as planRange does).
 */
export function fastWindow({ feedCoveredUntil, positions, seconds, nowS }) {
  if (positions.length === 0) return null;
  const from = Math.max(feedCoveredUntil, Math.min(...positions.map((p) => p.coveredUntil)));
  if (positions.some((p) => p.coveredUntil > from)) return null;
  const closed = seconds.filter((c) => c.t >= from && c.t + 1 + SETTLE_S <= nowS);
  const touch = closed.find((c) => positions.some((p) => hit(p.side, c.l, c.h, p.stop, p.target) !== 0));
  if (!touch) return null;
  const to = closed.at(-1).t + 1;
  return to - from >= MINUTE ? { from, to, touchAt: touch.t } : null;
}

/**
 * The fast range from its window's candles plus the one-second candles the check already read, or null when they miss
 * the touch the check saw. Binance's 1m candle can trail its 1s candles by a moment (dossier 846's fast range missed
 * its touch that way), and a range without the touch would move the feed past it, so the check tries again instead.
 */
export function fastRange(window, positions, pieces, seconds) {
  // seconds first: at the same second the later-read piece wins the close
  const candles = [...seconds, ...pieces].filter((k) => k.t >= window.from && k.t < window.to).sort((a, b) => a.t - b.t);
  const range = rangeOf(candles);
  return positions.some((p) => hit(p.side, range.low, range.high, p.stop, p.target) !== 0) ? range : null;
}

/** How to fetch a window at Binance's granularity: whole minutes as 1m candles, the partial minutes as 1s candles. */
export function windowPieces(from, to) {
  const a = Math.min(Math.ceil(from / MINUTE) * MINUTE, to), b = Math.max(Math.floor(to / MINUTE) * MINUTE, a);
  return [["1s", from, a], ["1m", a, b], ["1s", b, to]].filter(([, s, e]) => e > s);
}

/**
 * How much to send to a contract that pays for the loop (the reactive contract in lREACT, the vault in ETH): `amount`
 * when its balance is under `low` and the wallet keeps `reserve` for its own gas afterwards, otherwise nothing.
 */
export function topUp(balance, low, amount, walletBalance, reserve) {
  return balance < low && walletBalance >= amount + reserve ? amount : 0n;
}

// v3-DEX: the Uniswap v4 pools on Unichain Sepolia trade at Binance's price because the bridge aligns them, through
// the PoolMirror, before a verdict opens a position, each minute while one is open, and at the touch that closes it
export const ALIGN_BPS = 10n; // align a pool when it drifts more than 0.10% from the exchange
const E8 = 100000000n;

/** Floor square root of a BigInt (Newton). */
export function isqrt(n) {
  if (n < 2n) return n;
  let x = n;
  let y = (x + 1n) >> 1n;
  while (y < x) {
    x = y;
    y = (x + n / x) >> 1n;
  }
  return x;
}

/** sqrtPriceX96 of an 8-decimal price (quote per base), exactly as DexMath.toSqrtPrice computes it on-chain. */
export function sqrtPriceOf(price8, baseIsToken0) {
  const ratio = baseIsToken0 ? ((price8 << 96n) / E8) << 96n : ((E8 << 96n) / price8) << 96n;
  return isqrt(ratio);
}

/** 8-decimal price (quote per base) of a pool's sqrtPriceX96, exactly as DexMath.toPrice computes it. */
export function priceOfSqrt(sqrtPriceX96, baseIsToken0) {
  const r = (sqrtPriceX96 * sqrtPriceX96) >> 96n;
  return baseIsToken0 ? (r * E8) >> 96n : (E8 << 96n) / r;
}

/** The sqrtPriceX96 to move a pool to, or null while it trades within `bps` of the market price. */
export function alignTarget(poolSqrtPriceX96, market8, baseIsToken0, bps = ALIGN_BPS) {
  const pool8 = priceOfSqrt(poolSqrtPriceX96, baseIsToken0);
  const drift = pool8 > market8 ? pool8 - market8 : market8 - pool8;
  return drift * 10000n > market8 * bps ? sqrtPriceOf(market8, baseIsToken0) : null;
}

/** Dossiers from the tail of the ledger (a byte range may start mid-line: the first partial line is dropped). */
export function dossiersFromTail(text, fromSeq) {
  const lines = text.split("\n").slice(1).filter(Boolean);
  return lines.map((l) => JSON.parse(l)).filter((d) => d.seq >= fromSeq).sort((a, b) => a.seq - b.seq);
}
