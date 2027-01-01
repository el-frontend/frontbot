import { createSdkMcpServer } from "@anthropic-ai/claude-agent-sdk";
import { expect, it, vi } from "vitest";
import { buildQueryOptions, toolContext, type RunParams } from "../src/runner.js";
import { codexCaps } from "../src/codex/launch.js";
import { allowedToolsFor, executeFrontbotTool, frontbotToolSpecs } from "../src/tools.js";

it("restringe las tres etapas a las capturas de Swift, incluso con opciones de chat", async () => {
  const params: RunParams = {
    run_id: "run", prompt: "p", model: "m", mode: "research", browser: true, folders: ["/tmp"],
    workdir: { path: "/tmp" } as never, skills: [{}] as never, trading: {} as never,
  };
  const context = toolContext(params);
  const app = vi.fn();
  expect(allowedToolsFor(context)).toEqual([]);
  expect(frontbotToolSpecs(context)).toEqual([]);
  for (const tool of ["posts_create_draft", "posts_approve", "posts_publish", "memory_remember", "files_write", "trade_propose"]) {
    await expect(executeFrontbotTool(tool, {}, app, context)).rejects.toThrow("no permitida");
  }
  expect(app).not.toHaveBeenCalled();
  const server = createSdkMcpServer({ name: "frontbot", version: "1", tools: [] });
  const options = buildQueryOptions(params, server, new AbortController(), "2026-12-15");
  expect(options).toMatchObject({ tools: [], allowedTools: [], persistSession: false, strictMcpConfig: true });
  expect(options.extraArgs).toBeUndefined();
  expect(options.mcpServers).toEqual({});
  expect(codexCaps(params)).toEqual({ shell: false, web: false, browser: false, skills: false });
});
