import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { aiSummary, canonical, dossierDigest } from "../src/dossier.js";

// Dossier 842 exactly as the public ledger serves it (head-dossier.json on 2026-11-12).
const dossier = JSON.parse(readFileSync(new URL("./fixtures/dossier-842.json", import.meta.url)));

test("canonical follows RFC 8785 on the cases the ledger meets", () => {
  assert.equal(canonical({ b: 1, a: [100.0, 5.8e-5, -0.5, "é\n"], c: null, d: true }), '{"a":[100,0.000058,-0.5,"é\\n"],"b":1,"c":null,"d":true}');
  assert.throws(() => canonical({ x: NaN }));
  assert.throws(() => canonical(2 ** 60));
});

test("the recomputed hash of dossier 842 is the hash on the ledger and on-chain", async () => {
  assert.equal(await dossierDigest(dossier), "3c889c5862c8261a0ccdff827e724243f42fad8f9b653c2e145386dfae3ed828");
  assert.equal(dossier.hash, "3c889c5862c8261a0ccdff827e724243f42fad8f9b653c2e145386dfae3ed828");
  const tampered = { ...dossier, verdict: { ...dossier.verdict, stop: 86 } };
  assert.notEqual(await dossierDigest(tampered), dossier.hash);
});

test("aiSummary names the models, the claims, the judge and the cost of 842", () => {
  const ai = aiSummary(dossier);
  assert.equal(ai.action, "SHORT");
  assert.deepEqual([ai.bullScore, ai.bearScore, ai.edge, ai.threshold], [0.5, 5, -4.5, 1.5]);
  assert.equal(ai.bull.model, "openai/gpt-oss-120b");
  assert.equal(ai.bear.model, "nvidia.nemotron-super-3-120b");
  assert.equal(ai.bear.claims.length, 4);
  assert.deepEqual([ai.judge.lean, ai.judge.accepted, ai.judge.rejectedBecause], ["bear", false, "number not in relied-on evidence: 84.13"]);
  assert.equal(ai.calls, 24);
  assert.equal(ai.models.length, 6);
  assert.equal(ai.costUsd, 0.049178);
  assert.equal(ai.closure, "pass");
});
