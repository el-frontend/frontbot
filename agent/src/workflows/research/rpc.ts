import { homedir } from "node:os";
import { join } from "node:path";
import { z } from "zod";
import { researchRequest, type StageModel } from "../../reliability/workflow.js";
import type { RpcPeer } from "../../rpc.js";
import { toolContext, type Runner, type RunParams } from "../../runner.js";
import { assertNoCredentials } from "./privacy.js";
import { executeFrontbotTool } from "../../tools.js";

const request = researchRequest.omit({ runId: true }).extend({
  run_id: z.string().regex(/^[a-zA-Z0-9_-]{1,100}$/),
  version: z.literal(1).default(1), attempt: z.literal(1).default(1),
  provider: z.enum(["claude", "codex"]).default("claude"),
  codex_runtime: z.enum(["session", "api"]).optional(),
  model: z.string().trim().min(1).max(128).optional(),
}).refine(input => input.provider === "codex" ? input.model && input.codex_runtime : !input.codex_runtime);

const errors = new Set([
  "reliability_model_unavailable", "reliability_source_unavailable", "reliability_response_invalid",
  "reliability_not_authorized", "reliability_in_progress", "research_checkpoint_invalid", "research_run_conflict",
]);

function validSource(value: string) {
  try {
    const url = new URL(value);
    return url.protocol === "https:" && !url.username && !url.password && !url.search && !url.hash;
  } catch {
    return false;
  }
}

function completion(runner: Runner, input: z.infer<typeof request>, signal: AbortSignal): StageModel {
  return stage => async (instruction, data) => {
    signal.throwIfAborted();
    if (input.provider === "claude" && !process.env.ANTHROPIC_API_KEY?.trim()) throw new Error("reliability_model_unavailable");
    const params: RunParams = {
      run_id: `${input.run_id}:${stage}`, mode: "research", provider: input.provider,
      codex_runtime: input.codex_runtime, model: input.model ?? "claude-sonnet-5-5", prompt: instruction + "\n" + data,
    };
    const context = toolContext(params);
    const call = async () => { throw new Error("research_tool_denied"); };
    const result = await runner.run(params, () => {}, signal, {
      frontbot: { context, call, execute: (name, args) => executeFrontbotTool(name, args, call, context) },
    });
    signal.throwIfAborted();
    if (!result.ok || result.run_id !== params.run_id) throw new Error("reliability_execution_failed");
    return result.summary;
  };
}

export function registerResearch(peer: RpcPeer, runner: Runner, active: Map<string, AbortController>) {
  const root = process.env.FRONTBOT_DATA_DIR || join(homedir(), "Library", "Application Support", "Frontbot");
  async function run(payload: unknown) {
    const parsed = request.safeParse(payload);
    if (!parsed.success || !parsed.data.sources.every(source => validSource(source.url))) {
      throw new Error("reliability_response_invalid");
    }
    assertNoCredentials(parsed.data);
    const { run_id, ...input } = parsed.data;
    if (active.has(run_id)) throw new Error("reliability_in_progress");
    const controller = new AbortController();
    active.set(run_id, controller);
    try {
      // Carga Omega solo para investigaciones, sin penalizar el arranque del chat.
      const { runResearch } = await import("./index.js");
      const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(175_000)]);
      return await runResearch({ ...input, runId: run_id }, completion(runner, parsed.data, signal), root, signal);
    } catch (error) {
      throw new Error(error instanceof Error && errors.has(error.message) ? error.message : "reliability_execution_failed");
    } finally {
      active.delete(run_id);
    }
  }
  peer.onRequest("research.run", run);
  peer.onRequest("reliability.run", async payload => {
    const parsed = researchRequest.safeParse(payload);
    if (!parsed.success) throw new Error("reliability_response_invalid");
    const { runId, ...input } = parsed.data;
    return run({ ...input, run_id: runId });
  });
}
