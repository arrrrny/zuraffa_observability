`TelemetryHook` is the zero-instrumentation path to use-case-level tracing: register one hook and every `UseCase.call()` and `StreamUseCase.call()` in the process emits an OpenTelemetry span, with no `try`/`catch` and no `OtelTracer` call inside your business logic. This page covers what the hook records, how its whitelist/blacklist filter resolves conflicts, how the span is stashed across the three hook phases, and the four edge cases where the span is intentionally or accidentally left open. It assumes you have already exported something — if not, read [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting) first.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L1-L62)

## The Three-Phase Contract It Depends On

Zuraffa's core dispatches hooks at three points around `execute()`: `HookPhase.pre` before the use case body runs, then exactly one of `HookPhase.success` or `HookPhase.failure` after it settles. The context object handed to each phase is immutable, but its `metadata` map is a single mutable bag shared by reference across all three dispatches of one invocation — that is the only channel the hook has for carrying state forward. `TelemetryHook` declares all three phases and uses `metadata` to park the span handle under the key `_telemetry_span` in `pre`, then retrieve and end it in whichever terminal phase arrives.

```mermaid
flowchart TD
    A["UseCase.call(params)"] --> B["dispatch HookPhase.pre"]
    B --> C{"shouldTrigger(ctx, pre)?"}
    C -- "no" --> Z["no span created"]
    C -- "yes" --> D["_startSpan: OtelTracer.startSpan('usecase.&lt;Name&gt;')"]
    D --> E["ctx.metadata['_telemetry_span'] = span"]
    E --> F["await execute(params)"]
    Z --> F
    F -- "returns value" --> G["dispatch HookPhase.success"]
    F -- "throws AppFailure / error" --> H["dispatch HookPhase.failure"]
    F -- "CancelledException" --> X["NO terminal dispatch → span never ended"]
    G --> I{"span in metadata?"}
    H --> I
    I -- "yes" --> J["add usecase.phase + duration/error, endSpan"]
    I -- "no" --> K["return silently"]
```

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L84-L169), [usecase.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/domain/usecase.dart#L60-L190)

## Registering the Hook

The hook is inert until registered, and registration is a single line after the observability facade is initialized. `ZuraffaObservability.init()` is what makes the spans real: it swaps core's light `TraceObserver` seam for `OtelTracer.instance`, so the trace/span ids core stamps onto `HookContext` come from the live OTel context. `enableOtelReporting(...)` supplies the exporter that ships the finished spans; `Zuraffa.registerHook(...)` turns the hook on.

```dart
import 'package:zuraffa/zuraffa.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

Future<void> bootstrap() async {
  ZuraffaObservability.init();

  await ZuraffaObservability.enableOtelReporting(
    collectorEndpoint: Uri.parse('https://otel.example.com/v1/traces'),
    serviceName: 'my_app',
  );

  // From here on, every UseCase is traced automatically.
  Zuraffa.registerHook(TelemetryHook());
}
```

Two properties make this safe to drop into an existing app. First, the hook is **fire-and-forget**: it never sets `blocking`, so `UseCase.call` does not await it and a slow collector cannot slow your business logic. Second, it is **inert without an SDK**: `OtelTracer.startSpan` falls back to dartastic's no-op API tracer when the SDK is not initialized, so registering the hook before `enableOtelReporting` logs a warning rather than throwing.

Sources: [facade.dart](lib/src/facade.dart#L32-L76), [otel_tracer.dart](lib/src/otel_tracer.dart#L155-L195), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L50-L62)

## Filtering: onlyUseCases, excludeUseCases, and spanNamePrefix

Filtering happens in `shouldTrigger`, which the registry consults **per phase** before calling `execute`. Because the predicate depends only on `context.useCaseName` and not on the phase, a use case that is filtered out is filtered out for all three phases — the span is never started, so there is never an orphaned handle. The resolution order is fixed and asymmetric: `excludeUseCases` is checked first and returns `false` immediately, so a name present in both sets is **not** traced. Only when the blacklist does not match does a non-empty `onlyUseCases` act as a whitelist; an empty whitelist means "trace everything not excluded".

```mermaid
flowchart LR
    A["HookContext.useCaseName"] --> B{"in excludeUseCases?"}
    B -- "yes" --> N["skip — no span"]
    B -- "no" --> C{"onlyUseCases empty?"}
    C -- "yes" --> Y["trace"]
    C -- "no" --> D{"in onlyUseCases?"}
    D -- "yes" --> Y
    D -- "no" --> N
```

| Constructor parameter | Type | Default | Effect |
| --- | --- | --- | --- |
| `onlyUseCases` | `Set<String>` | `const {}` | Whitelist of `runtimeType.toString()` values. Empty means no whitelist. |
| `excludeUseCases` | `Set<String>` | `const {}` | Blacklist. Checked first; **wins** over `onlyUseCases`. |
| `spanNamePrefix` | `String` | `'usecase'` | Prefix of the emitted span name. |

The match is a plain string comparison against `HookContext.useCaseName`, which core populates as `'$runtimeType'`. That means the filter is **compile-time-unsafe**: renaming a use case class silently drops it from the whitelist or un-excludes it from the blacklist, with no analyzer support. If you need type-safe selection, filter narrowly and add a test that asserts the name is still present.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L32-L109), [usecase.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/domain/usecase.dart#L84-L97)

## What the Span Actually Contains

The span name is `'${spanNamePrefix}.${context.useCaseName}'` — `usecase.PlaceOrderUseCase` with defaults. Attributes are added incrementally: `pre` writes `usecase.name` and `usecase.phase=started`, and the terminal phase overwrites `usecase.phase` with `success` or `failure`.

| Attribute | Set in | Value |
| --- | --- | --- |
| `usecase.name` | `pre` | The use case runtime type string |
| `usecase.phase` | `pre`, then terminal | `started` → `success` \| `failure` |
| `usecase.duration_ms` | `success` only | `context.duration!.inMilliseconds`, when non-null |

On failure the hook calls `OtelTracer.endSpanWithError(span, failure, stackTrace)`, which sets `SpanStatusCode.Error` with the error string, records the exception and stack trace on the span, then ends it. Two details are worth stating precisely because the hook's own doc comment is looser than the code. `usecase.duration_ms` is written **only on the success path** — core does supply a `duration` on the failure context, but `_endSpanFailure` never reads it, so failure spans carry no duration attribute. And the success path calls plain `endSpan`, which ends the span without calling `setStatus`, so a successful use-case span keeps status `Unset` rather than `Ok`.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L169), [otel_tracer.dart](lib/src/otel_tracer.dart#L196-L215)

## Four Cases Where No Span Arrives

The hook's correctness is bounded by core's dispatch contract, and the boundaries are not all obvious. Because `TelemetryHook` never opts into `blocking` or `HookErrorPolicy.veto`, it cannot cause any of these — it can only fail to observe them.

| Case | What happens | Consequence |
| --- | --- | --- |
| Filtered by `shouldTrigger` | No phase fires | Intended: no span at all |
| `CancelledException` | Core converts it to `CancellationFailure` and dispatches **no** terminal phase | Span started in `pre` is never ended — it is dropped, not exported as an error |
| Blocking hook vetoes in `pre` | `call()` returns `Failure` without running `execute` and without later phases | Same leak; core documents this explicitly for resource-carrying hooks |
| OTel SDK not initialized | `startSpan` returns a no-op span | Harmless: nothing is recorded, nothing throws |

The leak in rows two and three is a bounded-lifetime problem rather than a correctness one — an unended span is eventually discarded with its processor — but it means **cancelled use cases are invisible in your traces**. If cancellation coverage matters, pair the hook with an explicit `OtelTracer.instance.trace(...)` around the cancellation-prone call, or watch for the missing `usecase.phase=success|failure` attribute in your backend queries.

Sources: [usecase.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/domain/usecase.dart#L108-L141), [stream_usecase.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/domain/stream_usecase.dart#L134-L137), [hook.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/hook.dart#L212-L268)

## Parenting: the Use-Case Span Is Not Ambient

`TelemetryHook` uses `OtelTracer.startSpan`, which deliberately **does not activate** the span — activation is zone-scoped and belongs to `trace` / `traceSync`. The practical effect is that the use-case span is created as a child of whatever span was ambient when `pre` fired, but it never becomes ambient itself. Spans created *inside* the use case body therefore attach to the enclosing context, not to `usecase.<Name>`, unless the body explicitly opens them under the use-case span. If you need a strict parent/child tree, either wrap the body in `OtelTracer.instance.trace(...)` or activate the stashed span yourself with `Context.current.withSpan(span).run(...)`.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L195), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L134)

## Verifying the Wire Format

The hook's emitted shape is pinned by a capture test that runs the real pipeline — hook → `OtelTracer` → dartastic SDK → `OtelAdapter` — and asserts the exact span name and attribute keys, so a future base swap cannot silently rename `usecase.duration_ms`. The surrounding group also covers the filter matrix, including the exclude-wins case, and asserts the hook does not throw when OTel is unconfigured.

Sources: [telemetry_hook_test.dart](test/telemetry_hook_test.dart#L167-L228), [telemetry_hook_test.dart](test/telemetry_hook_test.dart#L39-L97)

## Where to Go Next

The hook covers the use-case boundary; failures that escape it are a separate funnel — continue to [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture). For hand-rolled spans inside a use case body, see [Tracing Business Operations with OtelTracer](4-tracing-business-operations-with-oteltracer), and for the activation semantics behind the parenting caveat above, read [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation). The capture-and-assert technique used to test the hook is described in [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter), and the full attribute vocabulary in [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions).