import Anthropic from "@anthropic-ai/sdk";
import type { RpcPeer } from "../rpc.js";
import { assertNoCredentials } from "../workflows/research/privacy.js";
import { retryRequest, retryReliability, type Complete } from "./workflow.js";

const errors = new Set([
  "reliability_model_unavailable", "reliability_source_unavailable", "reliability_response_invalid", "reliability_not_authorized",
]);

export function registerReliability(peer: RpcPeer, apiKey?: string) {
  const client = apiKey?.trim() ? new Anthropic({ apiKey, timeout: 15_000, maxRetries: 0 }) : undefined;
  const complete: Complete | undefined = client && (async (system, data) => {
    const result = await client.messages.create({
      system, messages: [{ role: "user", content: data }], model: "claude-sonnet-5-5", max_tokens: 1600,
    });
    return result.content.map((block) => block.type === "text" ? block.text : "").join("");
  });

  const active = new Set<string>();
  async function guarded<T>(id: string, operation: () => Promise<T>): Promise<T> {
    if (active.has(id)) throw new Error("reliability_in_progress");
    active.add(id);
    try {
      return await operation();
    } catch (error) {
      throw new Error(error instanceof Error && errors.has(error.message) ? error.message : "reliability_execution_failed");
    } finally {
      active.delete(id);
    }
  }

  peer.onRequest("reliability.retry", async (payload: unknown) => {
    const parsed = retryRequest.safeParse(payload);
    if (!parsed.success) throw new Error("reliability_response_invalid");
    assertNoCredentials(parsed.data);
    return guarded(parsed.data.runId, () => retryReliability(parsed.data, complete));
  });
}
