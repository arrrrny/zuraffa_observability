Zuraffa ships **two independent export paths** for the same collector: a span path built on `dartastic_opentelemetry`, and a log path built on nothing but `package:logging` plus `package:http`. This page documents the second one — how a plain `LogRecord` becomes an OTLP `/v1/logs` POST, and how the single knob `remoteLogLevel` decides which records make the trip. The scope stops at the record boundary: batching, backoff, and dispose-time flush behaviour belong to [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees), and the span path is covered by [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter).

## One Signal, One Owner

The dartastic bootstrap deliberately disables two of the three signals it could configure, and the log half of that decision is what makes this pipeline structurally necessary rather than merely convenient. `OtelFailureReporter.initialize` calls `OTel.initialize(..., enableMetrics: false, enableLogs: false)`, with a comment stating the reason plainly: the package owns its own log pipeline and never exported metrics, so dartastic must not configure either. Because no dartastic logger provider exists, the **only** route from a `logging` record to the wire is the vendor-free `OtelLogExporter` that lives in core.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L80-L104), [test_capture.dart](lib/src/test_capture.dart#L27-L28)

That ownership split is drawn by vendor-typing, not by feature name. `OtelLogExporter` imports only `dart:async`, `dart:convert`, `package:http`, and `package:logging`, so despite the "Otel" prefix it carries no OTel type and stays in core; the companion's job is limited to constructing it and handing it to core's registry. The practical consequence for a reader of this package is that the log pipeline never appears as a module here — only as a constructor call inside the composition root.

Sources: [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L1-L13), [facade.dart](lib/src/facade.dart#L38-L42)

```mermaid
flowchart LR
    subgraph App["Application code"]
        L["Logger('anything')<br/>.warning / .severe(...)"]
    end
    subgraph Core["package:logging"]
        R["Logger.root.level<br/>(stage 1 gate)"]
        S["Logger.root.onRecord<br/>broadcast stream"]
    end
    subgraph Exp["OtelLogExporter (core, vendor-free)"]
        F{"loggerName ==<br/>'OtelLogExporter'?<br/>level >= remoteLogLevel?"}
        Q["_queue (List&lt;LogRecord&gt;)"]
        P["_buildOtlpPayload"]
    end
    C["OTLP collector<br/>POST /v1/logs"]
    L --> R --> S --> F
    F -- "no" --> X["dropped locally"]
    F -- "yes" --> Q --> P --> C
```

## Registration: The Composition Root's Second Branch

`enableOtelReporting` is a thin composition root with one conditional branch. It always registers the `OtelFailureReporter` through `Zuraffa.addFailureReporter`, forwarding the retry and queue knobs; then, **only when `exportLogs` is `true`**, it constructs an `OtelLogExporter`, calls `start()` on it immediately (the cascade invokes it before registration completes), and registers the started instance with core. Both the flag and the threshold default conservatively: `exportLogs` is `false` and `remoteLogLevel` is `ZuraffaLogLevel.warning`.

Sources: [facade.dart](lib/src/facade.dart#L43-L76)

Registration is a single-slot, dispose-on-replace contract. `Zuraffa.registerOtelLogExporter` disposes any previously registered exporter before storing the new one, and `Zuraffa.disposeFailureReporters` disposes the stored exporter and nulls the slot — so calling `enableOtelReporting(exportLogs: true)` twice does not leak a live subscription, and app shutdown flushes the log queue as part of the same teardown that flushes failure spans.

Sources: [zuraffa.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/zuraffa.dart#L1029-L1049)

Note also *which* URI the exporter receives: `collectorBaseEndpoint` is the same `collectorEndpoint` you pass for traces. The exporter rewrites the path in its constructor — a base ending in `/v1/traces` has that suffix swapped for `/v1/logs`, anything else gets `/v1/logs` appended (handling a trailing slash). One collector coordinate therefore feeds both signals without the caller repeating itself.

Sources: [facade.dart](lib/src/facade.dart#L66-L75), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L87-L101)

| Parameter (via `enableOtelReporting`) | Type | Default | Role in the log path |
| --- | --- | --- | --- |
| `exportLogs` | `bool` | `false` | Master switch; when false no exporter is built or registered |
| `remoteLogLevel` | `ZuraffaLogLevel` | `warning` | Minimum `Level` a record must reach to be exported |
| `collectorEndpoint` | `Uri` | required | Base endpoint; rewritten to `/v1/logs` |
| `serviceName` | `String` | required | Becomes the `service.name` resource attribute |
| `apiKey` | `String?` | `null` | Sent as `Authorization: Bearer <key>` |

Sources: [facade.dart](lib/src/facade.dart#L43-L76), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L329-L385)

Because `ZuraffaLogLevel` and `OtelLogExporter` are **not** re-exported by this package's barrel, the `remoteLogLevel` argument you type at the call site resolves against `package:zuraffa/zuraffa.dart`. The barrel exports the facade and the OTel value types only, which keeps the sealed-facade promise intact while leaving the log vocabulary in core where its implementation lives.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L47)

## remoteLogLevel: A Two-Stage Gate

`remoteLogLevel` is not a filter on the stream — it is the threshold used by a filter *inside* the subscription. `start()` converts the enum to a `logging` `Level` once, via `Zuraffa.toLevel`, then subscribes to `Logger.root.onRecord` and drops any record whose level is below that minimum, plus any record whose `loggerName` is exactly `'OtelLogExporter'` (the self-recursion guard, since the exporter logs its own export failures through that logger).

Sources: [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L14-L21), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L119-L135)

Upstream of that sits a gate this package does not control. `package:logging` only publishes a record if it is loggable on the logger it was emitted from, and an unnamed logger inherits the root level — so `Logger.root.level` decides what ever reaches `onRecord`. Core sets that level in `enableLogging` / `disableLogging`, and `setEnvironment` calls one of the two based on `isDebugMode`. **`Zuraffa.disableLogging()` therefore silences remote log export as a side effect**, no matter how permissive `remoteLogLevel` is; the exporter is still subscribed, it simply never hears anything.

Sources: [logger.dart](../../.pub-cache/hosted/pub.dev/logging-1.3.0/lib/src/logger.dart#L112-L126), [logger.dart](../../.pub-cache/hosted/pub.dev/logging-1.3.0/lib/src/logger.dart#L210-L213), [zuraffa.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/zuraffa.dart#L818-L833), [zuraffa.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/zuraffa.dart#L878-L889)

| `remoteLogLevel` | `logging` `Level` (value) | Exported at minimum | OTel `severityNumber` |
| --- | --- | --- | --- |
| `all` | `ALL` (0) | everything published | 1–21 by level |
| `finest` | `FINEST` (300) | FINEST and above | 1 (TRACE) |
| `finer` | `FINER` (400) | FINER and above | 5 (DEBUG) |
| `fine` | `FINE` (500) | FINE and above | 5 (DEBUG) |
| `config` | `CONFIG` (700) | CONFIG and above | 9 (INFO) |
| `info` | `INFO` (800) | INFO and above | 9 (INFO) |
| `warning` | `WARNING` (900) | WARNING, SEVERE, SHOUT | 13 (WARN) |
| `severe` | `SEVERE` (1000) | SEVERE, SHOUT | 17 (ERROR) |
| `shout` | `SHOUT` (1200) | SHOUT only | 21 (FATAL) |
| `off` | `OFF` (2000) | effectively nothing | — |

Sources: [zuraffa.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/zuraffa.dart#L742-L753), [zuraffa.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/zuraffa.dart#L834-L856), [level.dart](../../.pub-cache/hosted/pub.dev/logging-1.3.0/lib/src/level.dart#L27-L54), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L387-L397)

Two subtleties follow from the table. First, the mapping is many-to-one on the wire: `FINE` and `FINER` both surface as `severityNumber` 5, and `CONFIG` and `INFO` both as 9, so a dashboard cannot distinguish them — only `severityText` (the Dart level name) preserves the distinction. Second, `off` does not unsubscribe; it sets the threshold above every real level, which means the subscription and flush timer stay alive. That is the cheapest way to keep the wiring in place while muting export in a specific build.

Sources: [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L329-L341), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L119-L135)

One asymmetry is worth knowing before you tune the threshold downward: the self-recursion filter matches only the exact name `'OtelLogExporter'`. The tracer's own diagnostics are emitted on `Logger('OtelTracer')` at `WARNING`, so with `remoteLogLevel: warning` or lower, this package's internal failure messages become log records and are exported alongside your application's logs. The health logger name is deliberately `'OtelLogExporterHealth'` for the mirror-image reason — so the recovery summary is *not* swallowed by that same filter.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L83-L83), [otel_tracer.dart](lib/src/otel_tracer.dart#L192-L213), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L16-L21)

## Record to OTLP JSON

Every exported record is converted by `_buildOtlpPayload` into the OTLP/HTTP JSON envelope: one `resourceLogs` entry carrying `service.name`, one `scopeLogs` entry named after `instrumentationName` (default `'zuraffa-log-exporter'`), and the batch as `logRecords`. Each record maps `timeUnixNano` (microseconds × 1000), `severityNumber`, `severityText`, `body.stringValue` from the message, and a `logger.name` attribute; when the record carries an error it adds `exception.message` and `exception.type`, and when it carries a stack trace it adds `exception.stacktrace`.

Sources: [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L329-L385)

Those three `exception.*` keys are the contract the capture funnel depends on, and they are asserted end-to-end in this repository's tests against a fake collector that records every POST body and answers `202` with an OTLP partial-success body. The assertion walks `resourceLogs → scopeLogs → logRecords`, keeps records whose `severityText` is `SEVERE`, and checks that `exception.type` contains the error type, `exception.message` contains the message, and `exception.stacktrace` is present.

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L25-L71), [global_error_capture_test.dart](test/global_error_capture_test.dart#L137-L163)

## The Primary Producer: The Capture Funnel

The reason this pipeline exists at all is the uncaught-error funnel. `installGlobalErrorCapture` forks the current zone with a `handleUncaughtError` specification, and the handler logs at `SEVERE` on a dedicated `Logger('ZuraffaErrorCapture')` before optionally re-reporting the error as an `UnknownFailure` through `FailureReporterRegistry`. That single `severe` call is the whole log-side integration: no new export path, no second client, no additional configuration — the record simply appears on `Logger.root.onRecord` and the already-registered exporter takes it.

Sources: [facade.dart](lib/src/facade.dart#L104-L119), [facade.dart](lib/src/facade.dart#L131-L145)

```mermaid
sequenceDiagram
    participant Z as Zone handler
    participant CL as Logger('ZuraffaErrorCapture')
    participant RT as Logger.root
    participant OE as OtelLogExporter
    participant CB as Collector
    Z->>CL: severe('Uncaught error', error, stack)
    CL->>RT: onRecord (if root level allows)
    RT->>OE: record.level >= remoteLogLevel
    OE->>OE: _enqueue → _queue
    OE->>CB: POST /v1/logs (batched)
    Z->>Z: reportFailure(UnknownFailure) → failure.* span
```

This is why the boot order documented in [Boot Ordering for a Flutter App Inside the Capture Zone](7-boot-ordering-for-a-flutter-app-inside-the-capture-zone) treats `exportLogs: true` as a hard prerequisite rather than an enhancement: the capture path is armed independently, but its log output is discarded unless the exporter was registered first. The failure mode is silence, not an error.

Sources: [facade.dart](lib/src/facade.dart#L17-L24), [README.md](README.md#L139-L163)

The test suite makes the substitution explicit: rather than letting `enableOtelReporting` build an exporter with its own `http.Client`, it registers an `OtelLogExporter` pointed at the same collector shape but wired to a stub transport, with a 20 ms flush interval instead of the 5 s production default. The capture path under test is byte-identical either way, which is the practical demonstration that the pipeline is transport-agnostic.

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L98-L129)

## Tuning and Troubleshooting

| Symptom | Most likely cause | Check / fix |
| --- | --- | --- |
| Spans arrive, no logs at all | `exportLogs` left at its default `false` | Pass `exportLogs: true` to `enableOtelReporting` |
| Logs stopped after an environment change | `Zuraffa.disableLogging()` set root level to `OFF` (stage 1 gate) | Re-enable logging, or set root level explicitly |
| Nothing below a certain severity is exported | `remoteLogLevel` threshold (stage 2 gate) | Lower it, e.g. `ZuraffaLogLevel.info` |
| Too many records shipped | `remoteLogLevel` too permissive, or `OtelTracer` warnings included | Raise to `severe` / `shout` |
| Internal tracer warnings appear in logs | Only `'OtelLogExporter'` is recursion-filtered | Expected at `warning`; raise the threshold |
| Records arrive with wrong severity in the UI | `FINE`/`FINER` and `CONFIG`/`INFO` collapse to one `severityNumber` | Read `severityText`, not the number |
| Logs land at an unexpected path | Base endpoint already ended in `/v1/traces` | Path is rewritten to `/v1/logs` automatically |

Sources: [facade.dart](lib/src/facade.dart#L43-L76), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L87-L135), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L387-L397)

## Where to Go Next

The log path's runtime behaviour — batch sizing, the bounded pending queue, exponential backoff, the recovery summary record, and the dispose-time final flush — is documented in [Retry Policies, Queue Bounds, and Dispose-Time Flush Guarantees](22-retry-policies-queue-bounds-and-dispose-time-flush-guarantees). For the full parameter surface of the call that registers this exporter, see [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting); for why the exporter sits in core while its constructor call sits here, see [Why This Package Exists: Seam Ownership in Core Versus Companion](12-why-this-package-exists-seam-ownership-in-core-versus-companion). The producer side of these records is covered by [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture), and the attribute keys shared with the span path are catalogued in [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions).