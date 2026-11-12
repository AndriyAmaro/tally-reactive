// Cloudflare Worker: the off-chain half of the loop, every minute.
//   - every 5 minutes: publish any sealed Tally Desk verdict the VerdictBoard has not seen;
//   - every minute: for each symbol with an open position, build the price range (low, high, close) of the minutes
//     since the positions' coverage ended, from one-minute candles, and report it when it touches a level, when a
//     newer position needs its own start, or every 4 hours.
// It decides nothing: opening and closing are decided on-chain by TallyReactive on Reactive Lasna, from the ranges.
// GET / returns a public status (no key, no secret), used by the proof page and for monitoring.
import { DurableObject } from "cloudflare:workers";
import { createPublicClient, createWalletClient, defineChain, http, parseAbi } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { baseSepolia } from "viem/chains";
import { BINANCE_KLINES, CANDLE_SOURCES, MINUTE, OPEN, SYMBOLS, dossiersFromTail, planRange, publishArgs, symbol32 } from "./bridge.js";

const USER_AGENT = "tally-reactive-bridge/1.0";

/**
 * Fetches Binance klines from a European data center: the Durable Object is created with a location hint and stays
 * there, while cron runs may land in the US, where Binance answers 451. It relays Binance kline URLs and nothing else.
 */
export class BinanceRelay extends DurableObject {
  async fetch(request) {
    const target = new URL(request.url).searchParams.get("u") ?? "";
    if (!target.startsWith(BINANCE_KLINES)) return new Response("only Binance klines", { status: 400 });
    return fetch(target, { headers: { "User-Agent": USER_AGENT } });
  }
}

const ABI = parseAbi([
  "function lastSeq() view returns (uint256)",
  "function publish(uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32)",
  "function priceOf(bytes32) view returns (uint256)",
  "function coveredUntil(bytes32) view returns (uint256)",
  "function report(bytes32,uint256,uint256,uint256,uint256,uint256,bytes32)",
  "function live(bytes32) view returns (uint256[])",
  "function positions(uint256) view returns (bytes32,uint8,uint8,uint64,uint256,uint256)",
]);

const lasna = defineChain({
  id: 5318007,
  name: "Reactive Lasna",
  nativeCurrency: { name: "lREACT", symbol: "lREACT", decimals: 18 },
  rpcUrls: { default: { http: ["https://lasna-rpc.rnk.dev/"] } },
});

function clients(env) {
  const base = createPublicClient({ chain: baseSepolia, transport: http(env.BASE_RPC) });
  const reactive = createPublicClient({ chain: lasna, transport: http(env.LASNA_RPC) });
  const wallet = env.PUBLISHER_KEY
    ? createWalletClient({ account: privateKeyToAccount(env.PUBLISHER_KEY), chain: baseSepolia, transport: http(env.BASE_RPC) })
    : null;
  return { base, reactive, wallet };
}

async function getJson(url, init) {
  const res = await fetch(url, { ...init, headers: { "User-Agent": USER_AGENT, ...(init?.headers ?? {}) } });
  if (!res.ok && res.status !== 206) throw new Error(`${url}: HTTP ${res.status}`);
  return res;
}

async function relayed(env, url) {
  const relay = env.RELAY.get(env.RELAY.idFromName("binance"), { locationHint: "weur" });
  const res = await relay.fetch(`https://relay/?u=${encodeURIComponent(url)}`);
  if (!res.ok) throw new Error(`${url}: HTTP ${res.status}`);
  return res;
}

async function marketCandles(env, symbol, from, to) {
  const failures = [];
  for (const source of CANDLE_SOURCES) {
    try {
      const url = source.url(symbol, from, to);
      const res = source.relay ? await relayed(env, url) : await getJson(url);
      return { candles: source.read(await res.json()), source: source.name };
    } catch (err) {
      failures.push(`${source.name}: ${err.message}`);
    }
  }
  throw new Error(`no candles for ${symbol} (${failures.join("; ")})`);
}

async function openPositions(env, c, key) {
  const seqs = await c.reactive.readContract({ address: env.REACTIVE, abi: ABI, functionName: "live", args: [key] });
  const rows = await Promise.all(
    seqs.map((seq) => c.reactive.readContract({ address: env.REACTIVE, abi: ABI, functionName: "positions", args: [seq] })),
  );
  return rows.map(([, side, state, coveredUntil, stop, target], i) => ({ seq: seqs[i], side, state, coveredUntil: Number(coveredUntil), stop, target }));
}

async function pendingDossiers(env, last) {
  const start = Math.max(Number(last) + 1, Number(env.FIRST_SEQ));
  const head = await (await getJson(`${env.LEDGER_BASE}head.json`)).json();
  if (head.seq < start) return [];
  if (head.seq === start) return [await (await getJson(`${env.LEDGER_BASE}head-dossier.json`)).json()];
  // a gap of two or more cycles: read only the tail of the 46 MB ledger (a few dossiers fit in 2 MB)
  const tail = await (await getJson(`${env.LEDGER_BASE}ledger.jsonl`, { headers: { Range: "bytes=-2000000" } })).text();
  return dossiersFromTail(tail, start);
}

async function publishVerdicts(env, c, log) {
  const last = await c.base.readContract({ address: env.BOARD, abi: ABI, functionName: "lastSeq" });
  for (const dossier of await pendingDossiers(env, last)) {
    const hash = await c.wallet.writeContract({ address: env.BOARD, abi: ABI, functionName: "publish", args: publishArgs(dossier) });
    await c.base.waitForTransactionReceipt({ hash });
    log.push(`verdict ${dossier.seq} ${dossier.evidence.symbol} ${dossier.verdict.action}: ${hash}`);
  }
}

async function reportRanges(env, c, log, nowS) {
  for (const symbol of SYMBOLS) {
    const key = symbol32(symbol);
    const positions = (await openPositions(env, c, key)).filter((p) => p.state === OPEN);
    if (positions.length === 0) continue; // nothing to close: a range would cost a reactive transaction for nothing
    const feedCoveredUntil = Number(await c.base.readContract({ address: env.FEED, abi: ABI, functionName: "coveredUntil", args: [key] }));
    const from = Math.max(feedCoveredUntil, Math.min(...positions.map((p) => p.coveredUntil)));
    if (nowS - from < 2 * MINUTE) continue; // not one closed minute yet
    const { candles, source } = await marketCandles(env, symbol, from, nowS);
    const plan = planRange({ feedCoveredUntil, positions, candles, nowS });
    if (!plan) continue;
    const args = [key, plan.low, plan.high, plan.close, BigInt(plan.from), BigInt(plan.to), symbol32(source)];
    const hash = await c.wallet.writeContract({ address: env.FEED, abi: ABI, functionName: "report", args });
    await c.base.waitForTransactionReceipt({ hash });
    log.push(`range ${symbol} ${plan.why} ${plan.from}-${plan.to} low ${plan.low} high ${plan.high} (${source}): ${hash}`);
  }
}

async function run(env, when) {
  const c = clients(env);
  if (!c.wallet) throw new Error("PUBLISHER_KEY is not set");
  const log = [];
  if (when.getUTCMinutes() % 5 === 0) await publishVerdicts(env, c, log);
  await reportRanges(env, c, log, Math.floor(when.getTime() / 1000));
  console.log(log.length ? log.join("\n") : "nothing to carry");
}

async function status(env) {
  const c = clients(env);
  const lastSeq = await c.base.readContract({ address: env.BOARD, abi: ABI, functionName: "lastSeq" });
  const symbols = {};
  for (const symbol of SYMBOLS) {
    const key = symbol32(symbol);
    const [price, coveredUntil, positions] = await Promise.all([
      c.base.readContract({ address: env.FEED, abi: ABI, functionName: "priceOf", args: [key] }),
      c.base.readContract({ address: env.FEED, abi: ABI, functionName: "coveredUntil", args: [key] }),
      openPositions(env, c, key),
    ]);
    symbols[symbol] = {
      lastClose: price.toString(),
      coveredUntil: Number(coveredUntil),
      positions: positions.map((p) => ({ seq: String(p.seq), state: p.state, coveredUntil: p.coveredUntil })),
    };
  }
  return { board: env.BOARD, feed: env.FEED, reactive: env.REACTIVE, lastSeq: Number(lastSeq), symbols };
}

export default {
  async scheduled(event, env, ctx) {
    ctx.waitUntil(run(env, new Date(event.scheduledTime)));
  },
  async fetch(_request, env) {
    const body = JSON.stringify(await status(env), null, 1);
    return new Response(body, { headers: { "content-type": "application/json", "access-control-allow-origin": "*" } });
  },
};
