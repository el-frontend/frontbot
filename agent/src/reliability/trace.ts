import { ROOT_CONTEXT, SpanStatusCode, trace } from "@opentelemetry/api";
import { InMemorySpanExporter, SimpleSpanProcessor, TracerProvider } from "@opentelemetry/sdk-trace";

export function reliabilityTrace(enabled: boolean, captures: readonly { startedAt: number; finishedAt: number; ok: boolean }[] = []) {
  const exporter = enabled ? new InMemorySpanExporter() : undefined;
  const provider = exporter ? new TracerProvider({ spanProcessors: [new SimpleSpanProcessor({ exporter })] }) : undefined;
  const tracer = provider?.getTracer("frontbot.reliability");
  const valid = captures.filter((capture) => capture.finishedAt >= capture.startedAt);
  const root = tracer?.startSpan("reliability.run", { startTime: Math.min(Date.now(), ...valid.map((capture) => capture.startedAt)) }, ROOT_CONTEXT);
  const parent = root ? trace.setSpan(ROOT_CONTEXT, root) : ROOT_CONTEXT;
  for (const capture of valid) {
    const span = tracer?.startSpan("reliability.source.download", { startTime: capture.startedAt }, parent);
    span?.setStatus({ code: capture.ok ? SpanStatusCode.OK : SpanStatusCode.ERROR });
    span?.end(capture.finishedAt);
  }
  return {
    async stage<T>(name: string, work: () => T | Promise<T>): Promise<T> {
      const span = tracer?.startSpan(name, {}, parent);
      try {
        const result = await work();
        span?.setStatus({ code: SpanStatusCode.OK });
        return result;
      } catch (error) {
        span?.setStatus({ code: SpanStatusCode.ERROR });
        throw error;
      } finally {
        span?.end();
      }
    },
    async finish(failed = false) {
      root?.setStatus({ code: failed ? SpanStatusCode.ERROR : SpanStatusCode.OK });
      root?.end();
      try {
        await provider?.forceFlush();
      } catch {
        await provider?.shutdown().catch(() => undefined);
        return [];
      }
      const spans = exporter?.getFinishedSpans().map((span) => ({
        name: span.name,
        traceId: span.spanContext().traceId, spanId: span.spanContext().spanId,
        parentSpanId: span.parentSpanContext?.spanId, durationMs: span.duration[0] * 1000 + span.duration[1] / 1e6,
        status: span.status.code,
      })) ?? [];
      await provider?.shutdown().catch(() => undefined);
      return spans;
    },
  };
}
