`ZuraffaObservability.enableOtelReporting(...)` is the single call that turns this package from an inert library into a live telemetry producer. One invocation registers an OpenTelemetry failure reporter with core, boots the shared OTel SDK with a batching OTLP/HTTP span exporter, and — if you ask for it — starts a log exporter that ships records to OTLP `/v1/logs`. This page walks a beginner through what the call does, every parameter it accepts, how the collector URL is derived for traces versus logs, and how to tell a misconfiguration from a missing call.

Sources: [facade.dart](lib/src/facade.dart#L38-L76)

## What the Call Actually Does

Read the method body once and the whole design is visible: it is a thin composition root, not a configuration object. It builds an `OtelFailureReporter` from the collector coordinates and hands it to `Zuraffa.addFailureReporter`, forwarding the queueing knobs alongside; then, only when `exportLogs` is `true`, it constructs an `OtelLogExporter`, calls `start()` on it, and registers it with core so shutdown can dispose it. Everything heavy — SDK bootstrap, batching, retries, HTTP — lives behind those two objects.

Sources: [facade.dart](lib/src/facade.dart#L43-L76)

```mermaid
flowchart TD
    A["enableOtelReporting(collectorEndpoint, serviceName, ...)"] --> B["new OtelFailureReporter"]
    A --> C{"exportLogs?"}
    B --> D["Zuraffa.addFailureReporter(reporter, retryPolicy, maxQueueSize, flushInterval, persistFailures)"]
    D --> E["FailureReporterRegistry.register"]
    C -- "true" --> F["new OtelLogExporter(collectorBaseEndpoint, remoteLogLevel) .. start()"]
    F --> G["Zuraffa.registerOtelLogExporter"]
    C -- "false (default)" --> H["traces only"]
    E --> I["OTel.initialize: BatchSpanProcessor + OtlpHttpSpanExporter"]
    I --> J["OtelTracer.instance becomes live"]
```

The span side boots inside the reporter's `initialize`, which core calls during registration. `OTel.initialize` installs the global SDK provider with a `BatchSpanProcessor` wrapping an `OtlpHttpSpanExporter`; metrics and logs export are explicitly disabled because this package owns its own log pipeline, and platform resource detection is off so the resource stays `service.name`-based. A `StateError` from that call is swallowed on purpose, which is what makes a second `enableOtelReporting` (or a test re-run) reuse the existing global provider instead of crashing.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L72-L119)

## The Two Wiring Steps Are Separate: init() Versus enableOtelReporting()

Beginners often assume one call does everything. It does not, and the split is deliberate. `init()` performs exactly one assignment — `TraceObserver.instance = OtelTracer.instance` — which is how core hooks and use cases surface real trace and span identifiers. `enableOtelReporting(...)` never touches that seam; it only makes the tracer *live* by registering the SDK provider. Call both, in either order, before you emit spans.

Sources: [facade.dart](lib/src/facade.dart#L32-L36), [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L14-L30)

| Call | What it wires | What breaks if you skip it |
| --- | --- | --- |
| `ZuraffaObservability.init()` | Core's light `TraceObserver` seam → `OtelTracer` | Hooks and use cases do not surface trace/span ids through core |
| `ZuraffaObservability.enableOtelReporting(...)` | `OtelFailureReporter` + global OTel SDK + optional log exporter | Every tracer call stays inert (no-op API tracer); nothing reaches a collector |
| `installGlobalErrorCapture()` | Zone uncaught-error funnel | Escaped errors are never logged or spanned |

Sources: [facade.dart](lib/src/facade.dart#L34-L76), [otel_tracer.dart](lib/src/otel_tracer.dart#L322-L333)

The "inert before bootstrap" behaviour is not an accident. `OtelTracer` asks dartastic for the global SDK provider and falls back to the no-op API provider on `StateError`, so a span created too early neither throws nor exports — it silently does nothing. That is the single most common reason a beginner sees an empty collector.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L322-L347)

## Parameter Reference

Every parameter is optional except the two coordinates. The queueing parameters are not consumed here — they are forwarded verbatim to core's `FailureReporterRegistry.configure`, which only applies them when at least one is non-null.

Sources: [facade.dart](lib/src/facade.dart#L43-L64)

| Parameter | Type | Default | Effect |
| --- | --- | --- | --- |
| `collectorEndpoint` | `Uri` (required) | — | OTLP/HTTP base for traces; also the base the logs endpoint is derived from |
| `serviceName` | `String` (required) | — | `service.name` resource attribute on every span and log record |
| `apiKey` | `String?` | `null` | Sent as `Authorization: Bearer <key>` on both exporters |
| `retryPolicy` | `ReportRetryPolicy?` | core default | Failure-report retry behaviour (`NoRetryPolicy`, `FixedIntervalRetryPolicy`, `ExponentialBackoffRetryPolicy`) |
| `maxQueueSize` | `int?` | core default (256) | Cap on queued failure reports |
| `flushInterval` | `Duration?` | core default (5 s) | How often the registry batches and reports |
| `persistFailures` | `bool` | `false` | Persist queued reports across restarts |
| `exportLogs` | `bool` | `false` | Also register the `Logger.root` → OTLP `/v1/logs` exporter |
| `remoteLogLevel` | `ZuraffaLogLevel` | `warning` | Minimum level forwarded to `/v1/logs` when `exportLogs` is true |

Sources: [facade.dart](lib/src/facade.dart#L43-L75), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L40-L70)

Note the one thing you *cannot* set through this facade: `maxBatchSize`. The facade forwards four knobs, so the batch size stays at core's default. If you need it, register the reporter yourself with `Zuraffa.addFailureReporter`, which does accept it.

Sources: [facade.dart](lib/src/facade.dart#L54-L64)

## One Endpoint, Two URLs

Pass a single endpoint and get both pipelines pointed correctly. The failure reporter's exporter appends `/v1/traces` when the endpoint does not already end with it, while the log exporter rewrites a trailing `/v1/traces` into `/v1/logs` and otherwise appends `/v1/logs`. So `https://otel.example.com/v1/traces` and `https://otel.example.com` both work, and both produce a logs URL under the same host.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L78-L104)

| You pass | Traces go to | Logs go to |
| --- | --- | --- |
| `https://otel.example.com/v1/traces` | `https://otel.example.com/v1/traces` | `https://otel.example.com/v1/logs` |
| `https://otel.example.com` | `https://otel.example.com/v1/traces` | `https://otel.example.com/v1/logs` |
| `http://localhost:4318/v1/traces` | same | `http://localhost:4318/v1/logs` |

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L11-L12)

## Minimal Working Example

This is the smallest program that produces real exported spans, and it mirrors what the integration test does against a local collector on port 4318.

```dart
import 'package:zuraffa/zuraffa.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

Future<void> main() async {
  ZuraffaObservability.init();

  await ZuraffaObservability.enableOtelReporting(
    collectorEndpoint: Uri.parse('http://localhost:4318/v1/traces'),
    serviceName: 'my_app',
    exportLogs: true, // also ship WARNING+ records to /v1/logs
  );

  final span = OtelTracer.instance.startSpan('checkout');
  try {
    // ... do work ...
  } finally {
    span.end();
  }

  await Zuraffa.disposeFailureReporters(); // flush + dispose on shutdown
}
```

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L183-L200), [facade.dart](lib/src/facade.dart#L43-L76)

Two beginner traps live in that snippet. First, `startSpan` does **not** activate a span — activation happens through `OtelTracer.trace` / `traceSync`, so ambient-context reads inside a bare `startSpan` block see nothing. Second, spans are batched: without a flush at shutdown (or a `flushInterval` tick) the last few spans can be lost with the process.

Sources: [CHANGELOG.md](CHANGELOG.md#L8-L14), [otel_tracer.dart](lib/src/otel_tracer.dart#L38-L56)

## Verifying the Wiring Without a Collector

You do not need a collector to prove the call ran. The capture-and-assert tests exercise the same composition with a fake transport, registering an `OtelLogExporter` pointed at a stub `http.Client` and a short flush interval; the trace seam test asserts `TraceObserver.instance` is identical to `OtelTracer.instance` after `init()`. Copy that shape when you want a fast local check.

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L105-L129), [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L19-L29)

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Collector receives nothing | `enableOtelReporting` never called; tracer is the no-op API tracer | Call `init()` + `enableOtelReporting(...)` before emitting spans |
| Spans appear, logs do not | `exportLogs` left at its default `false` | Pass `exportLogs: true` |
| Too many log records shipped | `remoteLogLevel` too permissive | Raise it, e.g. `ZuraffaLogLevel.severe` |
| 401 / 403 from collector | `apiKey` missing or wrong | Supply `apiKey`; it is sent as a Bearer token |
| Last spans missing on exit | Batched export never flushed | `await Zuraffa.disposeFailureReporters()` at shutdown |
| `Zone mismatch` spam in telemetry | Capture zone forked after the first binding touch | Fork the capture zone first — see the boot-ordering page |

Sources: [facade.dart](lib/src/facade.dart#L43-L75), [otel_tracer.dart](lib/src/otel_tracer.dart#L322-L333), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L74-L76)

A final reassurance about repetition: calling the function twice is safe. The SDK bootstrap tolerates an already-initialized provider, and registering a second log exporter disposes the previous one rather than leaking a listener.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L105-L109)

## Where to Go Next

Now that export is live, give it something worth exporting: [Tracing Business Operations with OtelTracer](4-tracing-business-operations-with-oteltracer) covers span creation and activation, and [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering) shows the zero-boilerplate path. To understand what the batching parameters you just passed really control, read [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter), [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees), and [The Logger to OTLP Logs Pipeline and remoteLogLevel](21-the-logger-to-otlp-logs-pipeline-and-remoteloglevel). If your setup runs on Flutter, [Boot Ordering for a Flutter App Inside the Capture Zone](7-boot-ordering-for-a-flutter-app-inside-the-capture-zone) is the ordering rule that keeps the funnel clean.