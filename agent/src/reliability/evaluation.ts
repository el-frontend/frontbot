export type LocalCheck =
  | { metric: "json_schema"; response: string; schema: Record<string, unknown> }
  | { metric: "contains"; response: string; keyword: string }
  | { metric: "equals"; response: string; expected: string }
  | { metric: "contains_none"; response: string; keywords: readonly string[] };

type CheckDetails = { metric: LocalCheck["metric"]; reason: string; durationMs: number };

export type CheckResult = CheckDetails & (
  | { mode: "local"; status: "passed" | "failed"; score: 0 | 1 }
  | { mode: "unavailable"; status: "unavailable" }
);

export interface LocalEvaluation {
  check(input: LocalCheck): CheckResult;
}

export function runCheck(evaluator: LocalEvaluation, input: LocalCheck): CheckResult {
  const start = performance.now();
  try {
    return evaluator.check(input);
  } catch {
    return {
      mode: "unavailable", status: "unavailable", metric: input.metric,
      reason: "evaluation_execution_failed", durationMs: performance.now() - start,
    };
  }
}

export type SemanticInput = { claim: string; excerpt: string };
export type SemanticVerdict = "supported" | "contradictory" | "unsupported";
export type SemanticResult =
  | { mode: "semantic"; verdict: "supported" | "contradictory"; quote: string; durationMs: number }
  | { mode: "semantic"; verdict: "unsupported"; durationMs: number }
  | { mode: "unavailable"; reason: string; durationMs: number };
export type SemanticJudge = (input: SemanticInput) => Promise<SemanticResult>;
