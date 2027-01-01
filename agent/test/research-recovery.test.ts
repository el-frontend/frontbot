import { SqliteWorkflowRunStore } from "@future-agi/omega-core";
import { fork } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { DatabaseSync } from "node:sqlite";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

const input = {
  run_id: "archive", topic: "Archivo", provider: "codex", codex_runtime: "session", model: "gpt-6-sol",
  sources: [{ id: "a", url: "https://example.org/a", status: "retrieved", capturedAt: 100, text: "Es un archivo. Abrió en 1995." }],
  authorizeModel: true, shareBrand: false, forbiddenPhrases: [],
};

let root: string;
beforeEach(() => { root = mkdtempSync(join(tmpdir(), "research-test-")); });
afterEach(() => rmSync(root, { recursive: true, force: true }));
const calls = () => readFileSync(join(root, "calls"), "utf8").trim().split("\n");

async function run(params = input, pause = "", onVerify?: (release: () => void) => void) {
  const child = fork("node_modules/vite-node/vite-node.mjs", ["--script", "test/fixtures/research-sidecar.ts"], {
    silent: true, execArgv: [], env: { PATH: process.env.PATH, FRONTBOT_DATA_DIR: root, PAUSE: pause },
  });
  let stderr = "";
  child.stderr!.on("data", chunk => { stderr += chunk; });
  const closed = once(child, "close");
  const timer = setTimeout(() => child.kill("SIGKILL"), 12_000);
  try {
    child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", method: "research.run", id: 1, params }) + "\n");
    const lines = createInterface({ input: child.stdout! });
    const response = await Promise.race([
      once(child, "message").then(([stage]) => {
        if (!onVerify) return { stage };
        onVerify(() => child.send("continue"));
        return new Promise(() => {});
      }),
      once(lines, "line").then(([line]) => JSON.parse(line)),
      closed.then(() => { throw new Error("El sidecar se detuvo. " + stderr); }),
    ]);
    if (pause && !onVerify) {
      expect(response).toEqual({ stage: pause });
      child.kill("SIGKILL");
      expect((await closed)[1]).toBe("SIGKILL");
    } else {
      expect(response).toMatchObject({ jsonrpc: "2.0", id: 1 });
      return response;
    }
  } finally {
    clearTimeout(timer);
    child.kill("SIGKILL");
    await closed;
  }
}

async function checkpoints() {
  const store = await SqliteWorkflowRunStore.open(join(root, "research", "omega.sqlite"));
  try {
    const record = await store.get(input.run_id);
    expect(record?.workflowId).toBe("frontbot-research");
    return record!.run.checkpoints;
  } finally {
    store.close();
  }
}

function corrupt(latestOnly: boolean) {
  const db = new DatabaseSync(join(root, "research", "omega.sqlite"));
  try {
    const where = latestOnly ? " WHERE seq = (SELECT max(seq) FROM omega_workflow_run_checkpoints)" : "";
    expect(db.prepare("UPDATE omega_workflow_run_checkpoints SET payload_json = '{' " + where).run().changes).toBeGreaterThan(0);
  } finally {
    db.close();
  }
}

describe("recuperación de investigación entre procesos", { timeout: 30_000 }, () => {
  it("mata el sidecar durante verify y recupera un único borrador sin repetir research", async () => {
    await run(input, "verify");
    expect(calls()).toEqual(["research", "verify"]);
    const before = await checkpoints();
    expect(before).toMatchObject([{ phase: "after_superstep", completedNodeIds: ["research"], nextNodeIds: ["verify"] }]);
    const { result } = await run();
    expect(result).toMatchObject({
      run_id: input.run_id, stages: ["research", "verify", "draft"], status: "pending_review",
      body: "Abrió en 1995.", context: { sources: input.sources },
    });
    const after = await checkpoints();
    expect(after[0].id).toBe(before[0].id);
    expect(after.map(cp => cp.superstep)).toEqual([0, 1, 2, 2]);
    expect(after.at(-1)).toMatchObject({ phase: "finished", completedNodeIds: result.stages });
    expect((await run()).result).toEqual(result);
    expect(calls()).toEqual(["research", "verify", "verify", "draft"]);
    expect(await checkpoints()).toEqual(after);
  });

  it("solo un proceso continúa dos reanudaciones simultáneas del mismo trabajo", async () => {
    await run(input, "verify");
    const holders: Array<() => void> = [];
    let settled = false;
    // El vencedor mantiene verify abierto hasta recibir la respuesta del otro proceso.
    const race = () => run(input, "race", release => {
      if (settled) return release();
      holders.push(release);
      if (holders.length === 2) holders.forEach(resume => resume());
    }).then(response => {
      if (!settled && holders.length === 1) holders[0]();
      settled = true;
      return response;
    });
    const responses = await Promise.all([race(), race()]);
    expect(responses.map(r => r.error?.message ?? r.result.status).sort()).toEqual(["pending_review", "reliability_in_progress"]);
    expect(calls()).toEqual(["research", "verify", "verify", "draft"]);
    const dir = join(root, "research", "effects");
    const db = new DatabaseSync(join(dir, readdirSync(dir)[0]), { readOnly: true });
    try {
      expect(db.prepare("SELECT key FROM results WHERE key LIKE '%:draft'").all()).toEqual([{ key: "archive:draft" }]);
    } finally {
      db.close();
    }
  });

  it("conserva el desacuerdo entre fuentes y excluye lo contradicho e insuficiente", async () => {
    const { result } = await run({ ...input, sources: [...input.sources, {
      ...input.sources[0], url: "https://example.org/b", id: "b", text: "Abrió en 1996.",
    }] });
    expect(result.report.claims.map((c: { status: string }) => c.status)).toEqual(["contradictory", "unsupported", "supported"]);
    expect(result.report.claims.map((c: { verdict: string }) => c.verdict)).toEqual(["contradicted", "insufficient", "corroborated"]);
    expect(result.report.claims[0].evidence[1]).toMatchObject({ status: "contradictory", citation: { sourceId: "b", excerpt: "Abrió en 1996." } });
    expect(result.body).toBe("Es un archivo.");
  });

  it("descarta el checkpoint inválido y conserva el último estado válido", async () => {
    await run(input, "draft");
    corrupt(true);
    await run(input, "draft");
    corrupt(true);
    expect((await run()).result.body).toBe("Abrió en 1995.");
    expect(calls()).toEqual(["research", "verify", "draft", "draft", "draft"]);
  });

  it("sin ningún checkpoint válido, no ejecuta ni crea otro borrador", async () => {
    await run(input, "verify");
    corrupt(false);
    expect((await run()).error.message).toBe("research_checkpoint_invalid");
    expect(calls()).toEqual(["research", "verify"]);
  });

  it("recupera el checkpoint intacto aunque la cabecera de Omega pierda su estructura", async () => {
    await run(input, "verify");
    const [first] = await checkpoints();
    const db = new DatabaseSync(join(root, "research", "omega.sqlite"));
    try {
      db.prepare("UPDATE omega_workflow_runs SET payload_json = '{}' WHERE id = ?").run(input.run_id);
    } finally {
      db.close();
    }
    expect((await run()).result).toMatchObject({ status: "pending_review" });
    expect((await checkpoints())[0].id).toBe(first.id);
    expect(calls()).toEqual(["research", "verify", "verify", "draft"]);
  });
});
