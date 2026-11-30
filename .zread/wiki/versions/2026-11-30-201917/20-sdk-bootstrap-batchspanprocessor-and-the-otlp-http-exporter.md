This page dissects the exact machinery that turns a single `enableOtelReporting(...)` call into a live, batched, network-exporting OpenTelemetry pipeline. It is the *export-side engine room* of the package: which SDK objects get constructed, in what order, with which defaults, and how a finished span travels from an in-memory `Span` object to an HTTP `POST` at your collector's `/v1/traces` endpoint. The scope is deliberately narrow — the bootstrap sequence, the `BatchSpanProcessor` that buffers spans, and the `OtlpHttpSpanExporter` that ships them. Failure-to-attribute mapping lives in [Mapping AppFailure Types to Spans and Attributes](19-mapping-appfailure-types-to-spans-and-attributes), the queue-bound/retry/dispose guarantees are dissected in [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees), and the in-memory test double is covered in [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter).

## The Bootstrap Call Chain

The bootstrap is a four-hop delegation that begins at the public facade and terminates inside the vendored `dartastic_opentelemetry` SDK. `ZuraffaObservability.enableOtelReporting` does not touch any OTel type directly; it constructs an `OtelFailureReporter` and hands it to core's `Zuraffa.addFailureReporter`, which registers it with the `FailureReporterRegistry` and — as part of registration — invokes the reporter's `initialize()`. That `initialize()` override is the true bootstrap site: it is the only place in the package that calls `OTel.initialize(...)`, installs a global `TracerProvider`, and wires the ambient-context bridge. The tracer used by the happy path (`OtelTracer`) is not configured here at all; it becomes live purely as a side effect of the global provider being installed, which is why [the tracer's own docs](13-the-sealed-facade-why-consumers-never-import-an-otel-package) describe it as "active automatically."

```mermaid
flowchart TD
    A["ZuraffaObservability.enableOtelReporting<br/>(collectorEndpoint, serviceName, apiKey)"] --> B["new OtelFailureReporter(...)"]
    B --> C["Zuraffa.addFailureReporter(reporter)"]
    C --> D["FailureReporterRegistry.register → reporter.initialize()"]
    D --> E["OTel.initialize(<br/>endpoint, serviceName,<br/>spanProcessor: BatchSpanProcessor(...),<br/>enableMetrics: false, enableLogs: false,<br/>detectPlatformResources: false)"]
    E --> F["TracesConfiguration.configureTracerProvider<br/>→ tracerProvider.addSpanProcessor(BSP)"]
    F --> G["Global SDK TracerProvider installed<br/>(process-wide singleton)"]
    G --> H["OtelTracer.instance becomes live<br/>(reads Context.current)"]
    D --> I["ArtifactPublisher.spanContextProvider wired<br/>(trace_id / span_id stamping)"]
```

The consequence of routing bootstrap through `initialize()` rather than the constructor is **lazy, registration-time initialization**: constructing an `OtelFailureReporter` is inert, and the SDK is only touched once the registry accepts the reporter. This is what lets tests build reporters freely and lets the app re-initialize without constructing duplicate SDK state.
Sources: [facade.dart](lib/src/facade.dart#L43-L76), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L65-L119)

## What `OTel.initialize` Actually Configures

The single `OTel.initialize(...)` call is heavily opinionated — the package overrides four defaults that the raw SDK would otherwise apply, and each override is a deliberate design decision rather than an omission. Understanding these overrides is essential because they define the resource identity of every span and keep the package from double-exporting signals it does not own.

| Parameter | Value passed | Effect |
|---|---|---|
| `endpoint` | `collectorEndpoint.toString()` | Collector base URL; the exporter appends `/v1/traces` itself |
| `serviceName` | caller's `serviceName` | Sets `service.name` resource attribute |
| `spanProcessor` | `BatchSpanProcessor(OtlpHttpSpanExporter(...))` | Batched OTLP/HTTP delivery, replacing the default gRPC processor |
| `enableMetrics` | `false` | No meter provider — the package never exported metrics |
| `enableLogs` | `false` | No dartastic log pipeline — the package owns `OtelLogExporter` |
| `detectPlatformResources` | `false` | Resource stays `service.name` (+ version), no host/arch merging |

The `enableLogs: false` and `enableMetrics: false` pair is the most consequential: it guarantees a **single owner per signal**. Because dartastic is told not to build a logger provider, the only path from a `logging` record to OTLP `/v1/logs` is the package's own `OtelLogExporter` (see [The Logger to OTLP Logs Pipeline and remoteLogLevel](21-the-logger-to-otlp-logs-pipeline-and-remoteloglevel)). Likewise, `detectPlatformResources: false` keeps the resource minimal — just `service.name` and `service.version` — instead of merging host and architecture detection, matching the pre-dartastic provider's footprint exactly.

The bootstrap is wrapped in a `try { ... } on StateError` guard. `OTel.initialize` throws `StateError` when called more than once (the SDK factory is already installed), so the guard converts a second bootstrap — common in test suites that build multiple reporters, or an app that re-initializes — into a benign "reuse the existing global provider" no-op rather than a crash. The tracer is then fetched from `_globalTracerProvider()`, which returns the live SDK provider or the no-op API provider when the SDK was never initialized.
Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L72-L119), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L270-L292)

## BatchSpanProcessor: The Buffer Between Spans and the Network

`BatchSpanProcessor` is the `SpanProcessor` that every ended span flows through before export. It is a **queue-plus-timer** design: when a span ends, `onEnd` enqueues it; a periodic timer drains the queue in fixed-size batches and hands each batch to the wrapped exporter. This decouples span production (which happens on the hot path of business logic) from span delivery (which is network-bound and slow), so ending a span is a cheap, synchronous enqueue rather than a blocking HTTP round-trip.

```mermaid
flowchart LR
    subgraph Production
      S1["span.end()"] --> S2["onEnd(span)"]
      S2 --> S3{"sampled?"}
      S3 -- "no" --> S4["drop (RECORD_ONLY)"]
      S3 -- "yes" --> S5{"queue.length ≥ maxQueueSize?"}
      S5 -- "yes" --> S6["drop span (queue full)"]
      S5 -- "no" --> S7["_spanQueue.add(span)"]
    end
    subgraph Delivery
      T["Timer.periodic(scheduleDelay)"] --> D["_exportSingleBatch()"]
      D --> E["pull ≤ maxExportBatchSize spans"]
      E --> X["exporter.export(batch).timeout(exportTimeout)"]
    end
    S7 -. "buffered" .-> D
```

Two gates protect the queue. First, a **sampling gate**: `onEnd` refuses to enqueue any span whose `traceFlags.isSampled` is false, honoring the Trace SDK rule that exporters must only receive sampled spans (RECORD_ONLY spans record but never export). Second, a **capacity gate**: if the queue length has reached `maxQueueSize`, the span is silently dropped rather than growing the queue without bound — the load-shedding behavior dissected fully in [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees). Both gates run inside a `synchronized` lock so concurrent span completion from multiple zones cannot corrupt the queue.

The delivery side is driven by a `Timer.periodic` scheduled at `scheduleDelay`. Each tick calls `_exportSingleBatch`, which pulls up to `maxExportBatchSize` spans off the queue under the lock and calls `exporter.export(...)` wrapped in a `.timeout(exportTimeout)`. Export failures are caught and logged, never propagated — a broken collector must never surface as an unhandled async error inside a timer. The processor also exposes `forceFlush()` (drains the queue in batches) and `shutdown()` (cancels the timer, drains, then shuts the exporter down); `OtelFailureReporter.dispose()` awaits `forceFlush()` on the global provider so teardown exports buffered spans instead of dropping them. The precise ordering and flush guarantees are the subject of [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees).
Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L104), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L260-L282)

### BatchSpanProcessor defaults

When the package constructs `BatchSpanProcessor(exporter)` without a config argument, the processor falls back to `BatchSpanProcessorConfig()` defaults. These are the standard OTel BSP defaults and can be overridden by `OTEL_BSP_*` environment variables when the SDK builds its own processor, but the package's explicit construction pins the constructor defaults.

| Knob | Default | Meaning |
|---|---|---|
| `maxQueueSize` | `2048` | Max spans buffered before drops begin |
| `scheduleDelay` | `5s` | Interval between export ticks |
| `maxExportBatchSize` | `512` | Max spans per export call (must be ≤ queue size) |
| `exportTimeout` | `30s` | Per-export deadline before the batch is abandoned |

## OtlpHttpSpanExporter: Serialization, Auth, and Delivery

The `OtlpHttpSpanExporter` is the leaf of the pipeline — the object that actually performs the network I/O. The package wraps it in an `OtlpHttpExporterConfig` that carries only two things: the collector endpoint and an optional `Authorization: Bearer <apiKey>` header. Every other wire concern is left at the exporter's own defaults, which is why the config surface in this package is so small.

The exporter's most important behavior is **endpoint normalization**. It accepts a base URL and appends `/v1/traces` if the endpoint does not already end with it, so both `https://otel.example.com` and `https://otel.example.com/v1/traces` resolve to the same request URL. This is why the integration tests and the README can pass a full `/v1/traces` URI while the config docs describe a bare base — the exporter reconciles the two. The config constructor additionally normalizes the endpoint scheme (prepends `http://` when missing, defaults bare localhost to port `4318`) and lowercases all header keys.

```mermaid
flowchart TD
    A["export(spans)"] --> B{"_isShutdown?"}
    B -- "yes" --> Z["throw StateError"]
    B -- "no" --> C["_export(spans) with retry loop"]
    C --> D["_tryExport(spans)"]
    D --> E["OtlpSpanTransformer.transformSpans → protobuf/JSON bytes"]
    E --> F["set Content-Type + User-Agent<br/>(+ gzip Content-Encoding if compression)"]
    F --> G["_getEndpointUrl() → append /v1/traces"]
    G --> H["http.Client.post(url, headers, body).timeout(config.timeout)"]
    H --> I{"2xx?"}
    I -- "yes" --> J["done"]
    I -- "no" --> K["OtlpHttpException(statusCode)"]
    K --> L{"retryable status?<br/>429/502/503/504"}
    L -- "yes" --> M["jittered exponential backoff → retry"]
    M --> C
    L -- "no" --> N["rethrow (no retry)"]
```

On the wire, the exporter defaults to `application/x-protobuf` (compact binary), switchable to `application/json` for backends that prefer it. It always sets a `User-Agent` (prepending any caller-supplied value to the SDK's own), and applies gzip only when `compression` is enabled. Delivery is governed by a retry loop bounded at `maxRetries + 1` attempts, retrying only on the four retryable status codes (`429`, `502`, `503`, `504`) with jittered exponential backoff; non-retryable errors rethrow immediately. In-flight exports are tracked in `_pendingExports` so `forceFlush()` and `shutdown()` can await them — `shutdown()` waits up to a bounded timeout for pending exports, then closes the underlying HTTP client. The retry mechanics, backoff math, and shutdown-interrupt semantics are examined in depth in [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees).

### OtlpHttpExporterConfig defaults

The package passes only `endpoint` and `headers`; every other field takes the config's constructor default. This table is the complete set of knobs a caller *could* reach if they constructed the exporter themselves, but the `enableOtelReporting` facade does not expose them.

| Field | Default | Notes |
|---|---|---|
| `endpoint` | `http://localhost:4318` | Normalized; `/v1/traces` appended at export time |
| `protocol` | `httpProtobuf` | `application/x-protobuf`; alt `httpJson` |
| `headers` | `{}` (package adds `Authorization` when `apiKey` set) | Keys lowercased |
| `timeout` | `10s` | Per-request HTTP deadline |
| `compression` | `false` | gzip body when `true` |
| `maxRetries` | `3` | Retry attempts beyond the first |
| `baseDelay` / `maxDelay` | `100ms` / `1s` | Jittered exponential backoff bounds |

## The Process-Wide Singleton and Bootstrap Idempotency

Because `OTel.initialize` installs a **process-wide** global tracer provider, the SDK bootstrap is inherently a singleton operation — there is exactly one live provider per isolate, shared by `OtelFailureReporter` (the error path) and `OtelTracer` (the happy path and business operations). This is the structural reason the two components never coordinate explicitly: they rendezvous on the global provider that `initialize()` installs. The `on StateError` guard is what makes this singleton safe to bootstrap more than once, and the `_sdkTracerProvider()` helper (which catches `StateError` and returns `null`) ensures `dispose()` never throws during teardown when the SDK was never initialized. The full implications of this singleton for test isolation are covered in [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton).

The bootstrap also performs a second, non-SDK wiring step that is easy to miss: it assigns `ArtifactPublisher.instance.spanContextProvider` to read `OtelTracer.instance.currentTraceId` / `currentSpanId`. This is what lets any published artifact be stamped with the active W3C trace and span identifiers, enabling navigation from artifact storage back to the trace in Jaeger/Grafana — the mechanism detailed in [Stamping Artifacts with Active Trace and Span Identifiers](18-stamping-artifacts-with-active-trace-and-span-identifiers).
Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L110-L119), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L284-L292)

## Verifying the Pipeline Without the Network

The same `SpanExporter` interface the live OTLP/HTTP exporter implements is also implemented by `OtelAdapter`, an in-memory capture-and-assert exporter. Because `OtelAdapter` satisfies the *real* `otel.SpanExporter` contract, the entire `BatchSpanProcessor` → exporter pipeline runs unchanged against it — spans end, get enqueued, get batched, and land in an in-memory list instead of an HTTP request. This is the seam that makes the bootstrap testable without a collector, and it is the reason the integration test can point the *same* `OtelFailureReporter` at a live Docker collector (`http://localhost:4318/v1/traces`) and simply await `registry.flush()` to prove end-to-end delivery. The capture-and-assert pattern is documented fully in [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter) and the live-collector setup in [Integration Testing Against a Live OTLP Collector](28-integration-testing-against-a-live-otlp-collector).
Sources: [otel_adapter.dart](lib/src/otel_adapter.dart#L1-L67), [otel_integration_test.dart](test/otel_integration_test.dart#L10-L51)

## Where to Go Next

Having traced how the SDK is bootstrapped, buffered, and shipped, the natural next steps are to examine the guarantees that make the pipeline production-safe and the conventions that make its output legible:

- [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees) — the deep dive on backoff math, load-shedding, and teardown flushing that this page deliberately deferred.
- [The Logger to OTLP Logs Pipeline and remoteLogLevel](21-the-logger-to-otlp-logs-pipeline-and-remoteloglevel) — the second signal, and why `enableLogs: false` hands ownership to `OtelLogExporter`.
- [Mapping AppFailure Types to Spans and Attributes](19-mapping-appfailure-types-to-spans-and-attributes) — what fills each span before the processor ever sees it.
- [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton) — how the singleton is tamed across tests.