import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { RpcPeer } from "../src/rpc.js";
import type { Runner } from "../src/runner.js";
import { registerReliability } from "../src/reliability/rpc.js";
import { registerResearch } from "../src/workflows/research/rpc.js";

const secret = "fixture-only-credential";
const source = { id: "a", url: "https://example.org/resource", status: "retrieved", capturedAt: 100, text: "An archive opened in 1995." };
const input = {
  run_id: "archive", topic: "Archive", sources: [source], authorizeModel: true, shareBrand: false, forbiddenPhrases: [],
};
const proposal = { text: source.text, citations: [{ sourceId: "a", excerpt: source.text }] };
const support = { verdict: "supported", quote: source.text };
let root: string;
beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "research-guard-"));
  vi.stubEnv("FRONTBOT_DATA_DIR", root);
  vi.stubEnv("ANTHROPIC_API_KEY", secret);
});
afterEach(() => {
  vi.unstubAllEnvs();
  rmSync(root, { recursive: true, force: true });
});

function setup(...answers: unknown[]) {
  const incoming = new PassThrough(), outgoing = new PassThrough();
  const peer = new RpcPeer(outgoing, incoming);
  const run = vi.fn<Runner["run"]>(async ({ run_id }, emit) => {
    emit({ run_id, type: "text", text: secret });
    const answer = answers.shift();
    if (answer instanceof Error) throw answer;
    return { run_id, ok: true, summary: JSON.stringify(answer), input_tokens: 0, output_tokens: 0, cost_usd: 0 };
  });
  const lines: string[] = [];
  outgoing.on("data", line => lines.push(String(line)));
  registerResearch(new RpcPeer(incoming, outgoing), { run }, new Map());
  return { run, lines, request: (params: unknown = input) => peer.request("research.run", params) };
}

it("no admite secretos en solicitudes ni propuestas y no filtra errores o eventos del runner", async () => {
  const { run, lines, request } = setup(new Error(secret), [{ ...proposal, text: secret }]);
  for (const extra of [{ apiKey: secret }, { topic: secret }, { sources: [{ ...source, url: "https://u:p@example.org/" }] }]) {
    await expect(request({ ...input, ...extra })).rejects.toThrow("reliability_response_invalid");
  }
  expect(run).not.toHaveBeenCalled();
  await expect(request()).rejects.toThrow("reliability_execution_failed");
  await expect(request()).rejects.toThrow("reliability_response_invalid");
  expect(lines.join("")).not.toContain(secret);
  const files = readdirSync(root, { recursive: true, withFileTypes: true }).filter(item => item.isFile());
  for (const item of files) expect(readFileSync(join(item.parentPath, item.name)).includes(secret)).toBe(false);
});

it("un run_id no puede recuperar los datos de otro encargo ni cambiar de proveedor", async () => {
  const { request, run } = setup([proposal], support, ["claim-1"]);
  await expect(request()).resolves.toMatchObject({ status: "pending_review" });
  await expect(request({ ...input, topic: "Other" })).rejects.toThrow("research_run_conflict");
  await expect(request({ ...input, provider: "codex", codex_runtime: "api", model: "test" })).rejects.toThrow("research_run_conflict");
  await expect(request({ ...input, authorizeModel: false })).rejects.toThrow("reliability_not_authorized");
  expect(run).toHaveBeenCalledTimes(3);
});

it("conserva las verificaciones ya confirmadas si falla una consulta posterior", async () => {
  const { request, run } = setup([proposal, { ...proposal, text: "The opening was in 1995." }],
    support, new Error(secret), support, ["claim-1", "claim-2"]);
  await expect(request()).rejects.toThrow("reliability_execution_failed");
  await expect(request()).resolves.toMatchObject({ status: "pending_review", body: source.text + "\nThe opening was in 1995." });
  expect(run.mock.calls.map(([p]) => p.run_id)).toEqual(["archive:research", "archive:verify", "archive:verify", "archive:verify", "archive:draft"]);
});

it("no genera texto sin respaldo ni llama al modelo de redacción", async () => {
  const { request, run } = setup([proposal], { verdict: "unsupported" });
  await expect(request()).resolves.toMatchObject({ status: "insufficient_evidence", body: "" });
  expect(run).toHaveBeenCalledTimes(2);
});

it("dos afirmaciones idénticas comparten una sola consulta al juez", async () => {
  const { request, run } = setup([proposal, proposal], support, ["claim-1"]);
  await expect(request()).resolves.toMatchObject({ status: "pending_review", body: source.text });
  expect(run).toHaveBeenCalledTimes(3);
});

it("la reevaluación rechaza un borrador con credenciales antes de enviarlo", async () => {
  const incoming = new PassThrough(), outgoing = new PassThrough();
  const fetched = vi.spyOn(globalThis, "fetch").mockRejectedValue(new Error("offline"));
  try {
    registerReliability(new RpcPeer(incoming, outgoing), secret);
    const peer = new RpcPeer(outgoing, incoming);
    const { capturedAt, ...rest } = source;
    const params = (body: string) => ({
      runId: "archive", version: 2, attempt: 2, forbiddenPhrases: [], authorizeSemantic: true, body,
      context: { demo: false, sources: [{ ...rest, capturedAt }], claims: [
        { id: "claim-1", assertion: { kind: "prose", text: source.text }, citations: proposal.citations },
      ] },
    });
    for (const key of [secret, "sk-ant-" + "x".repeat(24)]) {
      await expect(peer.request("reliability.retry", params("Clave " + key))).rejects.toThrow("reliability_response_invalid");
    }
    expect(fetched).not.toHaveBeenCalled();
  } finally {
    fetched.mockRestore();
  }
});
