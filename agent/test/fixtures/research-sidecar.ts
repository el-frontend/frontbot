import { once } from "node:events";
import { appendFileSync } from "node:fs";
import { join } from "node:path";
import { startServer } from "../../src/main.js";
import { RpcPeer } from "../../src/rpc.js";
import type { Runner } from "../../src/runner.js";
import { frontbotToolSpecs } from "../../src/tools.js";

const runner: Runner = {
  async run(params, _emit, _signal, context) {
    if (params.provider !== "codex" || params.codex_runtime !== "session" || params.mode !== "research"
        || !context?.frontbot || frontbotToolSpecs(context.frontbot.context).length) throw new Error("unexpected capabilities");
    const stage = params.run_id.split(":")[1];
    appendFileSync(join(process.env.FRONTBOT_DATA_DIR!, "calls"), stage + "\n");
    if (stage === "verify" && process.env.PAUSE === "race") {
      process.send!("verify");
      await once(process, "message");
    }
    if (stage === process.env.PAUSE) {
      process.send!(stage);
      await new Promise(() => {});
    }
    const data = JSON.parse(params.prompt.split("\n").at(-1)!);
    let output: unknown;
    if (stage === "research") {
      const citations = data.sources.map(({ id, text }: { id: string; text: string }) => ({ sourceId: id, excerpt: text }));
      output = [{ text: "Abrió en 1995.", citations }];
      if (data.sources.length > 1) output = [
        { text: "Abrió en 1995.", citations },
        { text: "Hay visitas.", citations: [{ sourceId: "a", excerpt: "Cita inventada." }] },
        { text: "Es un archivo.", citations: [citations[0]] },
      ];
    } else if (stage === "verify") {
      output = { verdict: data.excerpt.includes("1996") ? "contradictory" : "supported", quote: data.excerpt };
    } else if (stage === "draft") {
      output = data.claims.map(({ id }: { id: string }) => id);
    }
    return { run_id: params.run_id, ok: true, summary: JSON.stringify(output), input_tokens: 0, output_tokens: 0, cost_usd: null };
  },
};

startServer(new RpcPeer(process.stdin, process.stdout), runner);
