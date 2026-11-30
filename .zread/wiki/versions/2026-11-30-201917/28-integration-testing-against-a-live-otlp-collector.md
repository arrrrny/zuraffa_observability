Verifying telemetry against an in-memory exporter proves that spans are constructed with the right names, statuses, and attributes, but it cannot prove that the full production transport stack—`FailureReporterRegistry`, `BatchSpanProcessor`, `OtlpHttpSpanExporter`, and the OTLP/HTTP wire protocol—actually delivers payloads over the network to an OpenTelemetry collector. The `zuraffa_observability` repository addresses this gap with a dedicated integration suite in `test/otel_integration_test.dart`, isolated behind `@Tags(['integration', 'slow'])` so standard CI runs remain hermetic while advanced developers can exercise the live HTTP export path against a local Docker collector on demand.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L1-L24), [ci.yml](.github/workflows/ci.yml#L32-L40)

## Tag Isolation and Why Standard CI Skips the Live Collector

The integration suite is annotated at the library level with `@Tags(['integration', 'slow'])`, which classifies every test in `test/otel_integration_test.dart` as a slow, network-dependent integration check. Because GitHub Actions executes `dart test` without `--tags=integration` (and `scripts/local_ci.sh` parses and runs that exact workflow step locally), neither cloud CI nor local pre-commit gates attempt to contact `http://localhost:4318/v1/traces`. To run the live integration suite, an operator starts an OTLP-compatible collector (such as Jaeger, Grafana Alloy, OpenTelemetry Collector, or SigNoz) listening on port `4318` and invokes `dart test --tags=integration test/otel_integration_test.dart`.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L1-L12), [ci.yml](.github/workflows/ci.yml#L38-L39), [local_ci.sh](scripts/local_ci.sh#L1-L24)

```mermaid
flowchart TD
    Dev["Developer / CI Runner"] --> Cmd{"Command Executed"}
    Cmd -->|"dart test (or ./scripts/local_ci.sh)"| Unit["Standard Unit & Seam Suites<br/>(OtelAdapter / SimpleSpanProcessor)"]
    Unit --> Pass1["Green Gate — No Docker Collector Required"]
    Cmd -->|"dart test --tags=integration"| Int["Integration Suite<br/>test/otel_integration_test.dart"]
    Int --> HTTP["Live OTLP/HTTP POST<br/>http://localhost:4318/v1/traces"]
    HTTP --> Collector["Local Docker OTLP Collector"]
    Collector -->|"202 Accepted"| Pass2["End-to-End Export Verified"]
    Collector -.->|"Collector Unreachable (Port 19999)"| Res["Graceful Degradation & Retry Verification"]
```

## Deterministic Flush Control and Registry Reset Discipline

Every test in the `OtelFailureReporter integration` group configures `FailureReporterRegistry.instance` with two deliberate overrides: `flushInterval: const Duration(hours: 1)` and `retryPolicy: const NoRetryPolicy()` (except the dedicated retry test). Setting `flushInterval` to one hour suppresses the background periodic timer inside core's `FailureReportQueue`, ensuring that spans are exported only when the test explicitly awaits `registry.flush()`. Both `setUp` and `tearDown` call `await registry.reset()`, clearing any registered reporters and queue state from prior test cases so that each scenario starts from a clean registry.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L14-L31), [otel_integration_test.dart](test/otel_integration_test.dart#L53-L64)

| Configuration Element | Value in Integration Suite | Architectural Purpose |
| --- | --- | --- |
| `@Tags(...)` | `['integration', 'slow']` | Excludes live network tests from default `dart test` and `local_ci.sh` runs |
| `collectorEndpoint` | `http://localhost:4318/v1/traces` | Standard OTLP/HTTP traces endpoint on a local Docker collector |
| `flushInterval` | `Duration(hours: 1)` | Disables automatic timer flushes so `registry.flush()` is deterministic |
| `retryPolicy` (default) | `NoRetryPolicy()` | Prevents long backoff waits during normal export tests |
| `setUp` / `tearDown` | `await registry.reset()` | Isolates `FailureReporterRegistry` state across test cases |

## The Six Live Collector Verification Scenarios

The integration suite validates six distinct aspects of the production observability pipeline, progressing from single-span delivery and multi-type batching to automatic `UseCase` interception, network failure resilience, retry execution, and facade-level bootstrapping.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L26-L205)

```mermaid
flowchart LR
    subgraph Direct["Direct Registry API (Tests 1–5)"]
        T1["1. Single ServerFailure<br/>(Status 500)"]
        T2["2. Batch of 8 Failure Types<br/>(Server, Network, Validation,<br/>NotFound, Unauthorized,<br/>Timeout, Cache, Unknown)"]
        T3["3. UseCase Auto-Report<br/>(_AlwaysFailsUseCase)"]
        T4["4. Collector Down<br/>(Port 19999 + NoRetryPolicy)"]
        T5["5. Retry Policy<br/>(Port 19999 + FixedInterval 100ms)"]
    end
    subgraph Facade["Facade Convenience API (Test 6)"]
        T6["6. enableOtelReporting<br/>+ flush + dispose"]
    end
    T1 --> Flush["await registry.flush()"]
    T2 --> Flush
    T3 --> Flush
    T4 --> Flush
    T5 --> Flush
    T6 --> FacadeFlush["await Zuraffa.flushFailureReports()<br/>await Zuraffa.disposeFailureReporters()"]
```

### 1. Single `ServerFailure` Span Export

The baseline scenario registers an `OtelFailureReporter` targeting `http://localhost:4318/v1/traces` under `serviceName: 'zuraffa-integration-test'`, reports a single `ServerFailure` with `statusCode: 500` and a custom `test.name` attribute, and awaits `registry.flush()`. Reaching the end of the test without an unhandled exception proves that the collector accepted the OTLP/HTTP request.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L26-L51)

### 2. Mixed Batch Across the `AppFailure` Hierarchy

To verify batch serialization and per-subtype attribute enrichment over the wire, the second test constructs a list of eight different `AppFailure` subtypes—`ServerFailure`, `NetworkFailure`, `ValidationFailure`, `NotFoundFailure`, `UnauthorizedFailure`, `TimeoutFailure`, `CacheFailure`, and `UnknownFailure`—and reports them in sequence before a single `await registry.flush()`. Each failure is indexed via `test.failure_index` so the resulting `failure.*` spans can be correlated in the collector backend.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L53-L104), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L122-L186)

### 3. Automatic `UseCase` Failure Funneling

The third test defines `_AlwaysFailsUseCase extends UseCase<String, String>`, whose `execute` method throws `ServerFailure('UseCase integration test failure', statusCode: 500)`. When invoked via `await useCase('trigger')`, core's `UseCase` runner catches the failure, returns a failure `Result` (`result.isFailure == true`), and automatically enqueues the failure into `FailureReporterRegistry`. Flushing the registry verifies that the hook-free `UseCase` error funnel reaches the live collector without manual `reportFailure` calls.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L106-L130), [otel_integration_test.dart](test/otel_integration_test.dart#L207-L213)

### 4. Graceful Handling of an Unreachable Collector (`NoRetryPolicy`)

Observability is a cross-cutting concern that must never crash business logic when the telemetry backend is down. The fourth test points `OtelFailureReporter` at an unused port (`http://localhost:19999/v1/traces`) with `NoRetryPolicy`, reports a `ServerFailure`, and awaits `registry.flush()`. Because the failure queue and dartastic span processor wrap export errors internally, the test completes cleanly without throwing.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L132-L155), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L260-L292)

### 5. Retry Policy Execution Under Collector Outage

The fifth test configures `FixedIntervalRetryPolicy(interval: Duration(milliseconds: 100), maxRetries: 2)` against the unreachable endpoint `http://localhost:19999/v1/traces` and reports a `NetworkFailure`. Awaiting `registry.flush()` exercises the retry loop inside `FailureReportQueue` end-to-end, verifying that the queue attempts recovery at fixed intervals and terminates gracefully after exhausting `maxRetries`.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L157-L183)

### 6. End-to-End Facade Convenience API and Dispose Flush

The final test validates the public entry point `ZuraffaObservability.enableOtelReporting(...)`, which constructs `OtelFailureReporter` and registers it via `Zuraffa.addFailureReporter`. After reporting a `ServerFailure` (`statusCode: 422`), the test invokes `await Zuraffa.flushFailureReports()` followed by `await Zuraffa.disposeFailureReporters()`, verifying both explicit flushing and the layered dispose sequence that drains the `BatchSpanProcessor` prior to shutdown.

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L185-L203), [facade.dart](lib/src/facade.dart#L43-L76)

## Positioning Across the Three Verification Tiers

The repository employs three distinct verification strategies depending on whether a test needs in-memory span assertions, raw OTLP payload inspection, or full network transport verification. Understanding when to use each tier prevents unnecessary Docker dependencies in unit tests while preserving end-to-end confidence before deployment.

Sources: [otel_adapter_test.dart](test/otel_adapter_test.dart#L16-L40), [global_error_capture_test.dart](test/global_error_capture_test.dart#L25-L45), [otel_integration_test.dart](test/otel_integration_test.dart#L10-L51)

| Verification Tier | Primary File(s) | SDK Processor & Transport | External Dependency | What It Proves |
| --- | --- | --- | --- | --- |
| **In-Memory Capture** | `test/otel_adapter_test.dart`, `test/telemetry_hook_test.dart`, `test/test_capture_seam_test.dart` | `SimpleSpanProcessor` + `OtelAdapter` | None | Exact `SpanSnapshot` names, statuses, and attribute maps |
| **Local HTTP Capture** | `test/global_error_capture_test.dart` | `OtelLogExporter` + injected `_CapturingClient` (`http.BaseClient`) + `_CapturingFailureReporter` | None | Raw OTLP JSON structure and registry-level failure reports |
| **Live Collector Integration** | `test/otel_integration_test.dart` | `BatchSpanProcessor` + `OtlpHttpSpanExporter` over real TCP/IP | Docker OTLP collector on `localhost:4318` | End-to-end network delivery, batching, and outage resilience |

## Troubleshooting Guide

| Symptom | Root Cause | Resolution |
| --- | --- | --- |
| Tests hang or fail to connect on `localhost:4318` | No OTLP collector is running on the host machine | Start an OTLP collector container (e.g. `otel/opentelemetry-collector` or Jaeger) mapping port `4318` |
| Spans do not appear in the collector UI after tests finish | `BatchSpanProcessor` buffered spans were not flushed, or `serviceName` filter is active | Verify `registry.flush()` / `Zuraffa.disposeFailureReporters()` ran and query `service.name == 'zuraffa-integration-test'` |
| `StateError` when running multiple reporter registrations | `OTel.initialize` is a process-wide singleton in dartastic | Rely on `OtelFailureReporter.initialize` catching `StateError` to reuse the active global provider |
| Test suite runs unexpectedly slowly | `FixedIntervalRetryPolicy` test waits across retry intervals against port `19999` | Keep the suite tagged `@Tags(['integration', 'slow'])` so `dart test` skips it by default |

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L1-L12), [otel_integration_test.dart](test/otel_integration_test.dart#L157-L183), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L110)

## Where to Go Next

Having examined how the live OTLP collector integration suite validates the complete transport stack, consult [Public API Surface and Re-Exported Value Types](29-public-api-surface-and-re-exported-value-types) for the complete public contract, or review [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions) for the exact attribute keys emitted onto exported spans. For the in-memory counterpart to live testing, see [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter) and [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton).