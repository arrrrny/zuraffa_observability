Delivering telemetry over the network is a best-effort activity that must never crash the host application, must never grow memory without limit, and must never silently drop data that was already accepted when the process shuts down. This page documents the three mechanisms that jointly satisfy those constraints in the Zuraffa observability stack: the pluggable **retry policies** that decide whether and when a failed batch is re-sent, the **bounded queues** that cap memory and shed load under pressure, and the **dispose-time flush** path that drains both the failure-report queue and the underlying OpenTelemetry SDK before the process exits. The scope is the delivery machinery only — the span/log *content* and the SDK bootstrap live on their own pages, referenced at the end.

## Two Pipelines, One Set of Guarantees

The observability companion feeds two independent export pipelines, and each owns its own queue, retry loop, and dispose hook. The **failure pipeline** carries `AppFailure` objects: `OtelFailureReporter.reportBatch` turns each into a `failure.*` span, and the core `FailureReportQueue` batches, bounds, and retries those reports before they reach dartastic's `BatchSpanProcessor`. The **log pipeline** carries `LogRecord`s through `OtelLogExporter`, which has its own bounded queue and its own backoff loop. The diagram below shows how a single reported failure fans out and where each guarantee is enforced; the prerequisite is that both pipelines terminate in an OTLP/HTTP POST to the collector.

```mermaid
flowchart TD
    UF["UseCase / uncaught error"] --> REG["FailureReporterRegistry.reportFailure"]
    REG --> FQ["FailureReportQueue (maxQueueSize, maxBatchSize)"]
    FQ -->|"flush() + retryPolicy"| OFR["OtelFailureReporter.reportBatch"]
    OFR --> BSP["dartastic BatchSpanProcessor"]
    BSP --> OTLP1["OTLP/HTTP /v1/traces"]

    LOG["Logger SEVERE record"] --> OLE["OtelLogExporter (maxPendingRecords, maxBatchSize)"]
    OLE -->|"flush() + backoff"| OTLP2["OTLP/HTTP /v1/logs"]

    DISPOSE["Zuraffa.disposeFailureReporters"] --> D1["Registry.dispose → Queue.dispose (final flush + persist)"]
    DISPOSE --> D2["OtelFailureReporter.dispose → provider.forceFlush"]
    DISPOSE --> D3["OtelLogExporter.dispose → flush + client.close"]
```

The two pipelines deliberately do not share a queue: the failure path is a thin wrapper over the core registry so it inherits the process-wide singleton semantics, while the log path is a self-contained exporter that the companion constructs and registers. This separation is why the dispose sequence must explicitly touch all three sinks. Sources: [facade.dart](lib/src/facade.dart#L43-L76), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L72-L119)

## Retry Policies: The `nextDelay` Contract

Retry behavior is abstracted behind a single method. `ReportRetryPolicy.nextDelay(attemptNumber, lastDelay)` returns a `Duration` to wait before the next attempt, or `null` to signal "give up and drop the batch." `attemptNumber` is zero-indexed (0 = the first retry) and `lastDelay` is the delay used for the previous attempt (`Duration.zero` on the first retry), which is what lets an exponential policy compound without storing extra state. Because the contract is one pure function, a custom policy is trivial to author — return `null` past a threshold and scale the delay however you like.

| Policy | Default parameters | `nextDelay` behavior | Give-up condition |
| --- | --- | --- | --- |
| `ExponentialBackoffRetryPolicy` (default) | multiplier 1.5, maxInterval 30s, maxRetries 5, maxElapsed 300s, initialDelay 1s | First retry returns `initialDelay`; later retries multiply `lastDelay` by `multiplier`, capped at `maxInterval` | `attemptNumber >= maxRetries` |
| `FixedIntervalRetryPolicy` | interval 5s, maxRetries 3 | Returns the constant `interval` every attempt | `attemptNumber >= maxRetries` |
| `NoRetryPolicy` | none | Always returns `null` | Immediately (fire once, drop on failure) |

The exponential policy is the OpenTelemetry-standard default and is what the registry installs when you configure nothing. The retry loop that consumes these values lives in `FailureReportQueue._sendWithRetry`: it calls `reporter.reportBatch`, and on a thrown error it asks the policy for the next delay, sleeps via `Future.delayed`, then re-checks `_isDisposed` so a dispose that races an in-flight retry aborts cleanly rather than resurrecting a dead queue. When the policy finally returns `null`, the batch is logged as dropped and the flush reports failure so the reports stay queued for a later cycle. Sources: [retry_policy.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/retry_policy.dart#L22-L33), [retry_policies.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/retry_policies.dart#L23-L101), [failure_report_queue.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_report_queue.dart#L189-L228)

## Queue Bounds: Bounded Memory Under Pressure

Both pipelines are **bounded and lossy by design** — the invariant is "never grow memory without limit," and the shedding strategy is drop-oldest. The failure queue defaults to `maxQueueSize` 256 with `maxBatchSize` 32; when a new report arrives at capacity, `enqueue` logs a warning and removes the oldest entry (`_queue.removeAt(0)`) before appending, so the queue can never exceed its cap. It also flushes early once half full (`length >= maxQueueSize ~/ 2`) to keep latency bounded without waiting for the periodic timer. The log exporter uses the same drop-oldest discipline at a larger scale — `maxPendingRecords` 5000, `maxBatchSize` 100 — but additionally tracks a running `droppedCount` so operators can observe shedding rather than infer it.

| Dimension | Failure queue (`FailureReportQueue`) | Log exporter (`OtelLogExporter`) |
| --- | --- | --- |
| Queue cap | `maxQueueSize` = 256 | `maxPendingRecords` = 5000 |
| Batch size | `maxBatchSize` = 32 | `maxBatchSize` = 100 |
| Flush interval | `flushInterval` = 5s (periodic timer) | `flushInterval` = 5s (self-rescheduling timer) |
| Overflow policy | Drop oldest, log warning | Drop oldest, increment `droppedCount` |
| Early-flush trigger | Half-full (`length >= cap/2`) | Batch full while no outage in progress |
| Backoff on failure | Retry per `ReportRetryPolicy` | Double interval up to `maxBackoffInterval` (60s) |

The enqueue path is strictly **fire-and-forget and non-throwing**: `reportFailure` returns immediately after enqueueing, and `enqueue` swallows the "no interested reporter" case by filtering on `shouldReport`. This is the property that lets `UseCase.call` and the global error funnel report failures inline without any risk of blocking or crashing the caller. Sources: [failure_report_queue.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_report_queue.dart#L29-L123), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L79-L167), [failure_reporter_registry.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_reporter_registry.dart#L133-L156)

## Configuration Flow: From `enableOtelReporting` to the Live Queue

The knobs exposed on `enableOtelReporting` (`retryPolicy`, `maxQueueSize`, `flushInterval`, `persistFailures`) are not consumed by the reporter directly — they are threaded through the core registry so a single process-wide queue is configured exactly once. `enableOtelReporting` forwards them to `Zuraffa.addFailureReporter`, which calls `FailureReporterRegistry.configure(...)` **before** `register(...)`. The registry stores the values as pending fields and only materializes the `FailureReportQueue` inside `_ensureQueue` on first registration. This ordering matters: calling `configure` after a queue already exists logs a warning and defers the new parameters to the next restart, so configuration must precede the first reporter.

```mermaid
flowchart LR
    A["enableOtelReporting(retryPolicy, maxQueueSize, flushInterval, persistFailures)"] --> B["Zuraffa.addFailureReporter"]
    B --> C{"any queue param set?"}
    C -->|yes| D["Registry.configure(...)"]
    C -->|no| E["Registry.register(reporter)"]
    D --> E
    E --> F["_ensureQueue(): build FailureReportQueue with stored params"]
```

Note that `enableOtelReporting` also constructs the `OtelLogExporter` when `exportLogs` is true, but the log exporter's own bounds (`maxPendingRecords`, `maxBackoffInterval`) are set at construction and are not surfaced through this convenience method — they use their built-in defaults unless you build the exporter yourself. Sources: [facade.dart](lib/src/facade.dart#L43-L76), [zuraffa.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/zuraffa.dart#L995-L1018), [failure_reporter_registry.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_reporter_registry.dart#L58-L82)

## Dispose-Time Flush Guarantees

The hardest guarantee is that data already accepted is not silently lost at shutdown. Zuraffa provides this through a **layered dispose** in which each layer drains the one beneath it, and the companion's `OtelFailureReporter.dispose` closes the last gap — the buffering that happens *inside* the dartastic SDK, downstream of the reporter. `Zuraffa.disposeFailureReporters` orchestrates the whole sequence: it disposes the registry (which disposes the queue), then disposes the log exporter.

```mermaid
sequenceDiagram
    participant App
    participant Reg as FailureReporterRegistry
    participant Q as FailureReportQueue
    participant Rep as OtelFailureReporter
    participant SDK as dartastic Provider
    participant Log as OtelLogExporter

    App->>Reg: dispose()
    Reg->>Q: dispose()
    Q->>Q: cancel timer, final flush() (retry per policy)
    Q-->>Reg: remaining reports persisted if store set
    Reg->>Rep: dispose()
    Rep->>SDK: forceFlush() (drains BatchSpanProcessor buffers)
    Reg->>Log: dispose()
    Log->>Log: final flush(), then httpClient.close()
```

The queue's `dispose` cancels the periodic timer, forces `_isFlushing = false` so a final `flush()` can run, awaits that flush, and — if a persistence store is configured and reports remain — saves them to disk before clearing the in-memory list. The reporter's `dispose` then addresses a subtler buffer: `OtelFailureReporter.reportBatch` only *ends* spans, and dartastic's `BatchSpanProcessor` holds those ended spans in its own buffer. Without an explicit flush, teardown would drop them. `_flushGlobalProvider` therefore calls `provider.forceFlush()`, guarded by `_sdkTracerProvider()` so an uninitialized (no-op) SDK returns `null` and the dispose stays a safe no-op instead of throwing. The log exporter's `dispose` mirrors the pattern: it cancels its timer and subscription, runs a final `flush()`, then closes the HTTP client — and its flush logic is careful not to requeue against a dead exporter, which would otherwise re-arm an immortal post-dispose timer. Sources: [failure_reporter_registry.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_reporter_registry.dart#L163-L223), [failure_report_queue.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_report_queue.dart#L242-L266), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L260-L292), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L137-L147)

## Persistence Across Restarts

When `persistFailures` is true, the queue is built with a `FailureReportStore` (default path under the system temp directory), which extends the flush guarantee beyond a single process lifetime. On creation the store loads any previously persisted reports and prepends them — they are older, so they flush first. On a failed flush the remaining queue is written to disk; on a fully successful flush the file is cleared. This means a report that could not be delivered because the collector was down at shutdown is recovered and re-attempted on the next launch rather than being lost. The store serializes each report with its runtime type, message, timestamp, stack trace, attributes, and failure-specific data so the reconstructed `AppFailure` still produces a fully-enriched span. Sources: [failure_report_queue.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_report_queue.dart#L80-L96), [failure_report_store.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_report_store.dart#L9-L59)

## Guarantees at a Glance

| Guarantee | Mechanism | Enforced by |
| --- | --- | --- |
| Never crash the caller | Fire-and-forget, non-throwing enqueue/report | `FailureReportQueue.enqueue`, `Registry.reportFailure` |
| Bounded memory | Drop-oldest at `maxQueueSize` / `maxPendingRecords` | Both queues |
| Bounded latency | Early flush at half-full / batch-full | Both queues |
| Retry without operator logic | Pluggable `ReportRetryPolicy.nextDelay` | `_sendWithRetry` |
| No data loss on clean shutdown | Layered dispose: queue flush → SDK `forceFlush` → log flush | `disposeFailureReporters` |
| No throw on uninitialized SDK | `_sdkTracerProvider` null-guard | `OtelFailureReporter.dispose` |
| Recovery across restarts | `FailureReportStore` save/load/clear | Queue + store when `persistFailures` |

## Where to Go Next

The retry/queue/dispose machinery sits beneath the content that flows through it. To see how the spans and logs that these queues carry are shaped, read [Mapping AppFailure Types to Spans and Attributes](19-mapping-appfailure-types-to-spans-and-attributes) and [The Logger to OTLP Logs Pipeline and remoteLogLevel](21-the-logger-to-otlp-logs-pipeline-and-remoteloglevel). For the SDK bootstrap and the `BatchSpanProcessor` that the dispose-time `forceFlush` drains, see [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter). To verify these guarantees against a live collector — including the `NoRetryPolicy` and `FixedIntervalRetryPolicy` scenarios — continue to [Integration Testing Against a Live OTLP Collector](28-integration-testing-against-a-live-otlp-collector).