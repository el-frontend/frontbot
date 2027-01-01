import { runCheck, type CheckResult, type LocalEvaluation, type SemanticJudge, type SemanticResult } from "./evaluation.js";

export type Assertion =
  | { kind: "prose"; text: string }
  | { kind: "field"; key: string; value: string };

export type Citation = { sourceId: string; excerpt: string };
export type Claim = {
  id: string;
  assertion: Assertion;
  citations: readonly Citation[];
  notBefore?: number;
};

type SourceReference = { id: string; url: string };
export type SourceSnapshot = SourceReference & (
  | { status: "unavailable" }
  | {
    status: "retrieved";
    capturedAt: number;
    text: string;
    // Estos campos provienen del extractor de confianza, no del agente.
    fields?: readonly { key: string; value: string; excerpt: string }[];
  }
);

export type ClaimStatus = "supported" | "contradictory" | "unsupported" | "unverifiable";

type EvidenceResult = {
  citation: Citation;
  sourceUrl?: string;
  status: ClaimStatus;
  reason: string;
  excerptCheck?: CheckResult;
  check?: CheckResult | SemanticResult;
};

export type ClaimResult = {
  id: string;
  text: string;
  status: ClaimStatus;
  reason: string;
  evidence: EvidenceResult[];
};

export function claimText(assertion: Assertion): string {
  return assertion.kind === "field" ? `${assertion.key}: ${assertion.value}` : assertion.text;
}

function validSourceURL(value: string): boolean {
  try {
    const url = new URL(value);
    return ["http:", "https:"].includes(url.protocol) && !url.username && !url.password;
  } catch {
    return false;
  }
}

async function verifyEvidence(
  claim: Claim,
  citation: Citation,
  sources: readonly SourceSnapshot[],
  evaluator: LocalEvaluation,
  judge?: SemanticJudge,
): Promise<EvidenceResult> {
  const matches = sources.filter((source) => source.id === citation.sourceId);
  const source = matches[0];
  const result = { citation, sourceUrl: source?.url };
  if (!source || matches.length !== 1) {
    return { ...result, status: "unverifiable", reason: source ? "source_ambiguous" : "source_missing" };
  }
  if (source.status !== "retrieved" || !validSourceURL(source.url) || !Number.isFinite(source.capturedAt) || !source.text.trim()) {
    return { ...result, status: "unverifiable", reason: "source_unavailable" };
  }
  if (claim.notBefore !== undefined && (!Number.isFinite(claim.notBefore) || source.capturedAt < claim.notBefore)) {
    return { ...result, status: "unverifiable", reason: "source_stale" };
  }
  if (!citation.excerpt.trim()) return { ...result, status: "unsupported", reason: "excerpt_missing" };
  const excerptCheck = runCheck(evaluator, { metric: "contains", response: source.text, keyword: citation.excerpt });
  const located = { ...result, excerptCheck };
  if (excerptCheck.status === "unavailable") {
    return { ...located, status: "unverifiable", reason: "local_evaluation_unavailable", check: excerptCheck };
  }
  if (excerptCheck.status !== "passed") {
    return { ...located, status: "unsupported", reason: "excerpt_missing", check: excerptCheck };
  }

  const assertion = claim.assertion;
  if (assertion.kind === "field") {
    const fields = source.fields?.filter((field) => field.key === assertion.key && field.excerpt === citation.excerpt) ?? [];
    if (!fields.length) return { ...located, status: "unsupported", reason: "field_missing" };
    const field = fields[0];
    if (fields.length !== 1 || !field.value.trim() || !assertion.value.trim() || !assertion.key.trim()) {
      return { ...located, status: "unverifiable", reason: "field_invalid" };
    }
    const check = runCheck(evaluator, { metric: "equals", response: assertion.value, expected: field.value });
    if (check.status === "unavailable") {
      return { ...located, status: "unverifiable", reason: "local_evaluation_unavailable", check };
    }
    return check.status === "passed"
      ? { ...located, status: "supported", reason: "field_matches", check }
      : { ...located, status: "contradictory", reason: "field_differs", check };
  }

  let check: SemanticResult = { mode: "unavailable", reason: "semantic_unavailable", durationMs: 0 };
  if (judge && assertion.text.trim()) {
    const start = performance.now();
    try {
      check = await judge({ claim: assertion.text, excerpt: citation.excerpt });
      if (check.mode === "semantic" && check.verdict !== "unsupported"
          && (!check.quote.trim() || !citation.excerpt.includes(check.quote))) {
        check = { mode: "unavailable", reason: "semantic_response_invalid", durationMs: performance.now() - start };
      }
    } catch {
      check = { mode: "unavailable", reason: "semantic_execution_failed", durationMs: performance.now() - start };
    }
  }
  return check.mode === "unavailable"
    ? { ...located, status: "unverifiable", reason: check.reason, check }
    : { ...located, status: check.verdict, reason: `semantic_${check.verdict}`, check };
}

export async function verifyClaim(
  claim: Claim, sources: readonly SourceSnapshot[], evaluator: LocalEvaluation, judge?: SemanticJudge,
): Promise<ClaimResult> {
  const evidence: EvidenceResult[] = [];
  for (const citation of claim.citations) {
    evidence.push(await verifyEvidence(claim, citation, sources, evaluator, judge));
  }
  const reason = evidence.find((item) => item.status === "contradictory")
    ?? evidence.find((item) => item.status === "unverifiable")
    ?? evidence.find((item) => item.status === "supported")
    ?? evidence[0];
  return { id: claim.id, text: claimText(claim.assertion), status: reason?.status ?? "unsupported", reason: reason?.reason ?? "no_citations", evidence };
}
