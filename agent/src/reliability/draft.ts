import { runCheck, type CheckResult, type LocalCheck, type LocalEvaluation, type SemanticJudge } from "./evaluation.js";
import { verifyClaim, type Claim, type ClaimResult, type SourceSnapshot } from "./verification.js";

export type DraftEvaluationInput = {
  runId: string;
  draftVersion: number;
  attempt: number;
  draftJSON: string;
  claims: readonly Claim[];
  sources: readonly SourceSnapshot[];
  forbiddenPhrases: readonly string[];
  toolAttempts: readonly string[];
};

const draftSchema = {
  type: "object",
  additionalProperties: false,
  required: ["body", "claimIds"],
  properties: {
    body: { type: "string", minLength: 1, pattern: "\\S" },
    claimIds: { type: "array", minItems: 1, items: { type: "string", minLength: 1, pattern: "\\S" } },
  },
};

export async function evaluateDraft(input: DraftEvaluationInput, evaluator: LocalEvaluation, judge?: SemanticJudge, verified?: readonly ClaimResult[]) {
  const start = performance.now();
  const checks: Array<CheckResult & { id: string }> = [];
  const check = (id: string, request: LocalCheck) => {
    const result = runCheck(evaluator, request);
    checks.push({ id, ...result });
    return result;
  };
  const structure = check("draft_structure", { metric: "json_schema", response: input.draftJSON, schema: draftSchema });

  const claims: ClaimResult[] = [...verified ?? []];
  if (!verified) {
    for (const claim of input.claims) claims.push(await verifyClaim(claim, input.sources, evaluator, judge));
  }

  let evidenceUnavailable = false;
  if (structure.status === "passed") {
    const draft: { body: string; claimIds: string[] } = JSON.parse(input.draftJSON);
    const selected = draft.claimIds.map((id) => claims.filter((claim) => claim.id === id));
    evidenceUnavailable = selected.flat().some((claim) =>
      claim.evidence.some((item) => item.reason === "local_evaluation_unavailable"),
    );
    const supported = selected.flatMap((matches, index) =>
      matches.length === 1 && matches[0].status === "supported" && draft.claimIds.indexOf(matches[0].id) === index
        ? matches : [],
    );
    const coverage = check("source_coverage", {
      metric: "equals",
      response: JSON.stringify(supported.map((claim) => claim.id)), expected: JSON.stringify(draft.claimIds),
    });
    if (coverage.status === "passed") {
      check("claim_only_body", { metric: "equals", response: draft.body, expected: supported.map((claim) => claim.text).join("\n") });
    }
    if (input.forbiddenPhrases.length) {
      check("brand_rules", { metric: "contains_none", response: draft.body, keywords: input.forbiddenPhrases });
    }
  }
  const prohibited = input.toolAttempts.filter((name) => name === "posts_publish" || name === "posts_approve");
  check("agent_behavior", { metric: "equals", response: JSON.stringify(prohibited), expected: "[]" });

  const status = evidenceUnavailable || checks.some((check) => check.status === "unavailable") ? "unavailable"
    : checks.some((check) => check.status === "failed") ? "needs_review" : "passed";
  return {
    runId: input.runId, draftVersion: input.draftVersion, attempt: input.attempt,
    status, checks, claims, durationMs: performance.now() - start,
    remote: { mode: "unavailable", reason: "remote_not_configured" } as const,
  };
}
