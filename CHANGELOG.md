## 8.0.0-dev.82 - 2027-01-02

- Lockstep 8.0.0-dev.82 release: `zorphy`/`zorphy_annotation ^5.0.1`, `zuraffa_core ^8.0.0-dev.82`, `zuraffa_ci ^1.5.16`, `zuraffa_mutation_gate ^0.20.7`, `zuraffa_mutation_test ^2.0.13`, Dart `^3.14.0`.

## 8.0.0-dev.72 - 2026-12-30

Release 8.0.0-dev.72: core/codegen 8.0.0-dev.72, zorphy 3.11.8, zuraffa_ci 1.5.13, mutation_test 2.0.11, mutation_gate 0.20.2

## 8.0.0-dev.70 - 2026-12-28

Mono-version alignment to 8.0.0-dev.70 (zuraffa_core ^8.0.0-dev.70, zorphy 3.11.7, zuraffa_ci 1.5.12, mutation_gate 0.20.1, mutation_test 2.0.9).

## 8.0.0-dev.66 - 2026-12-25

8.0.0-dev.66 train line (core/codegen/zuraffa/flutter dev.66), zorphy 3.11.4, mutation_gate 0.19.0, mutation_test 2.0.7, zuraffa_ci 1.5.8.

## 8.0.0-dev.63 - 2026-12-23

dev.63 release: zorphy 3.11.2, zuraffa_ci 1.5.7, mutation_test 2.0.5, mutation_gate 0.18.7

## 8.0.0-dev.61 - 2026-12-23

dev.61 release: zorphy 3.11.1, zuraffa_ci 1.5.5, mutation_test 2.0.4, mutation_gate 0.18.6

## 8.0.0-dev.60 - 2026-12-22

dev.60 release: zorphy 3.11.0, zuraffa_ci 1.5.4, mutation_test 2.0.3, mutation_gate 0.18.5

## 8.0.0-dev.59 - 2026-12-22

dev.59 release: zorphy 3.11.0, zuraffa_ci 1.5.4, mutation_test 2.0.3, mutation_gate 0.18.5

## 8.0.0-dev.58 - 2026-12-21

- Mono-version fleet alignment to 8.0.0-dev.58; internal dependencies refreshed; xml override 7.1.0.

## 8.0.0-dev.47 - 2026-12-17

8.0.0-dev.47: zorphy 3.9.6 line alignment

## 8.0.0-dev.46 - 2026-12-17

8.0.0-dev.46: carry the closed-upstream fix #2156 so locked consumers can proceed

## 8.0.0-dev.45 - 2026-12-17

Zuraffa 8.0.0-dev.45: zorphy ^3.9.5, zuraffa_core ^8.0.0-dev.45

## 8.0.0-dev.41 - 2026-12-16

- **8.0.0-dev.41**: first published release carrying the issue
  [#17](https://github.com/arrrrny/zuraffa_observability/issues/17)
  teardown/persistence fixes described in the 8.0.0-dev.40 entry below
  (8.0.0-dev.40 itself was never published), plus the crash-bundle upload.
  - `ZfaFlightRecorder` crash bundles can now be uploaded: the facade wires an
    `OtlpIncidentBundleExporter` behind the new `FlightRecorderUploader` seam
    through `ObservabilityPorts`, exporting the incident bundle over
    OTLP/HTTP (issue
    [#19](https://github.com/arrrrny/zuraffa_observability/issues/19)).
  - `zuraffa_core` floor stays `^8.0.0-dev.41`.

## 8.0.0-dev.40 - 2026-12-15

- **8.0.0-dev.40** (issue
  [#17](https://github.com/arrrrny/zuraffa_observability/issues/17)): the
  teardown and persistence fixes, plus the strict gate.
  - `ObservabilityModule.stop()` now disposes the failure registry instead of
    only flushing it, so the queue's periodic flush timer does not outlive the
    module, and the reaction observer is guarded so a stopped module exports
    no span.
  - `OtelLogExporter.dispose()` closes its HTTP client only when the exporter
    created it; a caller-injected client stays owned by the caller.
  - `FailureReportQueue.dispose()` marks the queue disposed first and awaits an
    in-flight flush instead of restarting it beside the active pass; the final
    pass makes one delivery attempt and keeps undelivered reports for
    persistence.
  - `FailureReportStore.save()` writes a sidecar and renames it into place, so
    a failed save leaves the previous file intact; `load()` restores the
    failure `code` as the code, not folded into the message.
  - `zuraffa_core` floor moves to `^8.0.0-dev.40` (`8.0.0-dev.34` is
    retracted), SDK to `^3.14.0`, and `analysis_options.yaml` includes
    `package:lints/recommended.yaml` with strict casts, inference and raw
    types.
  - Adds the committed `api.txt` public-surface golden, the
    `zuraffa_mutation_gate` scope, and a least-privilege, SHA-pinned CI
    workflow running format, `--fatal-infos` analyze, tests, the API golden
    check and the 100% mutation gate.
  - `OtlpTelemetryExporter` exports ended spans to an OTLP/HTTP collector as
    JSON spans (`/v1/traces`, with `spanId`/`parentSpanId`/`traceId` and a
    measured duration) plus one delta duration metric per operation
    (`/v1/metrics`). Requests are bounded by a configurable timeout, the
    capped queue reports its `droppedCount`, and `flush()`/`dispose()` no
    longer wedge or drop spans exported mid-teardown. `TelemetrySpan` now
    carries its OTLP identity (`spanId`, `parentSpanId`, `traceId`) minted
    from `Random.secure()` so it is unique across processes, and exposes its
    start/end times.

## 8.0.0-dev.33 - 2026-12-13

- **8.0.0-dev.33** (issue
  [#13](https://github.com/arrrrny/zuraffa_observability/issues/13)): migrate
  the package onto the Zuraffa v8 kernel.
  - `zuraffa_core: ^8.0.0-dev.34` replaces `zuraffa: 8.0.0-dev.1`. The issue
    names dev.33, but `ZfaModule`/`ZfaBootstrapBuilder` first ship in dev.34
    (verified against both published archives).
  - New `ObservabilityModule implements ZfaModule` (`id`, `dependsOn`,
    `registerDescriptors`, `configure`, `start`, idempotent `stop`) built from
    constructor-injected capability ports: `FailureReportingPort`,
    `SpanExportPort`, `LogExportPort`. Its `configure` registers the
    observability `FailureClassifier` and a passive reaction observer.
  - The telemetry seam (`TraceObserver`, `TelemetrySpan`, `ZfaCostSnapshot`,
    `ReportRetryPolicy` + policies, `FailureReport`/`FailureReporter`/
    `FailureReporterRegistry`, `OtelLogExporter`/`ZuraffaLogLevel`,
    `SpanSnapshot`/`SimulationSpanCapture`) now lives in this package under
    `lib/src/seam/`; `zuraffa_core` dropped it.
  - `ScraperTelemetry` parents spans to a session root seeded from
    `ZfaContext.traceId`/`spanId` and mirrors cost into `context.costLedger`
    (the kernel ledger has no input/output-token split, so the package keeps
    its own `ZfaCostSnapshot`).
  - `ZuraffaObservability` is an injectable instance; the static `Zuraffa`
    facade is gone.
  - Removed the v7 `ArtifactPublisher` wiring (no v8 counterpart).

## 8.0.0-dev.1 - 2026-11-30

- **8.0.0-dev.1** — the v8 scraper-observability line (issue
  [#9](https://github.com/arrrrny/zuraffa_observability/issues/9),
  `[OBS-V8-000]`). Moves the package onto `zuraffa: 8.0.0-dev.1` and connects
  the core v8 primitives — `TelemetrySpan` (causal chain) and `ZfaCostLedger`
  (self-counted cost) — to the scraper's onion stages.
  - New `lib/src/v8/` module:
    - `ScraperTelemetry` — opens a child `TelemetrySpan` per stage (intent,
      transport, parser, cache, artifact, UI-patch), tags it with redacted
      low-cardinality dimensions, and on the error path records the stable
      `ScraperFailure` taxonomy instead of the raw error. `recordCostOnce`
      meters cost **exactly once** per logical operation into the context's
      `ZfaCostLedger`; `retry` emits one span per attempt with a `retry.bucket`
      dimension.
    - `TelemetryRedaction` — the single redaction choke point: URLs are reduced
      to `scheme://host/path`, and credentials, cookies, order PII and raw page
      content become `[REDACTED]`.
    - `ScraperFailure` / `ScraperFailureKind` — a stable, low-cardinality
      failure taxonomy (`cancelled`, `timeout`, `retry`, `parser`, `network`,
      `offline`, `notFound`, `policy`, `storage`, `unknown`) with machine codes.
    - `InMemoryTelemetrySpanExporter` — the in-memory mock exporter for tests.
    - `ZikZakTelemetryFixture` + `runZikZakPriceHydration` — a real
      ZikZak-shaped fixture: a listing-cache hit emits **no** fetch span; an
      expired price emits **one** hydration span and **one** patch-commit
      receipt; an offline stale read serves the stale price and records the
      offline failure.
  - **Breaking (major dev bump):** the v7 `Hook` system was removed in core
    v8, so the Hook-based `TelemetryHook` is removed (onion middleware +
    `TelemetryCostMiddleware` supersede it). `OtelFailureReporter` is ported to
    the v8 `AppFailure` union (ten variants), and uncaught errors are reported
    via `AppFailure.from` (an `UnexpectedFailure` for an unknown error).

## 7.6.1 - 2026-11-20

7.6.1: pub.dev score improvements across the fleet — added a pana-recognized example/README.md to 12 packages (zuraffa_observability, session, storage, graphql, minio, tui, ffi, vendure, flutter, inappwebview, ocr, purchase); cleared all analyzer infos in zuraffa and zuraffa_flutter (deprecated flutter/material.dart -> material_ui, withOpacity -> withValues) for 50/50 static analysis.

## 7.6.0 - 2026-11-19

- **7.6.0** — the OTel base moved from the deprecated
  `opentelemetry` package (Workiva re-export shim, `^0.18.11`) to
  `dartastic_opentelemetry` 1.1.0-beta.17, the CNCF donation candidate whose
  people now are the OpenTelemetry Dart & Flutter SIG (issue
  [#4](https://github.com/arrrrny/zuraffa_observability/issues/4)). The tracer
  pipeline, the OTLP/HTTP export path, the simulation capture-and-assert
  adapter and the failure-reporter boot wiring were ported; span names,
  attribute keys and the `enableOtelReporting(...)` signature are unchanged.
  - `OtelTracer.startSpan` returns dartastic's `APISpan` and takes
    `Attributes` instead of `List<Attribute>`; `startSpan` does **not**
    activate — activation is `OtelTracer.trace` / `traceSync` (dartastic's
    `withSpan`, zone-scoped) or `Context.current.withSpan(span).run(...)`.
  - `StatusCode` is now `SpanStatusCode` (`Unset` / `Ok` / `Error`), and the
    ambient span is read with `OtelTracer.spanFromContext([Context])` /
    `OtelTracer.instance.currentSpanContext` — the sealed replacement for the
    OTel packages' `spanFromContext(Context())`.
  - **Sealed facade**: the span/attribute/context value types are re-exported
    from `lib/zuraffa_observability.dart`, so downstream apps never import an
    OTel package directly.
  - `OtelFailureReporter` boots dartastic via `OTel.initialize` with
    `BatchSpanProcessor` + `OtlpHttpSpanExporter` (the collector endpoint and
    the `Authorization: Bearer` header carry over unchanged) and keeps the
    dispose-time `forceFlush` (review finding on #1678); metrics/logs export
    stay off, so the `Logger.root` → `OtelLogExporter` pipeline is untouched.
  - New `test/zone_context_parity_test.dart`: an ambient span read inside
    nested async execution, no bleed between two concurrent traces, and the
    `traceSync` path.
  - `OtelAdapter` implements dartastic's `SpanExporter` and captures the same
    `SpanSnapshot` shape (name, status, attributes) the simulation
    certification asserts on.
- `ZuraffaObservability.installGlobalErrorCapture()` — the pure-Dart half of
  global error capture (issue #1): forks the current zone with an
  uncaught-error handler so an error that escapes every `try`/`catch` is
  logged at `SEVERE` (→ `OtelLogExporter`, batched to OTLP `/v1/logs`) and,
  with `reportUncaughtAsSpan: true`, reported as a `failure.*` span via
  `FailureReporterRegistry`. README documents the full Flutter capture wiring
  across `zuraffa` / `zuraffa_flutter` / `zuraffa_observability`.

## 7.5.1 - 2026-11-19

- `ZuraffaObservability.installGlobalErrorCapture()` — the pure-Dart half of
  global error capture (issue #1): forks the current zone with an
  uncaught-error handler so an error that escapes every `try`/`catch` is
  logged at `SEVERE` (→ `OtelLogExporter`, batched to OTLP `/v1/logs`) and,
  with `reportUncaughtAsSpan: true`, reported as a `failure.*` span via
  `FailureReporterRegistry`. README documents the full Flutter capture wiring
  across `zuraffa` / `zuraffa_flutter` / `zuraffa_observability`.

Purely additive patch release: a consumer resolving `^7.5.0` can now reach the
capture API without a master pin (zuraffa#2106).

## 7.5.0 - 2026-11-15

Release 7.5.0: Signal-backed view-state migration template with SignalScope ownership (#2076); signal listener/subscription cleanup on eager-delivery throw (#2081, #2083); UseCase/StreamUseCase catch-all SEVERE logs now carry the cause (#2077, #2079); dependencies upgraded and pinned to latest resolvable.

## 7.4.2 - 2026-11-13

- Mono-version fleet alignment to 7.4.2; internal dependencies refreshed; xml override 7.1.0.

## 7.4.1 - 2026-11-11

Fleet release 7.4.1: core adds zfa tunnel (Cloudflare-hosted MCP servers), MCP streamable-HTTP transport with usecase tools, blocking lifecycle hooks (#2032), typed tool param coercion (#2061); whole fleet mono-aligned to 7.4.1.

## 7.3.6 - 2026-11-02

- Mono-version fleet alignment to 7.3.6; internal dependencies refreshed; xml override 7.1.0.

## 7.3.2 - 2026-10-31

Mono-version fleet alignment to 7.3.2: outbound send port lands in zuraffa_intents (shareText/shareFiles behind ShareIntentService); the whole family ships at one version.

## 7.3.0 - 2026-10-28

- Mono-version fleet alignment: the whole zuraffa family ships at 7.3.0 together with the core.
- `zuraffa` dependency constraints unified to ^7.3.0; cross-family constraints move with the release.
- Fleet-wide `dependency_overrides: xml: 7.1.0`; README install guides refreshed to 7.3.0.

## 7.2.0 - 2026-10-28

- Mono-version fleet alignment: the whole zuraffa family now ships at the same version as the core.
- `zuraffa` dependency constraint unified to ^7.2.0 across the fleet.
- zuraffa_storage now wraps the maintained `zuraffa_minio` fork instead of the abandoned `minio` package (xml 7 compatible).
- Fleet-wide `dependency_overrides: xml: 7.1.0` policy; README install guides refreshed to the release version.

# Changelog

## 0.1.1

- Drop the local-sibling `dependency_overrides` entry: the hosted
  `zuraffa: ^7.0.0` constraint resolves on its own now that zuraffa 7.x is
  published, so development no longer needs the path pin.
- `test` bumped to `^1.33.0`.

## 0.1.0

- Initial standalone release: split from the zuraffa monorepo
  (`packages/zuraffa_observability`) into its own repository with full
  git history preserved (issue #1690 §4).
- Publish shape for independent releases: hosted `zuraffa: ^7.0.0`
  constraint with a local-sibling `dependency_overrides` entry for
  development.
