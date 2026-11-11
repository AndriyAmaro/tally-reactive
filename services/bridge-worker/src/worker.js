// Cloudflare Worker: the off-chain half of the loop, every minute.
//   - every 5 minutes: publish any sealed Tally Desk verdict the VerdictBoard has not seen;
//   - every minute: report the price of each symbol the reactive contract still follows, after a 0.20% move.
// It decides nothing: opening and closing are decided on-chain by TallyReactive on Reactive Lasna.
// GET / returns a public status (no key, no secret), used by the proof page and for monitoring.
import { createPublicClient, createWalletClient, defineChain, http, parseAbi } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { baseSepolia } from "viem/chains";
import { PRICE_SOURCES, SYMBOLS, dossiersFromTail, fixed8, publishArgs, shouldReport, symbol32 } from "./bridge.js";

const ABI = parseAbi([
  "function lastSeq() view returns (uint256)",
  "function publish(uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32)",
  "function priceOf(bytes32) view returns (uint256)",
  "function updatedAt(bytes32) view returns (uint256)",
  "function report(bytes32,uint256,uint256)",
  "function live(bytes32) view returns (uint256[])",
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
  const res = await fetch(url, { ...init, headers: { "User-Agent": "tally-reactive-bridge/1.0", ...(init?.headers ?? {}) } });
  if (!res.ok && res.status !== 206) throw new Error(`${url}: HTTP ${res.status}`);
  return res;
}

async function marketPrice(symbol) {
  const failures = [];
  for (const source of PRICE_SOURCES) {
    try {
      return { price: fixed8(source.read(await (await getJson(source.url(symbol))).json())), source: source.name };
    } catch (err) {
      failures.push(`${source.name}: ${err.message}`);
    }
  }
  throw new Error(`no price for ${symbol} (${failures.join("; ")})`);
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

async function reportPrices(env, c, log, nowS) {
  for (const symbol of SYMBOLS) {
    const key = symbol32(symbol);
    const live = await c.reactive.readContract({ address: env.REACTIVE, abi: ABI, functionName: "live", args: [key] });
    if (live.length === 0) continue; // no open position: a price would cost a reactive transaction for nothing
    const { price, source } = await marketPrice(symbol);
    const [last, updatedAt] = await Promise.all([
      c.base.readContract({ address: env.FEED, abi: ABI, functionName: "priceOf", args: [key] }),
      c.base.readContract({ address: env.FEED, abi: ABI, functionName: "updatedAt", args: [key] }),
    ]);
    if (!shouldReport(last, updatedAt, price, nowS)) continue;
    const hash = await c.wallet.writeContract({ address: env.FEED, abi: ABI, functionName: "report", args: [key, price, nowS] });
    await c.base.waitForTransactionReceipt({ hash });
    log.push(`price ${symbol} ${price} (${source}): ${hash}`);
  }
}

async function run(env, when) {
  const c = clients(env);
  if (!c.wallet) throw new Error("PUBLISHER_KEY is not set");
  const log = [];
  if (when.getUTCMinutes() % 5 === 0) await publishVerdicts(env, c, log);
  await reportPrices(env, c, log, BigInt(Math.floor(when.getTime() / 1000)));
  console.log(log.length ? log.join("\n") : "nothing to carry");
}

async function status(env) {
  const c = clients(env);
  const lastSeq = await c.base.readContract({ address: env.BOARD, abi: ABI, functionName: "lastSeq" });
  const symbols = {};
  for (const symbol of SYMBOLS) {
    const key = symbol32(symbol);
    const [price, updatedAt, live] = await Promise.all([
      c.base.readContract({ address: env.FEED, abi: ABI, functionName: "priceOf", args: [key] }),
      c.base.readContract({ address: env.FEED, abi: ABI, functionName: "updatedAt", args: [key] }),
      c.reactive.readContract({ address: env.REACTIVE, abi: ABI, functionName: "live", args: [key] }),
    ]);
    symbols[symbol] = { price: price.toString(), updatedAt: Number(updatedAt), livePositions: live.map(String) };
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
