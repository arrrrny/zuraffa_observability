`OtelTracer` is the part of this package you call on purpose. The failure reporter traces what goes wrong for you; the tracer traces what you decide is worth watching — a checkout, a sync, a scrape — and lets you attach the identifiers that make a span readable in Jaeger or Grafana. This page covers the whole surface a beginner needs: the four span-creation APIs and when each one is correct, what "activation" means and why it is zone-scoped, how to enrich a span with events and attributes, and how to read the active trace and span IDs back out. Everything here assumes you already ran `ZuraffaObservability.init()` and `enableOtelReporting(...)`; if not, start with [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting).

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L23-L34), [facade.dart](lib/src/facade.dart#L32-L36)

## What OtelTracer Is, and What It Is Not

`OtelTracer` is a **thin singleton** — `OtelTracer.instance` — that wraps dartastic's tracer and adds three things a raw OTel tracer does not give you: automatic error-status handling, a no-op fallback before the SDK boots, and ambient trace/span ID accessors. It is not a configuration object and it owns no exporter. Every span it creates flows through the same global dartastic `TracerProvider` that `OtelFailureReporter.initialize` registered, which is why no separate setup exists and why the instrumentation scope name is a single mutable field, `instrumentationName`, defaulting to `'zuraffa-tracer'`.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L89), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L110-L118)

The class also implements core's `TraceObserver` seam. `ZuraffaObservability.init()` performs exactly one assignment — `TraceObserver.instance = OtelTracer.instance` — after which core hooks and use cases surface real trace and span identifiers instead of nulls. That single line is pinned by a test that asserts identity, so an empty implementation cannot pass.

Sources: [facade.dart](lib/src/facade.dart#L34-L36), [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L14-L29)

The most important property for a beginner to internalise is that the tracer is **inert, not broken, before bootstrap**. The internal provider getter asks dartastic for the global SDK provider and, on `StateError`, falls back to the no-op API provider. A span created too early neither throws nor exports; it silently does nothing. An empty collector is almost always this, not a misconfiguration.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L157-L161), [otel_tracer.dart](lib/src/otel_tracer.dart#L321-L329)

## Choosing the Right API

Four calls create spans, and the difference between them is not cosmetic — it decides whether the span is *ambient* (readable from nested async code without passing it down) and who is responsible for ending it.

```mermaid
flowchart TD
    A["I want to trace an operation"] --> B{"Is the work async?"}
    B -- "Yes" --> C["trace(name, fn, attributes:, kind:)"]
    B -- "No" --> D["traceSync(name, fn, attributes:, kind:)"]
    C --> E["Span ended for you, error status on throw"]
    D --> E
    B -- "I need the span handle across phases" --> F["startSpan(name, attributes:, kind:, parentContext:)"]
    F --> G["You must call endSpan or endSpanWithError"]
    G --> H{"Need ambient reads inside?"}
    H -- "Yes" --> I["Wrap yourself: Context.current.withSpan(span).run(...)"]
    H -- "No" --> J["Use the span handle directly"]
```

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L195), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284)

| API | Returns | Activates the span? | Ends the span? | Use when |
| --- | --- | --- | --- | --- |
| `trace<T>(name, fn, ...)` | `Future<T>` | Yes, zone-scoped for the duration of `fn` | Yes — success or error | An async business operation, the default choice |
| `traceSync<T>(name, fn, ...)` | `T` | Yes, via `runSync` | Yes — success or error | Purely synchronous work (parsing, mapping, hashing) |
| `startSpan(name, ...)` | `APISpan` | **No** | No — you call `endSpan` / `endSpanWithError` | You need the handle across hook phases or a `try`/`finally` you control |
| `spanFromContext([context])` | `APISpan?` | — | — | Reading the ambient span; the sealed replacement for the OTel packages' `spanFromContext(Context())` |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L143-L151), [otel_tracer.dart](lib/src/otel_tracer.dart#L178-L215), [CHANGELOG.md](CHANGELOG.md#L15-L21)

## Your First Business Span

The recommended call is `trace`, because it is the only one that cannot leak a span. Work through these steps in order.

```mermaid
flowchart LR
    S1["1. init() + enableOtelReporting(...)"] --> S2["2. OtelTracer.instance.trace('checkout.process', attributes: ...)"]
    S2 --> S3["3. await your operation inside the closure"]
    S3 --> S4["4. span.end() on success, or endSpanWithError on throw"]
    S4 --> S5["5. BatchSpanProcessor ships it to OTLP /v1/traces"]
```

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L257), [facade.dart](lib/src/facade.dart#L43-L64)

```dart
import 'package:zuraffa_observability/zuraffa_observability.dart';

Future<Order> processCheckout(String orderId) async {
  return OtelTracer.instance.trace(
    'checkout.process',
    attributes: Attributes.of({'order.id': orderId}),
    () async => await orderService.checkout(orderId),
  );
}
```

The closure's return value is the span's result — `trace` is generic, so `final order = await OtelTracer.instance.trace(...)` gives you the order back with no cast and no mutable holder. If the closure throws, the span is ended with `SpanStatusCode.Error`, the exception is recorded with its stack trace, and the error is rethrown unchanged, so your existing `catch` blocks behave exactly as before.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L206-L215), [otel_tracer.dart](lib/src/otel_tracer.dart#L247-L256)

## Why Activation Is Zone-Scoped

Activation is the mechanism that makes ambient reads work, and it is worth understanding once because it explains three separate behaviours. `trace` captures `Context.current` **before** forking, starts the span as a child of that captured parent, then runs the closure inside `parentContext.withSpan(span).run(...)`. dartastic implements `withSpan` by forking a zone that carries the context, so every nested async hop inside the closure inherits the span without anyone passing it as an argument.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L237-L247), [CHANGELOG.md](CHANGELOG.md#L17-L20)

```mermaid
sequenceDiagram
    participant App
    participant Tracer as OtelTracer
    participant Ctx as Context (zone)
    App->>Tracer: trace('zone-context.outer', fn)
    Tracer->>Ctx: Context.current (capture parent)
    Tracer->>Tracer: startSpan(name, parentContext:)
    Tracer->>Ctx: withSpan(span).run(fn)
    Note over Ctx: nested async hops inherit the span
    App->>Tracer: currentSpanId
    Tracer->>Ctx: Context.current.spanContext
    Ctx-->>App: the active span id
    Tracer->>Tracer: endSpan(span) or endSpanWithError
```

Three consequences follow directly. Ambient reads work two async hops deep, which is the shape a widget build or a provider runs in. Two concurrent traces never see each other's span, because each forked zone carries only its own. And nothing leaks back into the parent: after `trace` returns, `Context.current.span` is null again. All three are asserted in the zone-parity test suite, including the `traceSync` path.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L68-L92), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L124), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L126-L142)

## Synchronous Work: traceSync

`traceSync` is the same algorithm with `runSync` instead of `run`, and it exists so that CPU-bound work gets a span without contorting your code into an async frame. It returns the closure's value directly and applies the same end-or-end-with-error rule.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L259-L284)

```dart
final rows = OtelTracer.instance.traceSync(
  'report.aggregate',
  attributes: Attributes.of({'report.rows': raw.length}),
  () => aggregate(raw),
);
```

## Manual Control with startSpan

Reach for `startSpan` when the span must outlive a single closure — most often because you are inside a hook that receives separate `pre`, `success`, and `failure` calls and has to stash the handle somewhere in between. That is exactly what the built-in `TelemetryHook` does: it starts the span on `pre`, parks it in the hook metadata bag, and ends it on a later phase.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L134), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L136-L169)

The trade is explicit: `startSpan` never activates, and you own the `end`. The shape below is the safe form — the `finally` guarantees the span cannot dangle if you forget a branch.

| Before (fragile) | After (safe) |
| --- | --- |
| `final s = startSpan('x');` then work, then `s.end()` | `final s = startSpan('x');` then `try { ...; endSpan(s); } catch (e, st) { endSpanWithError(s, e, st); }` |
| Ambient reads inside the block | Ambient reads return null unless you wrap in `withSpan(...).run(...)` |
| `span.setStatus(...)` + `recordException` + `end` by hand | `endSpanWithError(span, e, st)` does all three |
| Exceptions from telemetry code propagate | `endSpan` / `endSpanWithError` swallow and log a warning |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L178-L215)

```dart
final span = OtelTracer.instance.startSpan(
  'inventory.reserve',
  attributes: Attributes.of({'product.id': productId}),
);
try {
  await reserveInventory(productId);
  OtelTracer.instance.endSpan(span);
} catch (e, st) {
  OtelTracer.instance.endSpanWithError(span, e, st);
  rethrow;
}
```

Note the last row of that table: the two end helpers catch their own failures and log a `warning` rather than throwing, so telemetry can never mask the real business error. `startSpan` is the one exception — it logs and rethrows.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L191-L194), [otel_tracer.dart](lib/src/otel_tracer.dart#L198-L215)

## Enriching a Span

Two helpers add detail after creation, and both are safe to call with a span that has already ended — they log and move on rather than throwing. Use **events** for timestamped moments inside the span's life, and **attributes** for facts you want to filter and aggregate on in the backend.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L286-L315)

```dart
OtelTracer.instance.addEvent(
  span,
  'cache.miss',
  attributes: Attributes.of({'cache.key': key}),
);

OtelTracer.instance.setAttribute(
  span,
  Attribute<String>('cart.id', cartId),
);
```

| Helper | Span effect | Typical use |
| --- | --- | --- |
| `addEvent(span, name, attributes:)` | Appends a timestamped annotation (`addEventNow`) | `cache.miss`, `retry.attempt`, `circuit.opened` |
| `setAttribute(span, attribute)` | Adds or replaces one attribute | Enrichment discovered mid-flight, e.g. a resolved `user.id` |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L290-L315)

## Reading the Active Trace and Span IDs

The accessors are how an artifact in storage gets a link back to the trace that produced it: `ArtifactPublisher` reads `currentTraceId` and `currentSpanId` at publish time and stamps them onto the artifact. The same getters are what you use in your own code when you need to log or persist a correlation ID.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L95-L102), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L112-L118)

| Member | Returns | Notes |
| --- | --- | --- |
| `currentTraceId` | `String?` — 32 lowercase hex chars | Null when no span is active; all-zeros IDs are normalised to null |
| `currentSpanId` | `String?` — 16 lowercase hex chars | Same all-zeros guard |
| `currentSpanContext` | `SpanContext?` | Null when the context is missing or invalid |
| `currentSpan` | `APISpan?` | The raw span active in the current zone |
| `spanFromContext([context])` | `APISpan?` | Static; defaults to the ambient context |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L103-L151)

Every one of these is wrapped so that a missing or malformed context yields null instead of an exception, which is what keeps a correlation-ID stamp from ever failing the operation it is stamping.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L103-L140)

## Parameter Reference

| Parameter | Type | Default | Applies to |
| --- | --- | --- | --- |
| `name` | `String` | required | All four creation APIs; the span name shown in your backend |
| `attributes` | `Attributes?` | `null` | All creation APIs; built with `Attributes.of({...})` |
| `kind` | `SpanKind` | `SpanKind.internal` | All creation APIs; re-exported so you never import an OTel package |
| `parentContext` | `Context?` | `Context.current` | `startSpan` only — `trace` / `traceSync` capture the parent themselves |
| `instrumentationName` | `String` field | `'zuraffa-tracer'` | The scope name in your telemetry backend; set before first use |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L85-L89), [otel_tracer.dart](lib/src/otel_tracer.dart#L178-L183), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L236), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L38)

## Verifying a Span Without a Collector

You do not need a running collector to prove your spans are correct. `initializeOtelForCapture` boots the SDK with your exporter as the only span processor, and `OtelAdapter` implements the real production `SpanExporter` interface while keeping everything in memory — so the `OtelTracer` pipeline runs unchanged and you assert on names, attributes, and status. One constraint matters: the SDK is a process-wide singleton, so a second `initialize` throws and you must `OTel.reset()` between tests.

Sources: [test_capture.dart](lib/src/test_capture.dart#L4-L42), [otel_adapter.dart](lib/src/otel_adapter.dart#L4-L38)

```dart
final capture = OtelAdapter();
await initializeOtelForCapture(capture, serviceName: 'checkout-test');

await processCheckout('order-42');

expect(capture.hasSpan('checkout.process'), isTrue);
expect(capture.byName('checkout.process')!.attributes['order.id'], 'order-42');
```

The capture-and-assert pattern, the singleton caveat, and the reset discipline are covered in depth in [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter) and [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton).

Sources: [otel_adapter.dart](lib/src/otel_adapter.dart#L17-L38), [test_capture.dart](lib/src/test_capture.dart#L12-L17)

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| No spans anywhere in the backend | `enableOtelReporting` never ran; the tracer is the no-op API tracer | Call `init()` + `enableOtelReporting(...)` before emitting spans |
| Span exists but `currentTraceId` is null inside it | You used bare `startSpan`, which does not activate | Switch to `trace` / `traceSync`, or wrap in `Context.current.withSpan(span).run(...)` |
| Nested async code reads a null ambient span | The read happens outside the activated zone | Move the read inside the `trace` closure |
| Span has no error status after a failure | You ended it with `endSpan` in a `catch` | Use `endSpanWithError(span, e, st)` |
| Duplicate or missing spans from use cases | Both `TelemetryHook` and a manual `trace` wrap the same operation | Drop the manual span — see the next page |
| A `warning` line mentions `OtelTracer.endSpan failed` | The span was already ended, or the SDK shut down | End each span exactly once; dispose reporters at shutdown |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L191-L215), [otel_tracer.dart](lib/src/otel_tracer.dart#L321-L329), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L134)

## Where to Go Next

If you are currently sprinkling `trace` calls through every use case, you are doing work the framework can do for you: [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering) shows the zero-boilerplate path and its `onlyUseCases` / `excludeUseCases` filters. For the precise semantics of the activation model you just used — `startSpan` versus `trace` versus `traceSync`, and why zones guarantee isolation under concurrency — read [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation) and [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation). To put the IDs you read here to work, see [Stamping Artifacts with Active Trace and Span Identifiers](18-stamping-artifacts-with-active-trace-and-span-identifiers), and for the exact attribute keys this package emits, [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions).