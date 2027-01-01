import { describe, expect, it, vi } from "vitest";
import { runReliability, retryReliability } from "../src/reliability/workflow.js";

const url = "https://example.com/facts.txt";
const source = { id: "public-1", url, status: "retrieved" as const, text: "The archive opened in 1995.", capturedAt: 100 };
const input = { runId: "run", version: 1, attempt: 1, topic: "Archive", sources: [source], forbiddenPhrases: [], authorizeModel: true, shareBrand: false, trace: true };

describe("native reliability workflow", () => {
  it("retains the erroneous candidate as evidence and composes the demo draft only from verified claims", async () => {
    const result = await runReliability({ ...input, demo: true });
    expect(result.body).toBe("IANA HTTP status 404: Not Found");
    expect(result.report.claims.map((claim) => claim.status)).toEqual(["contradictory", "supported"]);
    expect(result.report.status).toBe("passed");
    expect(result.trace.map((span) => span.name)).toContain("reliability.verify");
    expect(JSON.stringify(result.trace)).not.toContain("Not Found");
  });

  it("sends only supported claims to content, and omits the brand guide without consent", async () => {
    const complete = vi.fn()
      .mockResolvedValueOnce(JSON.stringify([
        { text: source.text, citations: [{ sourceId: source.id, excerpt: source.text }] },
        { text: "The archive opened in 1910.", citations: [{ sourceId: source.id, excerpt: source.text }] },
      ]))
      .mockResolvedValueOnce(JSON.stringify({ verdict: "supported", quote: source.text }))
      .mockResolvedValueOnce(JSON.stringify({ verdict: "contradictory", quote: source.text }))
      .mockResolvedValueOnce(JSON.stringify(["claim-1"]));
    const result = await runReliability({ ...input, brandGuide: "private guide" }, complete);
    expect(result.report.status).toBe("passed");
    expect(result.body).toBe(source.text);
    expect(complete.mock.calls[3][1]).toContain("claim-1");
    expect(complete.mock.calls[3][1]).not.toMatch(/private guide|1910/);
  });

  it("re-evaluates edited text using the saved evidence without regenerating a draft", async () => {
    const initial = await runReliability({ ...input, demo: true });
    const complete = vi.fn();
    const result = await retryReliability({
      runId: "run", version: 2, attempt: 2, context: initial.context, body: "IANA HTTP status 404: OK", forbiddenPhrases: [],
    }, complete);
    expect(result.report).toMatchObject({ draftVersion: 2, attempt: 2, status: "needs_review" });
    expect(result.report.claims.map((claim) => claim.status)).not.toEqual(["supported"]);
    expect(complete).not.toHaveBeenCalled();
  });

  it("does not call a configured provider without the run's explicit authorization", async () => {
    const complete = vi.fn();
    await expect(runReliability({ ...input, authorizeModel: false }, complete)).rejects.toThrow("reliability_not_authorized");
    expect(complete).not.toHaveBeenCalled();
  });

  it("exports the app's source retrieval as metadata on the same trace only when enabled", async () => {
    const startedAt = Date.now() - 10;
    const sources = [{ ...source, capture: { startedAt, finishedAt: startedAt + 5 } }];
    const model = () => vi.fn()
      .mockResolvedValueOnce(JSON.stringify([{ text: source.text, citations: [{ sourceId: source.id, excerpt: source.text }] }]))
      .mockResolvedValueOnce(JSON.stringify({ verdict: "supported", quote: source.text }))
      .mockResolvedValueOnce(JSON.stringify(["claim-1"]));
    const observed = await runReliability({ ...input, sources }, model());
    expect(observed.trace.find((span) => span.name === "reliability.source.download")).toMatchObject({ durationMs: 5, status: 1 });
    expect(new Set(observed.trace.map((span) => span.traceId)).size).toBe(1);
    expect(JSON.stringify(observed.trace)).not.toContain(url);
    expect((await runReliability({ ...input, sources, trace: false }, model())).trace).toEqual([]);
  });
});
