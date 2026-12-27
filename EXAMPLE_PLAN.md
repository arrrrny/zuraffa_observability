---
schema_version: 1
repo: arrrrny/zuraffa_observability
layout: single-dart
primary_package: zuraffa_observability@8.0.0-dev.66
generated_from_commit: 41a5a4c
existing_example_status: missing
packages:
  - name: zuraffa_observability
    path: .
    kind: dart
    example_dir: example
    entrypoint: example/bin/zuraffa_observability_example.dart
total_requirements: 8
---

# Example Plan — zuraffa_observability

## 1. Package Mission, Ecosystem Role & Repo Rules

- **Mission**: OpenTelemetry capability facade for Zuraffa v8 — sealed OTel re-exports, tracer/adapter/failure-reporter wiring, causal scraper telemetry with `ZfaCostLedger` cost snapshots, strict redaction, OTLP HTTP exporters (`/v1/traces`, `/v1/metrics`, `/v1/logs`), `ZfaFlightRecorder` incident-bundle upload, and in-memory test capture.
- **Ecosystem role**: Optional companion package built over `zuraffa_core` (`^8.0.0-dev.51`), `dartastic_opentelemetry` (`^1.1.0-beta.17`), `http` (`^1.6.0`), and `logging` (`^1.3.0`). Consumers MUST import `package:zuraffa_observability/zuraffa_observability.dart` and never import `dartastic_opentelemetry` directly.
- **Package & barrel inventory**:
  - Package name (`pubspec.yaml`): `zuraffa_observability` (`8.0.0-dev.66`, Dart SDK `^3.14.0`).
  - Public barrel:
    - `lib/zuraffa_observability.dart` (`package:zuraffa_observability/zuraffa_observability.dart`) — 57 total package symbols (57 primary, 0 Zorphy companions) **plus** 17 re-exported symbols from `package:dartastic_opentelemetry/dartastic_opentelemetry.dart` (`APISpan`, `APITracer`, `APITracerProvider`, `Attribute`, `Attributes`, `Context`, `ContextKey`, `OTel`, `SpanContext`, `SpanEvent`, `SpanId`, `SpanKind`, `SpanLink`, `SpanStatusCode`, `TraceFlags`, `TraceId`, `TraceState`).
  - CLI executables: none.
- **Mandatory repo rules** (from `AGENTS.md` and `~/.agents/AGENTS.md`):
  - Sealed facade rule: import ONLY `package:zuraffa_observability/zuraffa_observability.dart` for OTel types — never import `dartastic_opentelemetry` directly.
  - Typed failures only: classify errors via `classifyObservabilityFailure` and return `Result<T, AppFailure>` across ports.
  - Pure-Dart example note: `example/README.md` documents Flutter `installGlobalErrorCapture()` + `WidgetsFlutterBinding.ensureInitialized()` zone-ordering rule; this package itself is pure Dart (no Flutter dep), so the pure-Dart CLI example exercises `installGlobalErrorCapture` inside standard Dart `Zone`s.
  - Misfire rule: stop on the first misfire, report it to the owning repo, apply a minimal isolated workaround with a link comment, and log it in Section 6.
  - Test concurrency guard: run `dart test -j 2`; run `scripts/local_ci.sh` or `dart analyze --fatal-infos` + `dart format --output=none --set-exit-if-changed .`.
  - Spelling rule: GitHub owner is `arrrrny` (exactly four `r`s).

## 2. Current Example Audit & Pub.dev Compliance Gap

`example/` currently contains only a snippet `example/README.md` with zero Dart source files and no `example/pubspec.yaml`.

| Check | Current State | Required Target | Gap? |
| ----- | ------------- | --------------- | ---- |
| Example directory location | `example/` exists at package root | Pub.dev-discoverable `example/` inside `zuraffa_observability` | No |
| `example/pubspec.yaml` | Missing | `publish_to: none` + `zuraffa_observability: { path: ../ }` dependency | Yes |
| `example/README.md` | Snippet only (includes Flutter zone note) | Full feature × surface × assertion table + run commands | Yes |
| Entrypoint (`example/bin/zuraffa_observability_example.dart`) | Missing (0 Dart files, 0 lines) | Self-verifying runnable demo exiting non-zero on failure | Yes |
| Headless verification test | Not required (pure Dart package; CLI entrypoint self-verifies) | Optional parity or `dart run` self-verifying exit code 0 | No |
| Primary API coverage | `0 / 57` package symbols (+ `0 / 17` OTel re-exports) | 100% of primary symbols + OTel facade re-exports | Yes |

## 3. Execution & Verification Harness

Exact commands `package-example-build` must run offline and deterministically:

```bash
cd example
# 1. Resolve local path dependencies
dart pub get

# 2. Format & static analysis
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos

# 3. Run self-verifying example
dart run
```

- **Exit-code & output contract**: Prints `[PASS] REQ-XX: <title>` for each requirement, `[WORKAROUND arrrrny/<repo>#N]` or `[BLOCKED arrrrny/<repo>#N]` if an issue was filed, and ends with `ALL CHECKS PASSED` (exit 0). Any unexpected assertion failure exits non-zero.
- **Offline determinism strategy**: Use `initializeOtelForCapture()` + `SimulationSpanCapture` and `InMemoryTelemetrySpanExporter` for in-memory span verification, plus an ephemeral loopback `HttpServer.bind(InternetAddress.loopbackIPv4, 0)` capturing OTLP JSON payloads on `/v1/traces`, `/v1/metrics`, and `/v1/logs` (returning 200 OK, 429/500 for retry testing). Never send telemetry to any external collector URL. Close the loopback server in `finally`.

## 4. Exhaustive Requirements Matrix

| ID | Package / Barrel | Feature Area | Public Surface | Core Assertions | Status |
| -- | ---------------- | ------------ | -------------- | --------------- | ------ |
| REQ-01 | `zuraffa_observability` / `zuraffa_observability.dart` | Facade, Module & Sealed OTel Re-exports | `ZuraffaObservability`, `ObservabilityModule`, `classifyObservabilityFailure`, `ObservabilityPort` + 17 `dartastic_opentelemetry` re-exports | Facade init/capture zone, module lifecycle, failure classification, all 17 re-exported OTel types accessible with zero direct OTel import | PENDING |
| REQ-02 | `zuraffa_observability` / `zuraffa_observability.dart` | Tracer, Adapter, Reporter & Capture | `OtelAdapter`, `OtelFailureReporter`, `OtelTracer`, `otelTracerProvider`, `initializeOtelForCapture`, `SimulationSpanCapture`, `SpanSnapshot`, `TelemetrySpan`, `TraceObserver`, `NoOpTraceObserver` | Nested spans, attributes, error recording, `SimulationSpanCapture` assertions, `NoOpTraceObserver` safety | PENDING |
| REQ-03 | `zuraffa_observability` / `zuraffa_observability.dart` | Port Seams & Concrete Adapters | `FailureReportingPort`, `SpanExportPort`, `LogExportPort`, `IncidentBundleUploadPort`, `RegistryFailureReportingPort`, `ExporterSpanExportPort`, `OtelLogExportPort`, `ExporterIncidentBundleUploadPort`, `PortFailureReporter` | Every port interface wired to its concrete adapter and verified end-to-end with typed `Result` | PENDING |
| REQ-04 | `zuraffa_observability` / `zuraffa_observability.dart` | Failure Queue, Store, Registry & Retry | `FailureReport`, `FailureReporter`, `FailureReportQueue`, `FailureReportStore`, `FailureReporterRegistry`, `ReportRetryPolicy`, `ExponentialBackoffRetryPolicy`, `FixedIntervalRetryPolicy`, `NoRetryPolicy` | Enqueue/flush/retry/drop behavior across all 3 retry policies, registry fan-out & store persistence | PENDING |
| REQ-05 | `zuraffa_observability` / `zuraffa_observability.dart` | OTLP HTTP Exporters & Flight Recorder | `OtelLogExporter`, `ZuraffaLogLevel`, `OtlpTelemetryExporter`, `OtlpIncidentBundleExporter`, `IncidentBundleExporter`, `FlightRecorderUploader` | Loopback `/v1/traces`, `/v1/metrics`, `/v1/logs` JSON schema assertions, log levels, crash-bundle upload & 500 failure handling | PENDING |
| REQ-06 | `zuraffa_observability` / `zuraffa_observability.dart` | v8 Scraper Telemetry & Cost | `ZfaCostSnapshot`, `ScraperFailureKind`, `ScraperFailure`, `ScraperTelemetry`, `TelemetrySpanExporter`, `InMemoryTelemetrySpanExporter`, `SellerChannel`, `PageType`, `CacheResult`, `Freshness`, `RetryAttempt` | Causal span hierarchy, exactly-once `ZfaCostSnapshot`, dimensions, failure taxonomy, in-memory exporter | PENDING |
| REQ-07 | `zuraffa_observability` / `zuraffa_observability.dart` | Middleware & Redaction Policy | `OtelTelemetryMiddleware`, `RedactionTrustPolicy`, `TelemetryRedaction` | Middleware traces use-case success/failure; sensitive tokens/emails/cookies/headers redacted per trust policy | PENDING |
| REQ-08 | `zuraffa_observability` / `zuraffa_observability.dart` | ZikZak Telemetry Fixture | `ZikZakPrice`, `ZikZakCacheEntry`, `ZikZakTelemetryStep`, `ZikZakTelemetryFixture`, `runZikZakPriceHydration` | End-to-end hydration run produces expected causal spans, cache freshness tags, and cost snapshots | PENDING |

### REQ-01: `ZuraffaObservability` Facade, `ObservabilityModule` & Sealed OTel Re-Exports

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `ZuraffaObservability`, `ObservabilityModule`, `classifyObservabilityFailure`, `ObservabilityPort`, plus all 17 re-exported `dartastic_opentelemetry` symbols (`APISpan`, `APITracer`, `APITracerProvider`, `Attribute`, `Attributes`, `Context`, `ContextKey`, `OTel`, `SpanContext`, `SpanEvent`, `SpanId`, `SpanKind`, `SpanLink`, `SpanStatusCode`, `TraceFlags`, `TraceId`, `TraceState`)
- **Scenario to Implement**: Configure and start `ObservabilityModule` with `ZfaContext.root()`, initialize `ZuraffaObservability.init(...)`, test `installGlobalErrorCapture(...)` inside a Dart zone without touching Flutter, classify sample exceptions via `classifyObservabilityFailure`, and reference all 17 re-exported OTel symbols solely through `package:zuraffa_observability/zuraffa_observability.dart`.
- **Assertions Required**:
  - `example/pubspec.yaml` does NOT list `dartastic_opentelemetry` as a direct dependency; all 17 OTel types resolve from the sealed facade.
  - `ObservabilityModule` starts and stops idempotently returning `Ok`.
  - `classifyObservabilityFailure` maps errors to typed `AppFailure` values without rethrowing.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe calling `ZuraffaObservability.init` twice (re-init idempotency) and stopping `ObservabilityModule` twice.

### REQ-02: OpenTelemetry Adapter, Tracer, Failure Reporter & Simulation Capture

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `OtelAdapter`, `OtelFailureReporter`, `OtelTracer`, `otelTracerProvider`, `initializeOtelForCapture`, `SimulationSpanCapture`, `SpanSnapshot`, `TelemetrySpan`, `TraceObserver`, `NoOpTraceObserver`
- **Scenario to Implement**: Call `initializeOtelForCapture()`, access `otelTracerProvider` and `OtelTracer`, wire `OtelAdapter` and `OtelFailureReporter`, create parent/child spans with attributes/events/error status, capture snapshots via `SimulationSpanCapture` (`SpanSnapshot`), exercise `TelemetrySpan` lifecycle, and compare `TraceObserver` vs `NoOpTraceObserver`.
- **Assertions Required**:
  - `SimulationSpanCapture` captures parent and child `SpanSnapshot`s with expected names, attributes, statuses, and trace/span IDs.
  - `OtelFailureReporter` records failure details onto the active span without throwing.
  - `NoOpTraceObserver` silently accepts all callbacks with zero side effects.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe recording an `AppFailure` when no active span exists (must not crash).

### REQ-03: Port Seams & Concrete Adapters

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `FailureReportingPort`, `SpanExportPort`, `LogExportPort`, `IncidentBundleUploadPort`, `RegistryFailureReportingPort`, `ExporterSpanExportPort`, `OtelLogExportPort`, `ExporterIncidentBundleUploadPort`, `PortFailureReporter`
- **Scenario to Implement**: Instantiate each concrete adapter (`RegistryFailureReportingPort`, `ExporterSpanExportPort`, `OtelLogExportPort`, `ExporterIncidentBundleUploadPort`, `PortFailureReporter`) behind its corresponding port seam (`FailureReportingPort`, `SpanExportPort`, `LogExportPort`, `IncidentBundleUploadPort`) backed by in-memory/loopback exporters and invoke every port method with `ZfaContext.root()`.
- **Assertions Required**:
  - Every concrete adapter satisfies its port contract returning `Result<..., AppFailure>`.
  - `PortFailureReporter` delegates failure reports through `FailureReportingPort` cleanly.
  - Underlying exporter failures convert to `Err(AppFailure)` instead of throwing raw exceptions.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `ExporterIncidentBundleUploadPort` when the exporter rejects an upload (HTTP 500 on loopback) to confirm typed `Err`.

### REQ-04: Failure Report Queue, Store, Registry & Retry Policies

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `FailureReport`, `FailureReporter`, `FailureReportQueue`, `FailureReportStore`, `FailureReporterRegistry`, `ReportRetryPolicy`, `ExponentialBackoffRetryPolicy`, `FixedIntervalRetryPolicy`, `NoRetryPolicy`
- **Scenario to Implement**: Register custom `FailureReporter`s inside `FailureReporterRegistry`; construct `FailureReport` records; enqueue and flush via `FailureReportQueue` backed by an in-memory `FailureReportStore`; test all 3 `ReportRetryPolicy` implementations (`ExponentialBackoffRetryPolicy`, `FixedIntervalRetryPolicy`, `NoRetryPolicy`) with transient failures and exhaustion.
- **Assertions Required**:
  - `FailureReporterRegistry` fans out reports to all registered reporters, isolating a failing reporter from others.
  - `ExponentialBackoffRetryPolicy` increases delays monotonically up to cap; `FixedIntervalRetryPolicy` keeps constant delay; `NoRetryPolicy` stops after attempt 1.
  - `FailureReportQueue` persists failed items in `FailureReportStore` and removes delivered items on flush success.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe queue behavior on empty flush and exceeding max retry attempts.

### REQ-05: OTLP HTTP Exporters & Flight Recorder Upload

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `OtelLogExporter`, `ZuraffaLogLevel`, `OtlpTelemetryExporter`, `OtlpIncidentBundleExporter`, `IncidentBundleExporter`, `FlightRecorderUploader`
- **Scenario to Implement**: Bind an ephemeral loopback `HttpServer` recording POST bodies on `/v1/traces`, `/v1/metrics`, and `/v1/logs`. Export spans + duration metrics with `OtlpTelemetryExporter`, logs across `ZuraffaLogLevel` values with `OtelLogExporter`, and a `ZfaFlightRecorder` crash bundle (`.zfa.trace.json`) via `OtlpIncidentBundleExporter` (`IncidentBundleExporter`) and `FlightRecorderUploader`. Then return HTTP 500 to verify non-throwing error handling.
- **Assertions Required**:
  - `/v1/traces` receives valid OTLP JSON containing exported span names, trace/span IDs, and attributes.
  - `/v1/metrics` receives per-operation duration metrics.
  - `/v1/logs` receives structured log records with `ZuraffaLogLevel` and incident-bundle schema/version/count/failure attributes.
  - HTTP 500 from loopback server results in graceful failure reporting without crashing.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `OtlpTelemetryExporter` with an empty span batch (should skip network POST or succeed cleanly).

### REQ-06: v8 Scraper Telemetry, Cost Snapshots & Failure Taxonomy

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `ZfaCostSnapshot`, `ScraperFailureKind`, `ScraperFailure`, `ScraperTelemetry`, `TelemetrySpanExporter`, `InMemoryTelemetrySpanExporter`, `SellerChannel`, `PageType`, `CacheResult`, `Freshness`, `RetryAttempt`
- **Scenario to Implement**: Wire `ScraperTelemetry` to `InMemoryTelemetrySpanExporter` (implementing `TelemetrySpanExporter`). Emit nested onion spans covering `SellerChannel`, `PageType`, `CacheResult`, `Freshness`, and `RetryAttempt`; record a `ScraperFailure` with `ScraperFailureKind`; verify `ZfaCostSnapshot` exactly-once cost accounting.
- **Assertions Required**:
  - Causal parent/child relationships match the scraper onion stages.
  - `InMemoryTelemetrySpanExporter` captures every emitted span with dimension attributes.
  - `ZfaCostSnapshot` sums costs strictly once even across retried attempts.
  - `ScraperFailure` maps cleanly across `ScraperFailureKind` values.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe double-recording cost on a retried span to verify exactly-once invariant.

### REQ-07: Telemetry Middleware & Redaction Trust Policy

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `OtelTelemetryMiddleware`, `RedactionTrustPolicy`, `TelemetryRedaction`
- **Scenario to Implement**: Wrap a fake `ZfaUseCase` execution (success and `AppFailure` paths) with `OtelTelemetryMiddleware` exporting to `InMemoryTelemetrySpanExporter`. Pass sensitive attributes (Bearer tokens, cookies, API keys, emails, query-string secrets) through `TelemetryRedaction` under distinct `RedactionTrustPolicy` levels.
- **Assertions Required**:
  - `OtelTelemetryMiddleware` records spans for both `Ok` and `Err(AppFailure)` outcomes without altering the return value.
  - `TelemetryRedaction` strips/masks sensitive fields according to `RedactionTrustPolicy` so zero raw secrets appear in exported spans.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe nested maps/lists and mixed-case header keys (`Authorization` vs `authorization`, `Set-Cookie`).

### REQ-08: End-to-End ZikZak Telemetry Fixture

- **Package & Barrel(s)**: `zuraffa_observability` — `package:zuraffa_observability/zuraffa_observability.dart`
- **Target Example File(s)**: `example/bin/zuraffa_observability_example.dart`
- **Public Surface Covered**: `ZikZakPrice`, `ZikZakCacheEntry`, `ZikZakTelemetryStep`, `ZikZakTelemetryFixture`, `runZikZakPriceHydration`
- **Scenario to Implement**: Build a `ZikZakTelemetryFixture` populated with `ZikZakPrice`, `ZikZakCacheEntry`, and `ZikZakTelemetryStep` entries and execute `runZikZakPriceHydration` against `InMemoryTelemetrySpanExporter`.
- **Assertions Required**:
  - `runZikZakPriceHydration` completes deterministically offline and emits the expected sequence of causal spans, freshness labels, and cost snapshots.
  - Final hydrated `ZikZakPrice` matches fixture data.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe fixture run with a cache-miss + retry step to verify retry counter and failure tags on the emitted span.

## 5. Public API Coverage Accounting

| Package | Barrel | Total Symbols | Primary Symbols | Zorphy Companions (Parents) | Covered by REQs | Unaccounted |
| ------- | ------ | ------------- | --------------- | --------------------------- | --------------- | ----------- |
| `zuraffa_observability` | `zuraffa_observability.dart` | `57` *(+17 OTel re-exports)* | `57` *(+17)* | `0 (0)` | `REQ-01..REQ-08` | `0` |

*Re-exported `dartastic_opentelemetry` facade symbols (17, covered in `REQ-01`): `APISpan`, `APITracer`, `APITracerProvider`, `Attribute`, `Attributes`, `Context`, `ContextKey`, `OTel`, `SpanContext`, `SpanEvent`, `SpanId`, `SpanKind`, `SpanLink`, `SpanStatusCode`, `TraceFlags`, `TraceId`, `TraceState`.*

## 6. Gap & Workaround Log

Appended in real time by `package-example-build` whenever a real package or ecosystem misfire is discovered and filed via `/oracle-create-issue`.

| Req ID | Owning Repo | Misfire Summary | Issue (`/oracle-create-issue`) | Workaround / Status |
| ------ | ----------- | --------------- | ------------------------------ | ------------------- |
