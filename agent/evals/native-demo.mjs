import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { RpcPeer } from "../dist/rpc.js";

const root = mkdtempSync(join(tmpdir(), "frontbot-iana-"));
const child = spawn(process.execPath, [fileURLToPath(new URL("../dist/main.js", import.meta.url))], {
  stdio: ["pipe", "pipe", "inherit"], env: { FRONTBOT_DATA_DIR: root, FRONTBOT_FAKE_AGENT: "1" },
});
const closed = once(child, "close");
const peer = new RpcPeer(child.stdout, child.stdin);
const signal = AbortSignal.timeout(15_000);
const shared = { runId: "iana-native-demo", trace: true, forbiddenPhrases: [] };
try {
  const initial = await peer.request("research.run", {
    run_id: shared.runId, trace: true, forbiddenPhrases: [], topic: "HTTP 404", demo: true, sources: [], shareBrand: false,
  }, { signal });
  const { body, context, ...review } = initial;
  const wrong = await peer.request("reliability.retry", {
    ...shared, version: 2, attempt: 2, context, body: "IANA HTTP status 404: OK",
  }, { signal });
  const corrected = await peer.request("reliability.retry", {
    ...shared, version: 3, attempt: 3, context, body,
  }, { signal });
  assert.equal(review.report.status, "passed");
  assert.equal(wrong.report.status, "needs_review");
  assert.equal(corrected.report.status, "passed");
  assert.equal(review.report.claims[0].status, "contradictory");
  assert.ok(review.trace.some((span) => span.name === "reliability.content"));
  console.log(JSON.stringify({ mode: "synthetic_input", generatedBody: body, initial: review, edited: wrong, corrected }, null, 2));
} finally {
  child.stdin.end();
  await closed;
  rmSync(root, { recursive: true, force: true });
}
