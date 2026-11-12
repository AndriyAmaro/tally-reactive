// Cloudflare Worker: the off-chain half of the loop, every minute.
//   - every 5 minutes: publish any sealed Tally Desk verdict the VerdictBoard has not seen;
//   - every minute: for each symbol with an open position, build the price range (low, high, close) of the minutes
//     since the positions' coverage ended, from one-minute candles, and report it when it touches a level, when a
//     newer position needs its own start, or every 4 hours.
// It decides nothing: opening and closing are decided on-chain by TallyReactive on Reactive Lasna, from the ranges.
// GET / returns a public status (no key, no secret), used by the proof page and for monitoring.
import { DurableObject } from "cloudflare:workers";
import { createPublicClient, createWalletClient, defineChain, http, parseAbi, parseEther } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { baseSepolia } from "viem/chains";
import { BINANCE_KLINES, CANDLE_SOURCES, MINUTE, OPEN, SYMBOLS, dossiersFromTail, planRange, publishArgs, symbol32, topUp } from "./bridge.js";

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
  "function debt(address) view returns (uint256)",
  "function coverDebt()",
]);

// The reactive contract pays the Reactive system contract for every react(); the vault pays the callback proxy for
// every callback. Without funds a contract goes into debt and stops being served, so the Worker keeps both funded.
const SYSTEM = "0x8888888888888888888888888888888888888888";
const FUNDING = {
  reactive: { low: parseEther("0.1"), amount: parseEther("0.2"), reserve: parseEther("0.05") }, // lREACT on Lasna
  vault: { low: parseEther("0.0005"), amount: parseEther("0.001"), reserve: parseEther("0.0005") }, // ETH on Base
};

const lasna = defineChain({
  id: 5318007,
  name: "Reactive Lasna",
  nativeCurrency: { name: "lREACT", symbol: "lREACT", decimals: 18 },
  rpcUrls: { default: { http: ["https://lasna-rpc.rnk.dev/"] } },
});

function clients(env) {
  const base = createPublicClient({ chain: baseSepolia, transport: http(env.BASE_RPC) });
  const reactive = createPublicClient({ chain: lasna, transport: http(env.LASNA_RPC) });
  const account = env.PUBLISHER_KEY ? privateKeyToAccount(env.PUBLISHER_KEY) : null;
  const wallet = account && createWalletClient({ account, chain: baseSepolia, transport: http(env.BASE_RPC) });
  const lasnaWallet = account && createWalletClient({ account, chain: lasna, transport: http(env.LASNA_RPC) });
  return { base, reactive, wallet, lasnaWallet };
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
      const candles = source.read(await res.json());
      if (failures.length) console.warn(`candles for ${symbol} from ${source.name} after: ${failures.join("; ")}`);
      return { candles, source: source.name };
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

/** Balances and debts of the two paying contracts and of the wallet that refills them, on both chains. */
async function funding(env, c) {
  const owner = c.wallet?.account.address ?? env.PUBLISHER;
  const [reactive, reactiveDebt, lasnaWallet, vault, vaultDebt, baseWallet] = await Promise.all([
    c.reactive.getBalance({ address: env.REACTIVE }),
    c.reactive.readContract({ address: SYSTEM, abi: ABI, functionName: "debt", args: [env.REACTIVE] }),
    c.reactive.getBalance({ address: owner }),
    c.base.getBalance({ address: env.VAULT }),
    c.base.readContract({ address: env.PROXY, abi: ABI, functionName: "debt", args: [env.VAULT] }),
    c.base.getBalance({ address: owner }),
  ]);
  return { reactive, reactiveDebt, lasnaWallet, vault, vaultDebt, baseWallet };
}

async function keepFunded(env, c, log) {
  const f = await funding(env, c);
  const plans = [
    { name: "reactive", client: c.reactive, signer: c.lasnaWallet, to: env.REACTIVE, debt: f.reactiveDebt,
      send: topUp(f.reactive, FUNDING.reactive.low, FUNDING.reactive.amount, f.lasnaWallet, FUNDING.reactive.reserve) },
    { name: "vault", client: c.base, signer: c.wallet, to: env.VAULT, debt: f.vaultDebt,
      send: topUp(f.vault, FUNDING.vault.low, FUNDING.vault.amount, f.baseWallet, FUNDING.vault.reserve) },
  ];
  for (const p of plans) {
    if (p.send > 0n) {
      const hash = await p.signer.sendTransaction({ to: p.to, value: p.send });
      await p.client.waitForTransactionReceipt({ hash });
      log.push(`funded ${p.name} with ${p.send}: ${hash}`);
    }
    if (p.debt > 0n) {
      const hash = await p.signer.writeContract({ address: p.to, abi: ABI, functionName: "coverDebt" });
      await p.client.waitForTransactionReceipt({ hash });
      log.push(`covered ${p.name} debt ${p.debt}: ${hash}`);
    }
  }
}

async function run(env, when) {
  const c = clients(env);
  if (!c.wallet) throw new Error("PUBLISHER_KEY is not set");
  const log = [];
  if (when.getUTCMinutes() % 10 === 3) await keepFunded(env, c, log);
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
  const f = await funding(env, c);
  const ether = (wei) => Number(wei) / 1e18;
  const money = {
    reactiveLreact: ether(f.reactive), reactiveDebt: ether(f.reactiveDebt), walletLreact: ether(f.lasnaWallet),
    vaultEth: ether(f.vault), vaultDebt: ether(f.vaultDebt), walletEth: ether(f.baseWallet),
  };
  return { board: env.BOARD, feed: env.FEED, reactive: env.REACTIVE, vault: env.VAULT, lastSeq: Number(lastSeq), money, symbols };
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
