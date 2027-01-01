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

describe("revisión de borradores en vivo", () => {
  const excerpts = ["The archive opened in 1995.", "It holds 300 maps.", "Entry is free on Sundays.", "The cafe closed in 2020."];
  const sources = [{ ...source, text: excerpts.join(" ") }];
  const context = {
    demo: false, sources,
    claims: excerpts.map((text, index) => ({
      id: `claim-${index + 1}`, assertion: { kind: "prose" as const, text }, citations: [{ sourceId: source.id, excerpt: text }],
    })),
  };
  const retry = { runId: "run", version: 2, attempt: 2, context, forbiddenPhrases: [] };
  const saved = (text: string) => ({ claim: text, excerpt: text, verdict: "supported" as const, quote: text });
  const supports = (_: string, data: string) =>
    Promise.resolve(JSON.stringify({ verdict: "supported", quote: JSON.parse(data).excerpt }));

  it("conserva los veredictos de las líneas sin cambios cuando no se autoriza el envío", async () => {
    const complete = vi.fn();
    const verdicts = excerpts.slice(0, 2).map(saved);
    const same = await retryReliability({ ...retry, body: excerpts.slice(0, 2).join("\n"), verdicts }, complete);
    expect(same.report.status).toBe("passed");
    const edited = await retryReliability({ ...retry, body: `${excerpts[0]}\nIt holds 900 maps.`, verdicts }, complete);
    expect(edited.report.status).toBe("needs_review");
    expect(edited.report.claims.map(claim => claim.status)).toEqual(["supported", "unverifiable"]);
    expect(complete).not.toHaveBeenCalled();
  });

  it("no acepta un veredicto guardado cuya cita no está en el fragmento", async () => {
    const verdicts = [{ ...saved(excerpts[0]), quote: "invented" }];
    expect((await retryReliability({ ...retry, body: excerpts[0], verdicts })).report.status).toBe("needs_review");
  });

  it("ignora los saltos de párrafo y los espacios al final de línea", async () => {
    const body = `${excerpts[0]} \n\n${excerpts[1]}\r\n`;
    const { report } = await retryReliability({ ...retry, body, authorizeSemantic: true }, supports);
    expect(report.status).toBe("passed");
    expect(report.claims).toHaveLength(2);
  });

  it("comprueba una frase editada primero con las citas de su afirmación original", async () => {
    const complete = vi.fn(supports);
    await retryReliability({ ...retry, body: "The cafe shut its doors in 2020.", authorizeSemantic: true }, complete);
    expect(JSON.parse(complete.mock.calls[0][1]).excerpt).toBe(excerpts[3]);
    expect(complete).toHaveBeenCalledTimes(3);
  });

  it("verifica varias afirmaciones a la vez sin superar el límite", async () => {
    let active = 0, peak = 0;
    const { report } = await retryReliability({ ...retry, body: [...excerpts, ...excerpts].join("\n"), authorizeSemantic: true }, async (system, data) => {
      peak = Math.max(peak, ++active);
      await new Promise(resolve => setTimeout(resolve, 5));
      active--;
      return supports(system, data);
    });
    expect(peak).toBe(4);
    expect(report.claims.map(claim => claim.text)).toEqual([...excerpts, ...excerpts]);
  });
});

describe("respuestas del modelo", () => {
  const proposals = (texts: string[]) => JSON.stringify(texts.map(text => ({ text, citations: [{ sourceId: source.id, excerpt: source.text }] })));
  const verdict = JSON.stringify({ verdict: "supported", quote: source.text });

  it("acepta el veredicto dentro de un bloque de código", async () => {
    const complete = vi.fn().mockResolvedValueOnce(proposals([source.text]))
      .mockResolvedValueOnce("```json\n" + verdict + "\n```").mockResolvedValueOnce('["claim-1"]');
    expect((await runReliability(input, complete)).report.status).toBe("passed");
  });

  it("repite una vez la consulta si el juez responde algo inválido", async () => {
    const complete = vi.fn().mockResolvedValueOnce(proposals([source.text]))
      .mockResolvedValueOnce("Yes, supported.").mockResolvedValueOnce(verdict).mockResolvedValueOnce('["claim-1"]');
    expect((await runReliability(input, complete)).body).toBe(source.text);
    const stubborn = vi.fn().mockResolvedValueOnce(proposals([source.text])).mockResolvedValue("Yes, supported.");
    expect((await runReliability(input, stubborn)).status).toBe("insufficient_evidence");
    expect(stubborn).toHaveBeenCalledTimes(3);
  });

  it("recorta afirmaciones completas hasta caber en la red elegida", async () => {
    const texts = ["a", "b", "c", "d"].map(letter => letter.repeat(700));
    const complete = vi.fn().mockResolvedValueOnce(proposals(texts));
    for (const _ of texts) complete.mockResolvedValueOnce(verdict);
    complete.mockResolvedValueOnce('["claim-3","claim-1","claim-2","claim-4"]');
    const result = await runReliability({ ...input, maxLength: 2200 }, complete);
    expect(result.body).toBe([texts[2], texts[0], texts[1]].join("\n"));
    expect(result.report.status).toBe("passed");
    expect(JSON.parse(complete.mock.calls.at(-1)![1]).maxCharacters).toBe(2200);
  });

  it("cuenta caracteres visibles, como la app, al recortar", async () => {
    const texts = ["👩‍👩‍👧 uno", "🗺️ dos"];
    const complete = vi.fn().mockResolvedValueOnce(proposals(texts)).mockResolvedValueOnce(verdict)
      .mockResolvedValueOnce(verdict).mockResolvedValueOnce('["claim-1","claim-2"]');
    expect((await runReliability({ ...input, maxLength: 11 }, complete)).body).toBe(texts.join("\n"));
  });
});
