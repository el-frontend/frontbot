// Prueba independiente con la sesión de Frontbot. Repetir el ID recupera el mismo trabajo.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, lstatSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { RpcPeer } from "../dist/rpc.js";

const [, , flag, id] = process.argv;
if (flag !== "--live" || !id || !/^[a-zA-Z0-9_-]{1,70}$/.test(id)) {
  console.error("Uso: node scripts/research-smoke.mjs --live <id>. Consume cuota de la sesión de Codex de Frontbot.");
  process.exit(2);
}
const root = process.env.FRONTBOT_DATA_DIR || join(homedir(), "Library", "Application Support", "Frontbot");
const home = join(root, "codex-home");
if (!existsSync(home) || !lstatSync(home).isDirectory()) {
  console.error("Conecta Codex en Frontbot antes de ejecutar la prueba.");
  process.exit(2);
}
const child = spawn(process.execPath, [fileURLToPath(new URL("../dist/main.js", import.meta.url))], {
  stdio: ["pipe", "pipe", "inherit"],
  env: { HOME: homedir(), PATH: process.env.PATH, TMPDIR: process.env.TMPDIR, USER: process.env.USER,
    FRONTBOT_DATA_DIR: root, FRONTBOT_CODEX_HOME: home, FRONTBOT_CODEX_BIN: process.env.FRONTBOT_CODEX_BIN },
});
const peer = new RpcPeer(child.stdout, child.stdin);
const signal = AbortSignal.timeout(180_000);
try {
  const status = await peer.request("codex.status", {}, { signal });
  const model = process.env.SMOKE_MODEL ?? "gpt-6-luna";
  if (!status.account || !status.models.includes(model)) throw new Error("Revisa la sesión de Frontbot y SMOKE_MODEL.");
  const params = {
    run_id: "smoke-" + id, provider: "codex", codex_runtime: "session", model,
    topic: "Indica en una frase la descripción del código HTTP 404 en el registro de IANA.",
    authorizeModel: true, shareBrand: false, forbiddenPhrases: [],
    sources: [{ id: "iana", status: "retrieved", capturedAt: Date.UTC(2026, 11, 22),
      url: "https://www.iana.org/assignments/http-status-codes/http-status-codes-1.csv",
      text: '404,Not Found,"[RFC 9110, Section 15.5.5]"' }],
  };
  const result = await peer.request("research.run", params, { signal });
  assert.equal(result.status, "pending_review");
  assert.match(result.body, /Not Found/i);
  assert.ok(result.report.claims.some(claim => claim.verdict === "corroborated"));
  assert.deepEqual(await peer.request("research.run", params, { signal }), result);
  console.error(result.run_id, result.status, result.body);
} finally {
  child.stdin.end();
}
