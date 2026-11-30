This page is a guided, copy‑pasteable path for a developer who has never used `zuraffa_observability`. In five short steps you will add the package, wire the capability into a running Zuraffa app, emit a real OpenTelemetry span, and — if you do not yet have a collector — verify the same span in memory. The scope stops at "one span, exported and confirmed"; deeper mechanics live in the [Deep Dive](12-why-this-package-exists-seam-ownership-in-core-versus-companion) pages.

`zuraffa_observability` is the **optional companion** that carries the heavyweight OpenTelemetry stack so core‑only consumers stay lean. You add it only when you want tracing, failure reporting, or log export. The package is **pure Dart** — the Flutter capture half lives in a sibling package — and it exposes a **sealed facade**, meaning you import this one package and never an OTel package directly.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L1-L18), [README.md](README.md#L14-L40)

## What You Need Before You Start

The quick start assumes a Dart (or Flutter) project that already depends on Zuraffa core. The companion pins a specific core version and SDK floor, so confirm the three prerequisites below before adding anything.

| Prerequisite | Requirement | Where it is declared |
|---|---|---|
| Dart SDK | `^3.11.0` | `environment.sdk` in `pubspec.yaml` |
| Zuraffa core | `^7.6.1` | `dependencies.zuraffa` in `pubspec.yaml` |
| A running app | Any `main()` that boots Zuraffa | your project |

If you are contributing to this repository itself (rather than consuming it), you additionally need a sibling core checkout at `../zuraffa`; that developer workflow is covered separately in [Sibling Core Checkout and Dependency Override Resolution](8-sibling-core-checkout-and-dependency-override-resolution) and is **not** required to consume the package.

Sources: [pubspec.yaml](pubspec.yaml#L8-L14), [README.md](README.md#L164-L181)

## Step 1 — Add the Dependency

Add the package to your project with the standard Dart command. This pulls in `dartastic_opentelemetry`, `logging`, and `zuraffa` transitively.

```bash
dart pub add zuraffa_observability
```

That is the entire install surface for a consumer — there is no plugin step, no code generation, and no Flutter dependency to add. The one‑liner above is the same command the package's own README documents.

Sources: [README.md](README.md#L51-L57)

## Step 2 — Import the Sealed Facade

Every symbol you need is re‑exported from a single library. Import it once and treat it as the only observability import in your app.

```dart
import 'package:zuraffa_observability/zuraffa_observability.dart';
```

The facade re‑exports the OTel value types you will touch — the span handle `APISpan`, the attribute types `Attribute` / `Attributes`, the ambient `Context` / `SpanContext`, and the `SpanKind` / `SpanStatusCode` enums — alongside this package's own `ZuraffaObservability`, `OtelTracer`, `OtelFailureReporter`, `TelemetryHook`, `OtelAdapter`, and the test seam. **Do not import `package:dartastic_opentelemetry` (or any OTel package) directly**; reaching past the facade is precisely the coupling the sealed surface exists to prevent.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L47), [README.md](README.md#L31-L40)

## Step 3 — Wire the Capability

Two calls turn the capability on. `init()` wires the otel‑backed tracer into core's light `TraceObserver` seam so hooks and use cases surface real trace/span ids; `enableOtelReporting(...)` registers the failure reporter and boots the shared OTel SDK with a batching OTLP/HTTP exporter.

```dart
import 'package:zuraffa_observability/zuraffa_observability.dart';

Future<void> main() async {
  // 1 — wire the otel-backed TraceObserver into core's seam.
  ZuraffaObservability.init();

  // 2 — register the failure reporter + boot the OTLP/HTTP export pipeline.
  await ZuraffaObservability.enableOtelReporting(
    collectorEndpoint: Uri.parse('http://localhost:4318/v1/traces'),
    serviceName: 'my_app',
  );

  // ... your app ...
}
```

Only two parameters are required to get a first span out the door; the rest are optional tuning knobs. Note that `collectorEndpoint` is a `Uri`, not a `String` — a common first‑run stumble.

| Parameter | Type | Required | Default | Purpose |
|---|---|---|---|---|
| `collectorEndpoint` | `Uri` | ✅ | — | OTLP/HTTP collector URL (e.g. `.../v1/traces`) |
| `serviceName` | `String` | ✅ | — | `service.name` resource attribute on every span |
| `apiKey` | `String?` | — | `null` | Sent as `Authorization: Bearer <key>` |
| `retryPolicy` | `ReportRetryPolicy?` | — | `null` | Retry behavior on export failure |
| `maxQueueSize` | `int?` | — | `null` | Upper bound on the export queue |
| `flushInterval` | `Duration?` | — | `null` | Batch flush cadence |
| `persistFailures` | `bool` | — | `false` | Persist failures to disk |
| `exportLogs` | `bool` | — | `false` | Also ship `WARNING`+ logs to OTLP `/v1/logs` |
| `remoteLogLevel` | `ZuraffaLogLevel` | — | `warning` | Minimum level forwarded when `exportLogs` is true |

Under the hood, `enableOtelReporting` calls `OtelFailureReporter.initialize`, which runs `OTel.initialize` with a `BatchSpanProcessor` wrapping an `OtlpHttpSpanExporter` — this single bootstrap is what makes `OtelTracer.instance` "live." Before it runs, every tracer call is inert (a no‑op API tracer), so ordering matters: **call `enableOtelReporting` before you emit spans.**

Sources: [facade.dart](lib/src/facade.dart#L34-L76), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L72-L119), [otel_tracer.dart](lib/src/otel_tracer.dart#L68-L74)

## Step 4 — Emit Your First Span

You have two ways to create a span, and the difference is the single most important concept for a beginner: **activation**.

The recommended form is `trace(...)`, which activates the span for the duration of the wrapped computation (zone‑scoped, so nested async code sees it), ends it automatically, and records error status if the body throws:

```dart
final order = await OtelTracer.instance.trace(
  'checkout.process',
  attributes: Attributes.of({'order.id': orderId}),
  () async => processOrder(orderId),
);
```

The manual form, `startSpan(...)`, gives you the `APISpan` handle but **does not activate it** — you must end it yourself, and it will not be ambient inside nested code:

```dart
final span = OtelTracer.instance.startSpan(
  'inventory.reserve',
  attributes: Attributes.of({'product.id': productId}),
);
try {
  await reserveInventory(productId);
  OtelTracer.instance.endSpan(span);            // success
} catch (e, st) {
  OtelTracer.instance.endSpanWithError(span, e, st); // records + ends
}
```

A span is exported when it **ends** (the `BatchSpanProcessor` batches ended spans and ships them to the collector). Prefer `trace` / `traceSync` unless you need the handle for events or late attribute enrichment.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L178-L215), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284)

## Step 5 — Verify Without a Collector (In‑Memory Capture)

If you do not have an OTLP collector running yet, you can still confirm your first span end‑to‑end using the sealed test seam. `initializeOtelForCapture` boots the same SDK with an in‑memory exporter, and `OtelAdapter` captures every ended span so you can assert on names, attributes, and status — no network involved.

```dart
import 'package:zuraffa_observability/zuraffa_observability.dart';

Future<void> main() async {
  final adapter = OtelAdapter();
  await initializeOtelForCapture(adapter); // boots the SDK with the adapter

  final span = OtelTracer.instance.startSpan(
    'usecase.PlaceOrder',
    attributes: Attributes.of({'order.id': 'o-42'}),
  );
  span.end();

  await Future<void>.delayed(Duration.zero); // let the processor export
  print(adapter.spanNames);        // [usecase.PlaceOrder]
  print(adapter.byName('usecase.PlaceOrder')!.attributes['order.id']); // o-42
}
```

`OtelAdapter` implements the **real** `SpanExporter` interface — the same one the live OTLP exporter implements — so `OtelTracer` and `TelemetryHook` pipelines run unchanged against it. One caveat: the OTel SDK is a **process‑wide singleton**, so `initializeOtelForCapture` may be called only once per process; call `OTel.reset()` (via the dartastic package) between tests if you need to re‑initialize.

Sources: [test_capture.dart](lib/src/test_capture.dart#L29-L42), [otel_adapter.dart](lib/src/otel_adapter.dart#L13-L67), [otel_adapter_test.dart](test/otel_adapter_test.dart#L41-L59)

## The Boot Sequence at a Glance

The diagram below traces the exact order of operations from `main()` to a span landing in a collector (or in memory). Each node maps to a step above.

```mermaid
flowchart TD
    A["dart pub add zuraffa_observability"] --> B["import the sealed facade"]
    B --> C["ZuraffaObservability.init()<br/>wire TraceObserver seam"]
    C --> D["enableOtelReporting(collectorEndpoint, serviceName)"]
    D --> E["OtelFailureReporter.initialize()<br/>OTel.initialize + BatchSpanProcessor + OtlpHttpSpanExporter"]
    E --> F{"Emit a span"}
    F -->|"trace() / traceSync()"| G["activated + auto-ended"]
    F -->|"startSpan()"| H["manual endSpan / endSpanWithError"]
    G --> I["span ends -> BatchSpanProcessor"]
    H --> I
    I --> J{"Collector available?"}
    J -->|"yes"| K["OTLP/HTTP -> collector"]
    J -->|"no (verify locally)"| L["initializeOtelForCapture(OtelAdapter)<br/>capture in memory"]
```

Sources: [facade.dart](lib/src/facade.dart#L34-L76), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L104), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284)

## Common First‑Run Pitfalls

Each row below is a mistake that produces a silent or confusing result on the very first attempt, with the fix.

| Symptom | Cause | Fix |
|---|---|---|
| Spans never appear in the collector | `enableOtelReporting` not called (tracer is inert no‑op) | Call `init()` + `enableOtelReporting(...)` before emitting spans |
| `type 'String' is not a subtype of type 'Uri'` | `collectorEndpoint` passed as a `String` | Wrap it: `Uri.parse('http://localhost:4318/v1/traces')` |
| Nested/async code sees no active span | Used `startSpan` (never activates) | Use `trace` / `traceSync`, or `Context.current.withSpan(span).run(...)` |
| `OTel.initialize() can only be called once` (`StateError`) | Second `initializeOtelForCapture` in one process | Call `OTel.reset()` before re‑initializing (e.g. in `setUp`) |
| Analyzer error resolving `Attributes` / `Context` | Imported an OTel package directly | Import only `package:zuraffa_observability/zuraffa_observability.dart` |
| Span exported late / not yet visible | `BatchSpanProcessor` batches by design | Spans flush on batch interval or dispose‑time `forceFlush` |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L157-L195), [test_capture.dart](lib/src/test_capture.dart#L13-L18), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L17)

## Where to Go Next

You now have a first exported span. Follow the catalog in this order to build from "one span" to a fully instrumented, observable app:

- [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting) — go deeper on the export configuration you just used.
- [Tracing Business Operations with OtelTracer](4-tracing-business-operations-with-oteltracer) — master `trace`, `traceSync`, and manual spans.
- [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering) — trace every use case with zero per‑call code.
- [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture) — funnel escaped errors into logs and spans.
- [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter) — expand the Step 5 verification into a full test strategy.

When you are ready to understand *why* the package is shaped this way, continue to [Why This Package Exists: Seam Ownership in Core Versus Companion](12-why-this-package-exists-seam-ownership-in-core-versus-companion) and [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package).