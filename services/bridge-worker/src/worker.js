// Cloudflare Worker: the off-chain half of the loop, every minute.
//   - every 5 minutes: publish any sealed Tally Desk verdict the VerdictBoard has not seen;
//   - every minute: for each symbol with an open position, build the price range (low, high, close) of the minutes
//     since the positions' coverage ended, from one-minute candles, and report it when it touches a level, when a
//     newer position needs its own start, or every 4 hours;
//   - while the price is within 0.50% of a level, a fast watch checks one-second candles every second and reports
//     the range as soon as a level is touched, without waiting for the minute to close.
// It decides nothing: opening and closing are decided on-chain by TallyReactive on Reactive Lasna, from the ranges.
// Every 2 minutes, in its own invocation, it indexes the loop's events on both chains into a journal (a Durable Object) and stores a snapshot
// for the public proof page: GET / is the page, GET /api/proof its data (public chain data only, no key, no secret).
import { DurableObject } from "cloudflare:workers";
import {
  createPublicClient, createWalletClient, defineChain, encodeAbiParameters, fallback, http, keccak256, nonceManager, parseAbi,
  parseAbiParameters, parseEther, toHex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { baseSepolia } from "viem/chains";
import {
  ACTIONS, BINANCE_KLINES, CANDLE_SOURCES, MINUTE, OPEN, SYMBOLS, alignTarget, binanceKlines, dossiersFromTail, fastRange, fastWindow, nearLevel,
  planRange, publishArgs, symbol32, topUp, windowPieces,
} from "./bridge.js";
import { aiSummary, canonical, dossierDigest } from "./dossier.js";
import { buildProof, closesOf, decodeRow } from "./journal.js";
import PAGE from "./page.html";

// the page recomputes dossier hashes in the browser with the very function the tests check
const PAGE_HTML = PAGE.replace("/*CANONICAL*/", canonical.toString());

const USER_AGENT = "tally-reactive-bridge/1.0";

const TICK_MS = 1000; // how often an armed fast watch checks one-second candles, from the start of one check to the next
const REPORT_GAS = 120_000n;
const ALIGN_GAS = 250_000n; // a PoolMirror alignment uses ~121k gas on Unichain Sepolia // a report uses ~36k gas (~70k on a symbol's first): a fixed limit skips the estimate

/**
 * Fetches Binance klines from a European data center: the Durable Object is created with a location hint and stays
 * there, while cron runs may land in the US, where Binance answers 451. It relays Binance kline URLs and nothing else.
 * It also runs the fast watch (armed by the minute cron near a level), since it sits next to Binance.
 */
export class BinanceRelay extends DurableObject {
  async fetch(request) {
    const target = new URL(request.url).searchParams.get("u") ?? "";
    if (!target.startsWith(BINANCE_KLINES)) return new Response("only Binance klines", { status: 400 });
    return fetch(target, { headers: { "User-Agent": USER_AGENT } });
  }

  /** Watches one symbol until `watch.until` (unix seconds); the minute cron re-arms it while the price stays near. */
  async arm(watch) {
    await this.ctx.storage.put(`watch:${watch.symbol}`, watch);
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + TICK_MS);
  }

  async alarm() {
    const started = Date.now();
    const nowS = Math.floor(started / 1000);
    const watches = [...(await this.ctx.storage.list({ prefix: "watch:" }))];
    // every symbol at once, so a range being sent for one never delays the check of another
    const done = await Promise.all(watches.map(async ([, watch]) => {
      if (watch.until < nowS) return true;
      try {
        return await fastCheck(this.env, watch, nowS);
      } catch (err) {
        console.error(`fast watch ${watch.symbol}: ${err.message}`);
        return false;
      }
    }));
    await Promise.all(watches.filter((_, i) => done[i]).map(([key]) => this.ctx.storage.delete(key)));
    if (done.includes(false)) await this.ctx.storage.setAlarm(started + TICK_MS);
  }
}

/**
 * One check of an armed watch: the last 90 one-second candles; at a touch, the whole window since the coverage (1m
 * candles for whole minutes, 1s at the edges) goes out as one range. Returns true when the watch is finished: a range
 * was sent, or the feed moved since the watch was armed (stale; the minute cron re-arms it with fresh state).
 */
async function fastCheck(env, watch, nowS) {
  const read = CANDLE_SOURCES[0].read;
  const klines = async (interval, from, to) => read(await (await getJson(binanceKlines(watch.symbol, interval, from, to))).json());
  const seconds = await klines("1s", Math.max(watch.from, nowS - 90), nowS + 1);
  const window = fastWindow({ feedCoveredUntil: watch.feedCoveredUntil, positions: watch.positions, seconds, nowS });
  if (!window) return false;
  const detectedAt = Math.floor(Date.now() / 1000);
  const c = clients(env);
  const key = symbol32(watch.symbol);
  const plan = windowPieces(window.from, window.to);
  const [feed, ...pieces] = await Promise.all([
    c.base.readContract({ address: env.FEED, abi: ABI, functionName: "coveredUntil", args: [key] }),
    ...plan.map(([interval, s, e]) => klines(interval, s, e)),
  ]);
  if (Number(feed) !== watch.feedCoveredUntil) return true;
  // Binance has a 1m candle for every minute; fewer means a capped answer, and the minute cron takes over
  if (plan.some(([interval, s, e], i) => interval === "1m" && pieces[i].length !== (e - s) / MINUTE)) return false;
  const range = fastRange(window, watch.positions, pieces.flat(), seconds);
  if (!range) return false;
  const { low, high, close } = range;
  const args = [key, low, high, close, BigInt(window.from), BigInt(window.to), symbol32("binance")];
  // no wait for the receipt: if the report fails, the feed stays where it was and the minute cron sends the range
  const hash = await write(c.wallet, { address: env.FEED, abi: ABI, functionName: "report", args, gas: REPORT_GAS });
  // the close lands on Unichain a second or two later: the pool must trade at the touch by then
  await alignPool(env, c, watch.symbol, close).catch((err) => console.warn(`pool ${watch.symbol} not aligned at the touch: ${err.message}`));
  const sentAt = Math.floor(Date.now() / 1000);
  await journalOf(env).put(`fast:${hash}`, JSON.stringify({ symbol: watch.symbol, touchAt: window.touchAt, detectedAt, sentAt }));
  console.log(`fast range ${watch.symbol} ${window.from}-${window.to} touch at ${window.touchAt} low ${low} high ${high}: ${hash}`);
  return true;
}

/** The loop's events from both chains, decoded, plus a key-value table for the indexing cursors and the snapshot. */
export class Journal extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec("CREATE TABLE IF NOT EXISTS rows (chain TEXT, block INTEGER, log_index INTEGER, json TEXT, PRIMARY KEY (chain, block, log_index))");
    this.sql.exec("CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT)");
  }
  get(k) {
    return this.sql.exec("SELECT v FROM kv WHERE k = ?", k).toArray()[0]?.v ?? null;
  }
  put(k, v) {
    this.sql.exec("INSERT OR REPLACE INTO kv VALUES (?, ?)", k, v);
  }
  /** Stores the rows of a block span and moves the chain's cursor to its end, atomically. */
  append(chain, toBlock, rows) {
    this.ctx.storage.transactionSync(() => {
      for (const r of rows) this.sql.exec("INSERT OR IGNORE INTO rows VALUES (?, ?, ?, ?)", chain, r.block, r.logIndex, JSON.stringify(r));
      this.put(`cursor:${chain}`, String(toBlock));
    });
  }
  rows() {
    return this.sql.exec("SELECT json FROM rows").toArray().map((r) => JSON.parse(r.json));
  }
  putIfAbsent(k, v) {
    this.sql.exec("INSERT OR IGNORE INTO kv VALUES (?, ?)", k, v);
  }
  /** Adds one to a counter. */
  count(k) {
    this.sql.exec("INSERT INTO kv VALUES (?, '1') ON CONFLICT(k) DO UPDATE SET v = CAST(v AS INTEGER) + 1", k);
  }
  /** Every stored value whose key starts with `prefix`, as { key: value }. */
  withPrefix(prefix) {
    const rows = this.sql.exec("SELECT k, v FROM kv WHERE substr(k, 1, ?) = ?", prefix.length, prefix).toArray();
    return Object.fromEntries(rows.map((r) => [r.k, r.v]));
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
  "function getSlot0(bytes32) view returns (uint160,int24,uint24,uint24)",
  "function align((address,address,uint24,int24,address),uint160) returns (bool)",
]);

// The reactive contract pays the Reactive system contract for every react(); the vault pays the callback proxy for
// every callback. Without funds a contract goes into debt and stops being served, so the Worker keeps both funded.
const SYSTEM = "0x8888888888888888888888888888888888888888";
const FUNDING = {
  reactive: { low: parseEther("0.1"), amount: parseEther("0.2"), reserve: parseEther("0.05") }, // lREACT on Lasna
  vault: { low: parseEther("0.0005"), amount: parseEther("0.001"), reserve: parseEther("0.0005") }, // ETH on Unichain
};

const unichainSepolia = defineChain({
  id: 1301,
  name: "Unichain Sepolia",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: ["https://sepolia.unichain.org"] } },
});

const lasna = defineChain({
  id: 5318007,
  name: "Reactive Lasna",
  nativeCurrency: { name: "lREACT", symbol: "lREACT", decimals: 18 },
  rpcUrls: { default: { http: ["https://lasna-rpc.rnk.dev/"] } },
});

function clients(env) {
  // sepolia.base.org answers HTTP 429 now and then; publicnode takes over for that call
  const baseRpc = fallback([http(env.BASE_RPC), http(env.BASE_LOGS_RPC)]);
  const base = createPublicClient({ chain: baseSepolia, transport: baseRpc });
  const reactive = createPublicClient({ chain: lasna, transport: http(env.LASNA_RPC) });
  // nonceManager counts in-flight transactions, so two symbols reported in the same second never share a nonce
  const account = env.PUBLISHER_KEY ? privateKeyToAccount(env.PUBLISHER_KEY, { nonceManager }) : null;
  const wallet = account && createWalletClient({ account, chain: baseSepolia, transport: baseRpc });
  const lasnaWallet = account && createWalletClient({ account, chain: lasna, transport: http(env.LASNA_RPC) });
  // sepolia.base.org caps eth_getLogs at 200 blocks (40 s of Base Sepolia); the journal reads logs from publicnode
  const baseLogs = createPublicClient({ chain: baseSepolia, transport: http(env.BASE_LOGS_RPC) });
  // v3: the vault lives on Unichain Sepolia, the destination of the loop
  const dest = createPublicClient({ chain: unichainSepolia, transport: http(env.DEST_RPC) });
  const destWallet = account && createWalletClient({ account, chain: unichainSepolia, transport: http(env.DEST_RPC) });
  return { base, reactive, wallet, lasnaWallet, baseLogs, dest, destWallet };
}

/** v3's reactive contract, and v2's until it has no position left (it keeps closing what it opened). */
const reactivesOf = (env) => [env.REACTIVE, env.REACTIVE_V2].filter(Boolean);

/**
 * The minute cron and the fast watch's Durable Object send to Base Sepolia from one key, each with its own nonce
 * counter: if both send at once, one gets "nonce too low", and a second try takes the next nonce.
 */
async function write(wallet, request) {
  try {
    return await wallet.writeContract(request);
  } catch (err) {
    if (!/nonce/i.test(err.message)) throw err;
    return wallet.writeContract(request);
  }
}

async function getJson(url, init) {
  const res = await fetch(url, { ...init, headers: { "User-Agent": USER_AGENT, ...(init?.headers ?? {}) } });
  if (!res.ok && res.status !== 206) throw new Error(`${url}: HTTP ${res.status}`);
  return res;
}

const relayOf = (env) => env.RELAY.get(env.RELAY.idFromName("binance"), { locationHint: "weur" });

async function relayed(env, url) {
  const relay = relayOf(env);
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

/** v3-DEX: the Uniswap v4 pool a symbol trades in (MARKETS, from deployments/v3dex.json), or null without v3-DEX. */
function poolOf(env, symbol) {
  const m = env.MARKETS ? JSON.parse(env.MARKETS)[symbol] : null;
  if (!m) return null;
  const key = [m.currency0, m.currency1, Number(env.POOL_FEE), Number(env.TICK_SPACING), "0x0000000000000000000000000000000000000000"];
  return { key, id: keccak256(encodeAbiParameters(POOL_KEY, key)), baseIsToken0: m.base.toLowerCase() === m.currency0.toLowerCase() };
}
const POOL_KEY = parseAbiParameters("address,address,uint24,int24,address");

/**
 * Moves a symbol's pool to the exchange's price when it has drifted past ALIGN_BPS, as an arbitrageur would on a
 * real market, so DexVault's swaps fill at Binance's price. Returns the transaction hash, or null when nothing moved.
 */
async function alignPool(env, c, symbol, price8, { wait = false } = {}) {
  const pool = poolOf(env, symbol);
  if (!pool || !c.destWallet) return null;
  const [sqrtPriceX96] = await c.dest.readContract({ address: env.STATE_VIEW, abi: ABI, functionName: "getSlot0", args: [pool.id] });
  const target = alignTarget(sqrtPriceX96, price8, pool.baseIsToken0);
  if (target === null) return null;
  const hash = await write(c.destWallet, { address: env.MIRROR, abi: ABI, functionName: "align", args: [pool.key, target], gas: ALIGN_GAS });
  if (wait) await c.dest.waitForTransactionReceipt({ hash });
  return hash;
}

/** The last traded price of a symbol, 8 decimals, from the candle sources (the minute still open is included). */
async function lastPrice(env, symbol, nowS) {
  const { candles } = await marketCandles(env, symbol, nowS - 2 * MINUTE, nowS);
  if (!candles.length) throw new Error(`no recent candle for ${symbol}`);
  return candles.at(-1).c;
}

/** The positions of a symbol that are still live, in every reactive contract that holds some: they share the feed. */
async function openPositions(env, c, key, reactives = reactivesOf(env)) {
  const lists = await Promise.all(reactives.map(async (address) => {
    const seqs = await c.reactive.readContract({ address, abi: ABI, functionName: "live", args: [key] });
    const rows = await Promise.all(seqs.map((seq) => c.reactive.readContract({ address, abi: ABI, functionName: "positions", args: [seq] })));
    return rows.map(([, side, state, coveredUntil, stop, target], i) => ({ seq: seqs[i], side, state, coveredUntil: Number(coveredUntil), stop, target }));
  }));
  return lists.flat();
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
    const { symbol } = dossier.evidence;
    const action = ACTIONS[dossier.verdict.action];
    if ((action === ACTIONS.LONG || action === ACTIONS.SHORT) && poolOf(env, symbol)) {
      // the position opens a second or two after the verdict lands: the pool must already trade at the market
      try {
        const aligned = await alignPool(env, c, symbol, await lastPrice(env, symbol, Math.floor(Date.now() / 1000)), { wait: true });
        if (aligned) log.push(`pool ${symbol} aligned before verdict ${dossier.seq}: ${aligned}`);
      } catch (err) {
        log.push(`pool ${symbol} not aligned before verdict ${dossier.seq}: ${err.message}`);
      }
    }
    const hash = await write(c.wallet, { address: env.BOARD, abi: ABI, functionName: "publish", args: publishArgs(dossier) });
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
    // no wait for a closed minute: right after a range there is none to report, but the price can already be near a
    // level, and the fast watch must be on it (Binance answers with the minute still open)
    const { candles, source } = await marketCandles(env, symbol, from, nowS);
    // after a fast range the coverage ends mid-minute: Binance's one-second candles fill it to the next minute; other
    // sources have none, so the range starts at the minute and the reactive contract flags the gap (code 11)
    const minute = Math.ceil(from / MINUTE) * MINUTE;
    const head = minute > from && source === "binance"
      ? CANDLE_SOURCES[0].read(await (await relayed(env, binanceKlines(symbol, "1s", from, minute))).json())
      : [];
    const latest = candles.at(-1) ?? head.at(-1);
    if (latest && poolOf(env, symbol)) {
      try {
        const aligned = await alignPool(env, c, symbol, latest.c);
        if (aligned) log.push(`pool ${symbol} aligned to ${latest.c}: ${aligned}`);
      } catch (err) {
        log.push(`pool ${symbol} not aligned: ${err.message}`);
      }
    }
    const covered = minute > from && source !== "binance" ? Math.max(feedCoveredUntil, minute) : feedCoveredUntil;
    const plan = planRange({ feedCoveredUntil: covered, positions, candles, head, nowS });
    if (!plan) {
      const last = candles.at(-1) ?? head.at(-1); // within the minute a fast range ended in, only seconds exist
      if (source === "binance" && last && (nearLevel(positions, last.l) || nearLevel(positions, last.h))) {
        const watched = positions.map(({ side, coveredUntil, stop, target }) => ({ side, coveredUntil, stop, target }));
        await relayOf(env).arm({ symbol, positions: watched, feedCoveredUntil, from, until: nowS + 75 });
        log.push(`fast watch armed on ${symbol} (last ${last.l}-${last.h})`);
      }
      continue;
    }
    const args = [key, plan.low, plan.high, plan.close, BigInt(plan.from), BigInt(plan.to), symbol32(source)];
    const hash = await write(c.wallet, { address: env.FEED, abi: ABI, functionName: "report", args });
    await c.base.waitForTransactionReceipt({ hash });
    log.push(`range ${symbol} ${plan.why} ${plan.from}-${plan.to} low ${plan.low} high ${plan.high} (${source}): ${hash}`);
  }
}

/** Balances and debts of the paying contracts and of the wallet that refills them, on Lasna, Unichain and Base. */
async function funding(env, c) {
  const owner = c.wallet?.account.address ?? env.PUBLISHER;
  const v2 = env.REACTIVE_V2;
  const [reactive, reactiveDebt, lasnaWallet, vault, vaultDebt, destWallet, baseWallet, v2Reactive, v2Debt, v2Live] = await Promise.all([
    c.reactive.getBalance({ address: env.REACTIVE }),
    c.reactive.readContract({ address: SYSTEM, abi: ABI, functionName: "debt", args: [env.REACTIVE] }),
    c.reactive.getBalance({ address: owner }),
    c.dest.getBalance({ address: env.VAULT }),
    c.dest.readContract({ address: env.PROXY, abi: ABI, functionName: "debt", args: [env.VAULT] }),
    c.dest.getBalance({ address: owner }),
    c.base.getBalance({ address: owner }),
    v2 ? c.reactive.getBalance({ address: v2 }) : 0n,
    v2 ? c.reactive.readContract({ address: SYSTEM, abi: ABI, functionName: "debt", args: [v2] }) : 0n,
    v2 ? Promise.all(SYMBOLS.map((s) => openPositions(env, c, symbol32(s), [v2]))).then((l) => l.flat().length) : 0,
  ]);
  return { reactive, reactiveDebt, lasnaWallet, vault, vaultDebt, destWallet, baseWallet, v2Reactive, v2Debt, v2Live };
}

async function keepFunded(env, c, log) {
  const f = await funding(env, c);
  const plans = [
    // Lasna refuses EIP-1559 transactions with a zero tip ("Missing or invalid parameters"): send legacy ones there
    { name: "reactive", client: c.reactive, signer: c.lasnaWallet, to: env.REACTIVE, debt: f.reactiveDebt, tx: { type: "legacy" },
      send: topUp(f.reactive, FUNDING.reactive.low, FUNDING.reactive.amount, f.lasnaWallet, FUNDING.reactive.reserve) },
    { name: "vault", client: c.dest, signer: c.destWallet, to: env.VAULT, debt: f.vaultDebt,
      send: topUp(f.vault, FUNDING.vault.low, FUNDING.vault.amount, f.destWallet, FUNDING.vault.reserve) },
  ];
  // v2's reactive contract is kept funded only while it still holds a position to close
  if (f.v2Live > 0) plans.push({ name: "reactive v2", client: c.reactive, signer: c.lasnaWallet, to: env.REACTIVE_V2, debt: f.v2Debt,
    tx: { type: "legacy" }, send: topUp(f.v2Reactive, FUNDING.reactive.low, FUNDING.reactive.amount, f.lasnaWallet, FUNDING.reactive.reserve) });
  for (const p of plans) {
    if (p.send > 0n) {
      const hash = await p.signer.sendTransaction({ to: p.to, value: p.send, ...p.tx });
      await p.client.waitForTransactionReceipt({ hash });
      log.push(`funded ${p.name} with ${p.send}: ${hash}`);
      await journalOf(env).put(`funding:${hash}`, JSON.stringify({ at: Math.floor(Date.now() / 1000), name: p.name, kind: "refill", amount: Number(p.send) / 1e18 }));
    }
    if (p.debt > 0n) {
      const hash = await p.signer.writeContract({ address: p.to, abi: ABI, functionName: "coverDebt", ...p.tx });
      await p.client.waitForTransactionReceipt({ hash });
      log.push(`covered ${p.name} debt ${p.debt}: ${hash}`);
      await journalOf(env).put(`funding:${hash}`, JSON.stringify({ at: Math.floor(Date.now() / 1000), name: p.name, kind: "cover", amount: Number(p.debt) / 1e18 }));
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

async function status(env, c) {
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
    vaultEth: ether(f.vault), vaultDebt: ether(f.vaultDebt), walletEth: ether(f.baseWallet), walletDestEth: ether(f.destWallet),
    v2ReactiveLreact: ether(f.v2Reactive), v2Live: f.v2Live,
  };
  return { board: env.BOARD, feed: env.FEED, reactive: env.REACTIVE, vault: env.VAULT, vaultChain: "unichain",
    reactiveV2: env.REACTIVE_V2 ?? null, vaultV2: env.VAULT_V2 ?? null, lastSeq: Number(lastSeq), money, symbols };
}

const JOURNAL_CRON = "*/2 * * * *"; // must match wrangler.toml

/** Counts each bridge run as ok or failed (and keeps the last failure), for the page's record of running unattended. */
async function tallied(env, runs) {
  const journal = journalOf(env);
  await journal.putIfAbsent("runs:since", String(Math.floor(Date.now() / 1000)));
  try {
    await runs;
    await journal.count("runs:ok");
  } catch (err) {
    await journal.count("runs:failed");
    await journal.put("runs:lastFailure", JSON.stringify({ at: Math.floor(Date.now() / 1000), message: String(err.message).slice(0, 300) }));
    throw err;
  }
}

// viem's messages carry the request body (a signed transaction): keep the summary, status and URL for the page
const briefFailure = (f) => ({ at: f.at, message: f.message.split("\n").filter((l) => l && !l.startsWith("Request body")).join(" ").slice(0, 160) });

/** What the system did on its own since the deployment, from the journal. */
function autonomy(env, rows, kv) {
  const txs = (pred) => new Set(rows.filter(pred).map((r) => r.tx)).size;
  const funding = Object.entries(kv).filter(([k]) => k.startsWith("funding:")).map(([, v]) => JSON.parse(v));
  return {
    since: Number(env.DEPLOYED_AT),
    runsSince: Number(kv["runs:since"] ?? 0),
    runsOk: Number(kv["runs:ok"] ?? 0),
    runsFailed: Number(kv["runs:failed"] ?? 0),
    lastFailure: kv["runs:lastFailure"] ? briefFailure(JSON.parse(kv["runs:lastFailure"])) : null,
    verdicts: rows.filter((r) => r.name === "VerdictSealed").length,
    reactiveTxs: txs((r) => r.chain === "lasna"),
    callbacks: txs((r) => ["PositionOpened", "PositionClosed", "OpenRejected", "CloseIgnored"].includes(r.name)),
    ranges: rows.filter((r) => r.name === "PriceRange").length,
    fastRanges: Object.keys(kv).filter((k) => k.startsWith("fast:")).length,
    refills: funding.filter((f) => f.kind === "refill").length,
    covers: funding.filter((f) => f.kind === "cover").length,
  };
}
const journalOf = (env) => env.JOURNAL.get(env.JOURNAL.idFromName("proof"));
const LOG_SPAN = 25_000; // blocks per eth_getLogs call: Lasna refuses spans over 30k; catches up in a few runs, then ~300 a minute
const SAFE_LAG = { base: 10, lasna: 3, unichain: 3 }; // stay this many blocks behind the head, out of reach of a short reorg

/** Reads the new logs of our contracts on the three chains, from each chain's cursor, into the journal. */
async function index(env, c, journal) {
  const spans = [
    { chain: "base", client: c.baseLogs, address: [env.BOARD, env.FEED, env.VAULT_V2].filter(Boolean), from: Number(env.FROM_BLOCK) },
    { chain: "lasna", client: c.reactive, address: reactivesOf(env), from: Number(env.LASNA_FROM_BLOCK) },
    { chain: "unichain", client: c.dest, address: [env.VAULT], from: Number(env.DEST_FROM_BLOCK) },
  ];
  for (const { chain, client, address, from } of spans) {
    const cursor = Number((await journal.get(`cursor:${chain}`)) ?? from - 1);
    const head = Number(await client.getBlockNumber()) - SAFE_LAG[chain];
    if (head <= cursor) continue;
    const to = Math.min(head, cursor + LOG_SPAN);
    const logs = await client.request({ method: "eth_getLogs", params: [{ address, fromBlock: toHex(cursor + 1), toBlock: toHex(to) }] });
    const rows = [];
    for (const log of logs) {
      // Lasna fills blockTimestamp with 0x0, so a zero means "ask the block"
      const time = Number(log.blockTimestamp ?? 0) || Number((await client.getBlock({ blockNumber: BigInt(log.blockNumber) })).timestamp);
      const row = decodeRow(chain, log, time);
      if (row) rows.push(row);
    }
    await journal.append(chain, to, rows);
  }
}

/** One dossier from the public ledger: the head file when it is the newest, else the tail of the ledger. */
async function dossierFor(env, seq) {
  const head = await (await getJson(`${env.LEDGER_BASE}head.json`)).json();
  if (head.seq < seq) return null;
  if (head.seq === seq) return (await getJson(`${env.LEDGER_BASE}head-dossier.json`)).json();
  const tail = await (await getJson(`${env.LEDGER_BASE}ledger.jsonl`, { headers: { Range: "bytes=-2000000" } })).text();
  return dossiersFromTail(tail, seq).find((d) => d.seq === seq) ?? null;
}

/**
 * Keeps the dossier of one more sealed verdict (at most one per run: a dossier is ~100 kB), with its AI summary and
 * whether its recomputed hash matches both the ledger and the hash sealed on-chain. Returns the AI summaries by key.
 */
async function keepDossier(env, journal, verdicts) {
  const have = await journal.withPrefix("ai:");
  const next = verdicts.find((v) => v.dossierHash && !have[`ai:${v.seq}`]);
  if (!next) return have;
  const dossier = await dossierFor(env, next.seq);
  if (!dossier) return have;
  const digest = await dossierDigest(dossier);
  const ai = JSON.stringify({ ...aiSummary(dossier), verified: digest === dossier.hash && `0x${digest}` === next.dossierHash });
  await journal.put(`dossier:${next.seq}`, JSON.stringify(dossier));
  await journal.put(`ai:${next.seq}`, ai);
  return { ...have, [`ai:${next.seq}`]: ai };
}

/** Indexes, then stores what the proof page shows, so a page view reads one stored value and never an RPC. */
async function record(env) {
  const c = clients(env);
  const journal = journalOf(env);
  await index(env, c, journal);
  const rows = await journal.rows();
  const proof = buildProof(rows);
  const ai = await keepDossier(env, journal, proof.verdicts);
  for (const v of proof.verdicts) v.ai = ai[`ai:${v.seq}`] ? JSON.parse(ai[`ai:${v.seq}`]) : null;
  const fast = await journal.withPrefix("fast:"); // when Binance touched the level, for ranges the fast watch sent
  for (const r of Object.values(proof.ranges).flat()) if (fast[`fast:${r.tx}`]) r.fast = JSON.parse(fast[`fast:${r.tx}`]);
  proof.closes = closesOf(proof.verdicts);
  const kv = { ...(await journal.withPrefix("runs:")), ...(await journal.withPrefix("funding:")), ...fast };
  const snapshot = { at: Math.floor(Date.now() / 1000), status: await status(env, c), autonomy: autonomy(env, rows, kv), ...proof };
  await journal.put("snapshot", JSON.stringify(snapshot));
}

let lastSnapshot = { at: 0, body: null };
const dossierCache = new Map();

const PAGE_HEADERS = {
  "content-type": "text/html; charset=utf-8",
  "content-security-policy": "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline' https://fonts.googleapis.com; font-src https://fonts.gstatic.com; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};

export default {
  async scheduled(event, env) {
    // separate cron triggers, so the journal never spends the bridge's CPU budget nor fails its run; awaited, since
    // work left to waitUntil is cancelled about 30 s after the handler returns
    await (event.cron === JOURNAL_CRON ? record(env) : tallied(env, run(env, new Date(event.scheduledTime))));
  },
  async fetch(request, env) {
    if (request.method !== "GET" && request.method !== "HEAD") return new Response("GET only", { status: 405 });
    const { pathname } = new URL(request.url);
    if (pathname === "/") return new Response(PAGE_HTML, { headers: PAGE_HEADERS });
    const json = { "content-type": "application/json", "access-control-allow-origin": "*", "cache-control": "no-cache" };
    if (pathname === "/api/proof") {
      // shortcut: per-isolate cache, so bursts of page views cost one Durable Object read per 20 s per isolate
      if (Date.now() - lastSnapshot.at > 20_000) lastSnapshot = { at: Date.now(), body: await journalOf(env).get("snapshot") };
      const snapshot = lastSnapshot.body;
      if (!snapshot) return new Response(JSON.stringify({ error: "no snapshot yet: the Worker writes one every 2 minutes" }), { status: 503, headers: json });
      return new Response(snapshot, { headers: json });
    }
    const dossier = pathname.match(/^\/api\/dossier\/(\d{1,9})$/);
    if (dossier) {
      const seq = Number(dossier[1]);
      const body = dossierCache.get(seq) ?? (await journalOf(env).get(`dossier:${seq}`)); // dossiers never change
      if (body && dossierCache.size < 50) dossierCache.set(seq, body);
      if (!body) return new Response(JSON.stringify({ error: "this dossier is not in the journal yet" }), { status: 404, headers: json });
      return new Response(body, { headers: json });
    }
    return new Response("not found", { status: 404 });
  },
};
