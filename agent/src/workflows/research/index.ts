import { AgentWorkflowRunner, type AgentWorkflow } from "@future-agi/omega-core/workflow";
import { z } from "zod";
import { researchStages, type ResearchInput, type Stage, type StageModel } from "../../reliability/workflow.js";
import { ResearchStore } from "./store.js";

// Solo viajan referencias por el grafo. El contenido validado queda en SQLite, fuera de la traza de Omega.
const graph: AgentWorkflow = {
  id: "frontbot-research", name: "Frontbot Research", version: "1",
  entryNodeIds: ["research"], outputNodeId: "draft",
  nodes: [
    { id: "research", kind: "tool", config: { tool: "research" } },
    { id: "verify", kind: "tool", config: { tool: "verify", inputFrom: "nodes.research.content" } },
    { id: "draft", kind: "tool", config: { tool: "draft", inputFrom: "nodes.verify.content" } },
  ],
  edges: [
    { id: "research-verify", source: "research", target: "verify" },
    { id: "verify-draft", source: "verify", target: "draft" },
  ],
};

export async function runResearch(input: ResearchInput, model: StageModel, root?: string, signal?: AbortSignal) {
  if (!input.demo && !input.authorizeModel) throw new Error("reliability_not_authorized");
  const store = new ResearchStore(input.runId, input, root, signal);
  const stages = researchStages(input, model);
  let failure: unknown;
  let drafted = false;
  try {
    await store.open(root);
    const checkpoint = await store.latest(graph);
    const omega = new AgentWorkflowRunner({
      durability: "sync", onCheckpoint: (cp, at) => store.save(graph, cp, at.traceId),
      journal: false, // El registro idempotente es local al perfil, nunca el global de Omega.
    });
    function register(name: Stage, from: string, work: () => Promise<{ key: string }>) {
      omega.runtime.tools.register({
        name, description: name, inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
        async execute({ key }) {
          try {
            signal?.throwIfAborted();
            if (key !== from) throw new Error("research_checkpoint_invalid");
            return await work();
          } catch (error) {
            failure = error;
            throw new Error("research_stage_failed");
          }
        },
      });
    }
    register("research", input.runId, () => store.once("research", stages.research));
    register("verify", store.key("research"), () =>
      store.once("verify", () => stages.verify(store.read("research"), judge => store.remember(judge))));
    register("draft", store.key("verify"), () => store.once("draft", async () => {
      const result = await stages.draft(store.read("research"), store.read("verify"));
      drafted = true;
      return result;
    }));

    const request = { input: { key: input.runId }, signal };
    const run = checkpoint
      ? await omega.resume(graph, request, { checkpoint })
      : await omega.run(graph, request);
    if (run.status !== "succeeded") throw failure ?? new Error("reliability_execution_failed");
    const last = z.object({ ok: z.literal(true), content: z.object({ key: z.literal(store.key("draft")) }) });
    if (!last.safeParse(run.output).success) throw new Error("research_checkpoint_invalid");
    return { ...store.read("draft"), stages: run.steps.map(step => step.nodeId) };
  } finally {
    store.close();
    if (!drafted) await stages.finish(true);
  }
}
