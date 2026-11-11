// Pure helpers of the bridge, shared by the Worker and its tests. No network, no key.

export const SYMBOLS = ["BTCUSDT", "ETHUSDT", "SOLUSDT"];
export const ACTIONS = { FLAT: 0, LONG: 1, SHORT: 2, WATCH_REVERSAL: 3 };
export const MIN_MOVE_BPS = 20n; // 0.20%, the same threshold the PriceFeed contract enforces
export const HEARTBEAT_S = 3600n;

/**
 * Public last-trade prices for USDT pairs, tried in order. Binance comes first because the ledger's levels come from
 * Binance; some exchanges refuse cloud IPs (Binance answers 403 to Cloudflare), so the next one takes over. The four
 * agree within a few basis points; the source used is logged with every report.
 */
export const PRICE_SOURCES = [
  { name: "binance", url: (s) => `https://data-api.binance.vision/api/v3/ticker/price?symbol=${s}`, read: (j) => j.price },
  { name: "okx", url: (s) => `https://www.okx.com/api/v5/market/ticker?instId=${s.replace("USDT", "-USDT")}`, read: (j) => j.data[0].last },
  { name: "kraken", url: (s) => `https://api.kraken.com/0/public/Ticker?pair=${s.replace(/^BTC/, "XBT")}`, read: (j) => Object.values(j.result)[0].c[0] },
  { name: "coinbase", url: (s) => `https://api.exchange.coinbase.com/products/${s.replace("USDT", "-USDT")}/ticker`, read: (j) => j.price },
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

/** Should a new price be reported? Same rule as the contract: a 0.20% move, or a heartbeat-old last price. */
export function shouldReport(last, updatedAt, price, nowS) {
  if (last === 0n) return true;
  const move = (price > last ? price - last : last - price) * 10_000n / last;
  return move >= MIN_MOVE_BPS || nowS >= updatedAt + HEARTBEAT_S;
}

/** Dossiers from the tail of the ledger (a byte range may start mid-line: the first partial line is dropped). */
export function dossiersFromTail(text, fromSeq) {
  const lines = text.split("\n").slice(1).filter(Boolean);
  return lines.map((l) => JSON.parse(l)).filter((d) => d.seq >= fromSeq).sort((a, b) => a.seq - b.seq);
}
