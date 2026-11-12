// The AI side of a verdict: the dossier the Tally Desk agent sealed, checked against the hash written on-chain, and
// summarized for the proof page (who argued what, which models ran, what it cost). Pure, no network, no key.

/**
 * Canonical JSON (RFC 8785, JCS), the text the ledger hashes: keys sorted by UTF-16 code unit (JavaScript's sort),
 * numbers as ECMAScript writes them, no whitespace. Self-contained on purpose: the proof page embeds this exact
 * function (via toString) to recompute a dossier's hash in the visitor's browser.
 */
export function canonical(value) {
  if (typeof value === "number" && (!Number.isFinite(value) || (Number.isInteger(value) && Math.abs(value) > 2 ** 53))) {
    throw new Error("number outside I-JSON");
  }
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return "[" + value.map(canonical).join(",") + "]";
  return "{" + Object.keys(value).sort().map((k) => JSON.stringify(k) + ":" + canonical(value[k])).join(",") + "}";
}

/** The ledger's hash of a dossier: SHA-256 of the canonical JSON of everything but its own `hash` field. */
export async function dossierDigest(dossier) {
  const { hash, ...body } = dossier;
  const bytes = new TextEncoder().encode(canonical(body));
  const sum = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return [...sum].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Every model receipt in the dossier (analysts, checker, judge, narrative voices, web search, sandbox). */
function receipts(node, out = []) {
  if (Array.isArray(node)) node.forEach((n) => receipts(n, out));
  else if (node && typeof node === "object") {
    if (node.schema === "otari-receipt/1") out.push(node);
    Object.values(node).forEach((n) => receipts(n, out));
  }
  return out;
}

const model = (servedBy) => (servedBy ?? "").split(":").slice(1).join(":") || servedBy || "?";
const claims = (side) => (side?.accepted ?? []).map((c) => c.claim);

/** What the page shows about the AI behind one verdict. */
export function aiSummary(dossier) {
  const { verdict, llm } = dossier;
  const calls = receipts(dossier);
  const checks = llm.checker?.checks ?? [];
  const ruling = llm.judge?.ruling;
  return {
    seq: dossier.seq,
    hash: dossier.hash,
    action: verdict.action,
    rationale: verdict.rationale,
    rulesVersion: verdict.rules_version,
    bullScore: verdict.bull_score,
    bearScore: verdict.bear_score,
    edge: verdict.edge,
    threshold: verdict.threshold,
    bull: { model: model(llm.bull?.served_by), claims: claims(llm.bull) },
    bear: { model: model(llm.bear?.served_by), claims: claims(llm.bear) },
    checker: { model: model(llm.checker?.served_by), supported: checks.filter((c) => c.supported).length, total: checks.length },
    judge: ruling && {
      model: model(llm.judge.served_by), lean: ruling.lean, conviction: ruling.conviction, reason: ruling.reason,
      accepted: llm.judge.accepted, rejectedBecause: llm.judge.rejected_because ?? null,
    },
    closure: dossier.closure?.outcome ?? null,
    calls: calls.length,
    models: [...new Set(calls.map((r) => r.served_model).filter(Boolean))].sort(),
    costUsd: Math.round(calls.reduce((sum, r) => sum + Number(r.cost_usd ?? 0), 0) * 1e6) / 1e6,
  };
}
