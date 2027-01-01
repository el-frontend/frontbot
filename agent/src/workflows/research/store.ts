import { createHash } from "node:crypto";
import { closeSync, constants, mkdirSync, openSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { SqliteWorkflowRunStore, type AgentWorkflow, type AgentWorkflowCheckpoint } from "@future-agi/omega-core";
import { applyCheckpointAppendToRecord, isWorkflowRunRecord, type WorkflowRunRecord } from "@future-agi/omega-core/workflow-runs";
import { z } from "zod";
import type { SemanticJudge } from "../../reliability/evaluation.js";
import { assertNoCredentials } from "./privacy.js";
import type { Stage, researchStages } from "../../reliability/workflow.js";

type Results = { [K in Stage]: Awaited<ReturnType<ReturnType<typeof researchStages>[K]>> };
const hash = (text: string) => createHash("sha256").update(text).digest("hex");
const invalid = () => new Error("research_checkpoint_invalid");
const ids = z.array(z.string());
const checkpointSchema = z.looseObject({
  id: z.string(), phase: z.enum(["after_superstep", "finished"]), superstep: z.int().nonnegative(),
  createdAt: z.string(), graphFingerprint: z.string().min(1),
  completedNodeIds: ids, scheduledNodeIds: ids, nextNodeIds: ids, matchedEdgeIds: ids,
  state: z.looseObject({ input: z.object({ key: z.string() }), nodes: z.record(z.string(), z.unknown()), steps: z.array(z.unknown()) }),
});

function databasePath(dir: string, name: string) {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const file = join(dir, name + ".sqlite");
  closeSync(openSync(file, constants.O_CREAT | constants.O_RDWR | constants.O_NOFOLLOW, 0o600));
  return file;
}

// Un archivo por run permite excluir a otro proceso sin bloquear investigaciones distintas.
// SQLite libera el bloqueo incluso con SIGKILL. Cada INSERT se confirma antes de continuar.
export class ResearchStore {
  private readonly db: DatabaseSync;
  private readonly fingerprint: string;
  private runs?: SqliteWorkflowRunStore;
  private startedAt?: string;

  async open(root?: string) {
    this.runs = await SqliteWorkflowRunStore.open(root ? databasePath(join(root, "research"), "omega") : ":memory:");
  }

  constructor(readonly id: string, request: unknown, root?: string, private readonly signal?: AbortSignal) {
    this.fingerprint = hash(JSON.stringify(["frontbot-research-v1", request]));
    this.db = new DatabaseSync(root ? databasePath(join(root, "research", "effects"), hash(id)) : ":memory:");
    try {
      // Adquirir antes de retener: dos lectores que conservan su bloqueo no pueden ascender a escritor.
      this.db.exec(`
        PRAGMA busy_timeout = 100;
        BEGIN EXCLUSIVE;
        PRAGMA locking_mode = EXCLUSIVE;
        CREATE TABLE IF NOT EXISTS identity (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS results (key TEXT PRIMARY KEY, payload TEXT NOT NULL, checksum TEXT NOT NULL);
        COMMIT;
      `);
      const row = this.db.prepare("SELECT * FROM identity").get();
      if (!row) this.db.prepare("INSERT INTO identity VALUES (?, ?)").run(id, this.fingerprint);
      else if (row.id !== id || row.fingerprint !== this.fingerprint) throw new Error("research_run_conflict");
    } catch (error) {
      this.close();
      const sqliteCode = (error as { errcode?: number }).errcode ?? 0;
      if ((sqliteCode & 255) === 5) throw new Error("reliability_in_progress"); // SQLITE_BUSY
      throw error;
    }
  }

  private checksum(key: string, payload: string) {
    return hash(JSON.stringify([this.fingerprint, key, payload]));
  }

  async save(workflow: AgentWorkflow, checkpoint: AgentWorkflowCheckpoint, traceId: string) {
    if (checkpoint.phase !== "after_superstep" && checkpoint.phase !== "finished") return;
    const sealed = { ...checkpoint, checksum: this.checksum("omega", JSON.stringify(checkpoint)) };
    this.startedAt ??= checkpoint.createdAt;
    await this.runs!.appendCheckpoint({
      workflow, workflowId: workflow.id, runId: this.id, traceId, input: { input: { key: this.id } },
      startedAt: this.startedAt, endedAt: checkpoint.createdAt, supersteps: checkpoint.superstep + 1,
      status: checkpoint.phase === "finished" ? "succeeded" : "waiting", checkpoint: sealed,
    });
  }

  private valid(candidate: unknown): candidate is AgentWorkflowCheckpoint {
    const parsed = checkpointSchema.safeParse(candidate);
    if (!parsed.success || parsed.data.state.input.key !== this.id) return false;
    const { checksum, ...checkpoint } = candidate as AgentWorkflowCheckpoint & { checksum: string };
    return this.checksum("omega", JSON.stringify(checkpoint)) === checksum;
  }

  async latest(workflow: AgentWorkflow): Promise<AgentWorkflowCheckpoint | undefined> {
    let record: WorkflowRunRecord | undefined;
    try {
      record = await this.runs!.get(this.id);
    } catch (error) {
      const malformedHeader = error instanceof Error && error.message === "SQLite workflow run payload is invalid.";
      if (!(malformedHeader || error instanceof SyntaxError || error instanceof TypeError)) throw error;
      record = await this.recover(workflow);
    }
    if (!record) return;
    this.startedAt = record.startedAt;
    const last = record.run.checkpoints.findLast(cp => this.valid(cp));
    if (record.workflowId !== workflow.id || !last) throw invalid();
    return last;
  }

  // En Omega 1.17.6, get() intenta decodificar todas las filas. Si una está dañada,
  // leemos las intactas y dejamos que el SDK reconstruya y guarde el registro.
  private async recover(workflow: AgentWorkflow) {
    const path = this.runs!.databasePath;
    if (!path) throw invalid();
    const db = new DatabaseSync(path, { readOnly: true });
    let record: WorkflowRunRecord | undefined;
    try {
      // Después de un save(), los checkpoints anteriores viven en la cabecera.
      const base = db.prepare("SELECT payload_json FROM omega_workflow_runs WHERE id = ? AND json_valid(payload_json)").get(this.id);
      if (base) {
        const header = JSON.parse(String(base.payload_json));
        if (isWorkflowRunRecord(header) && header.id === this.id && header.workflowId === workflow.id) {
          const checkpoints = header.run.checkpoints.filter(cp => this.valid(cp));
          if (checkpoints.length) record = { ...header, run: { ...header.run, checkpoints } };
        }
      }
      const rows = db.prepare("SELECT payload_json FROM omega_workflow_run_checkpoints WHERE run_id = ? AND json_valid(payload_json) ORDER BY seq");
      for (const { payload_json } of rows.iterate(this.id)) {
        const row = JSON.parse(String(payload_json));
        if (row?.runId !== this.id || row.workflowId !== workflow.id || !this.valid(row.checkpoint)) continue;
        record = applyCheckpointAppendToRecord(record, { ...row, workflow, input: { input: { key: this.id } } });
      }
    } finally {
      db.close();
    }
    if (!record) throw invalid();
    return this.runs!.save(record);
  }

  key(stage: Stage) { return `${this.id}:${stage}`; }

  private lookup<T>(key: string): T | undefined {
    const row = this.db.prepare("SELECT * FROM results WHERE key = ?").get(key);
    if (!row) return;
    if (typeof row.payload !== "string" || row.checksum !== this.checksum(key, row.payload)) throw invalid();
    return JSON.parse(row.payload);
  }

  private insert(key: string, value: unknown) {
    this.signal?.throwIfAborted();
    assertNoCredentials(value);
    const payload = JSON.stringify(value);
    this.db.prepare("INSERT INTO results VALUES (?, ?, ?)").run(key, payload, this.checksum(key, payload));
  }

  read<K extends Stage>(stage: K): Results[K] {
    const result = this.lookup<Results[K]>(this.key(stage));
    if (!result) throw invalid();
    return result;
  }

  // Cada par afirmación/fragmento es una consulta independiente al proveedor.
  // Las verificaciones simultáneas del mismo par comparten la consulta en curso.
  remember(judge: SemanticJudge): SemanticJudge {
    const pending = new Map<string, ReturnType<SemanticJudge>>();
    return input => {
      const key = this.key("verify") + ":" + hash(JSON.stringify(input));
      const ask = async () => {
        const saved = this.lookup<Awaited<ReturnType<SemanticJudge>>>(key);
        if (saved) return saved;
        const result = await judge(input);
        if (result.mode === "semantic") this.insert(key, result);
        return result;
      };
      const current = pending.get(key) ?? ask();
      pending.set(key, current);
      return current;
    };
  }

  // Si el proceso muere entre el resultado y el checkpoint de Omega, el nodo reutiliza su resultado.
  async once<K extends Stage>(stage: K, execute: () => Promise<Results[K]>) {
    const key = this.key(stage);
    if (this.lookup(key) === undefined) this.insert(key, await execute());
    return { key };
  }

  close() {
    try { this.runs?.close(); } finally { this.db.close(); }
  }
}
