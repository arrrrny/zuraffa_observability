This page is your map of the `zuraffa_observability` package: what it is, why it exists as a separate package from Zuraffa core, and how its pieces fit together. It is written for developers who are new to the package and just need the mental model before diving into a specific task. By the end you will understand the one rule that governs every import, the four things the package gives you, and the order in which to read the rest of this wiki.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L1-L18), [README.md](README.md#L14-L30)

## What This Package Is (and Isn't)

`zuraffa_observability` is the **optional OpenTelemetry companion** to the [Zuraffa](https://pub.dev/packages/zuraffa) framework. It carries the heavyweight `dartastic_opentelemetry` dependency stack — the tracer, the failure reporter, the telemetry hook, and an in-memory span capture used by tests — so that applications which only use core Zuraffa stay lean and never pay the cost of the OTel machinery. In Zuraffa 6.x and earlier these APIs lived inside `package:zuraffa` itself; they were split out into this companion so core-only consumers could drop the dependency entirely.

Sources: [README.md](README.md#L16-L27), [pubspec.yaml](pubspec.yaml#L1-L14)

What it is **not** is a Flutter package. The `pubspec.yaml` deliberately declares no Flutter dependency, which means this package owns only the **export side** (OTLP traces and logs) and the **pure-Dart capture half** of global error handling. The Flutter widget-binding error handlers live in a sibling package, and the whole application boots through core's guarded runner. This boundary is a design decision, not an omission, and it is the reason the package can be used from a plain Dart CLI or server process just as easily as from a Flutter app.

Sources: [README.md](README.md#L73-L99), [pubspec.yaml](pubspec.yaml#L8-L14)

## Why It Exists: The Lean-Core Bet

The architectural idea is **seam ownership**. Zuraffa core keeps a light, vendor-free interface called the `TraceObserver` seam — it knows nothing about OpenTelemetry, dartastic, or any vendor. This companion package supplies the real, OTel-backed implementation and *wires it into that seam* when you call `ZuraffaObservability.init()`. Core never imports an OTel package; the companion is the only place the heavy dependency is allowed to live.

Sources: [README.md](README.md#L28-L30), [facade.dart](lib/src/facade.dart#L32-L36)

This split is what makes the dependency optional in practice. If your project never adds `zuraffa_observability`, core still compiles and runs with a no-op observer, and your dependency graph stays small. The moment you add this package and call `init()`, real trace and span identifiers begin flowing through the same seam that core hooks and use cases already call.

Sources: [facade.dart](lib/src/facade.dart#L9-L14), [otel_tracer.dart](lib/src/otel_tracer.dart#L68-L81)

## Architecture at a Glance

Before reading the diagram, one concept makes it click: the package is layered so that **core depends on nothing here, and this package depends on core plus dartastic**. Arrows point in the direction of "is built on top of." The diagram below shows the sealed facade at the top (what you import), the four capabilities in the middle, and the two external dependencies at the bottom.

```mermaid
graph TD
    subgraph You["Your Application"]
        App["App code<br/>import zuraffa_observability"]
    end

    subgraph Facade["Sealed Facade (lib/zuraffa_observability.dart)"]
        F["ZuraffaObservability<br/>init / enableOtelReporting / installGlobalErrorCapture"]
        T["OtelTracer<br/>trace / startSpan"]
        R["OtelFailureReporter<br/>failure.* spans"]
        H["TelemetryHook<br/>usecase.* spans"]
        A["OtelAdapter<br/>in-memory capture"]
    end

    subgraph Core["Zuraffa Core (light, vendor-free)"]
        S["TraceObserver seam"]
        FR["FailureReporterRegistry"]
        HK["Hook pipeline"]
    end

    subgraph Vendor["dartastic_opentelemetry (heavy)"]
        SDK["OTel SDK + OTLP/HTTP exporter"]
    end

    App --> F
    App --> T
    App --> R
    App --> H
    F -->|wires| S
    R --> FR
    H --> HK
    T --> SDK
    R --> SDK
    A -.->|test seam| SDK
    F --> Core
    T --> Core
```

The key takeaway from the diagram is that **every capability either wires into a core seam or talks to the dartastic SDK** — there is no hidden third path. That is the whole architecture in one picture.

Sources: [facade.dart](lib/src/facade.dart#L32-L76), [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L81), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L40-L70)

## What's Inside: Module Map

The package is small and each file has one job. The table below is the complete public surface; the tree that follows shows where each piece lives on disk.

| Module | File | Responsibility | You call it when |
| --- | --- | --- | --- |
| `ZuraffaObservability` | `src/facade.dart` | Static facade: `init()`, `enableOtelReporting(...)`, `installGlobalErrorCapture(...)` | At startup, to wire everything up |
| `OtelTracer` | `src/otel_tracer.dart` | Span lifecycle: `trace`, `traceSync`, `startSpan`, active trace/span IDs | You want to trace a business operation |
| `OtelFailureReporter` | `src/otel_failure_reporter.dart` | Maps each `AppFailure` to a `failure.*` span, boots the SDK | Automatically, via `enableOtelReporting` |
| `TelemetryHook` | `src/telemetry_hook.dart` | Wraps every `UseCase` call in a `usecase.*` span | You register it as a hook |
| `OtelAdapter` | `src/otel_adapter.dart` | In-memory capture-and-assert exporter for tests | In tests, instead of shipping spans |
| Test seam | `src/test_capture.dart` | `initializeOtelForCapture(...)` boots the SDK for capture | In test `setUp` |

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L42-L47), [facade.dart](lib/src/facade.dart#L14-L53), [test_capture.dart](lib/src/test_capture.dart#L29-L42)

```text
lib/
├── zuraffa_observability.dart   # the sealed facade: exports + re-exports
└── src/
    ├── facade.dart              # ZuraffaObservability (init / enableOtelReporting / capture)
    ├── otel_tracer.dart         # OtelTracer (span lifecycle + active context)
    ├── otel_failure_reporter.dart # OtelFailureReporter (failure.* spans + SDK boot)
    ├── telemetry_hook.dart      # TelemetryHook (usecase.* spans)
    ├── otel_adapter.dart        # OtelAdapter (in-memory SpanExporter)
    └── test_capture.dart        # initializeOtelForCapture (sealed test seam)
```

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L47), [otel_adapter.dart](lib/src/otel_adapter.dart#L13-L18)

## The One Rule: The Sealed Facade

If you remember a single thing from this page, make it this: **import `package:zuraffa_observability/zuraffa_observability.dart` and never import an OTel package directly.** The barrel file re-exports the exact OTel value types a consumer needs — the span handle (`APISpan`), the attribute types (`Attribute` / `Attributes`), the ambient context (`Context`, `SpanContext`), and the status and span-kind enums — so downstream code has no reason to reach past the facade.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L38), [README.md](README.md#L31-L40)

The reason this rule matters is historical and practical. When the underlying OTel base was swapped from the Workiva `opentelemetry` shim to `dartastic_opentelemetry`, the migration was expensive precisely because some consumers had reached past the facade for `Attributes` and `Context` and were forced to migrate in lockstep with no compile-time nudge. Keeping every OTel type behind this one import means a future vendor swap is a change the package owner makes once, not a change every consumer makes in a hurry.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L13-L17), [CHANGELOG.md](CHANGELOG.md#L7-L25)

## Feature Summary

The four headline capabilities map cleanly onto the four things you will actually do with the package. The "Output" column tells you what lands in your telemetry backend, which is the fastest way to reason about which feature you need.

| Capability | Entry point | Output span / signal | Notes |
| --- | --- | --- | --- |
| One-call export | `ZuraffaObservability.enableOtelReporting(...)` | OTLP traces + optional `/v1/logs` | Wires the failure reporter and, with `exportLogs: true`, the log exporter |
| Business tracing | `OtelTracer.instance.trace(...)` / `startSpan(...)` | Your named spans | `trace` activates the span in the current zone; `startSpan` does not |
| Use-case spans | `TelemetryHook` | `usecase.{UseCaseName}` | Filter with `onlyUseCases` / `excludeUseCases`; exclude wins |
| Uncaught errors | `ZuraffaObservability.installGlobalErrorCapture(...)` | `SEVERE` log + optional `failure.*` span | Pure-Dart zone fork; Flutter handlers live in a sibling package |

Sources: [facade.dart](lib/src/facade.dart#L43-L119), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L257), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L98-L121)

A note on the two "start" methods, because it trips up beginners: `startSpan` creates a span but does **not** make it ambient, so `currentTraceId` will not return it until you activate it yourself. `trace` and `traceSync` create the span *and* activate it for the duration of the wrapped computation, which is why they are the recommended default. The full lifecycle is covered in [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation).

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L195), [otel_tracer.dart](lib/src/otel_tracer.dart#L217-L257)

## How It Fits Together at Runtime

The runtime story has a strict order, and getting it right is the difference between a clean telemetry stream and a `Zone mismatch` on every boot. At startup you call `init()` to wire the observer, then `enableOtelReporting(...)` to configure export, then `installGlobalErrorCapture()` to fork the guarded zone — and the Flutter binding must be initialized *inside* that zone. The diagram below is the happy-path sequence for a Flutter app.

```mermaid
sequenceDiagram
    participant Main as main()
    participant Cap as installGlobalErrorCapture
    participant Zone as captureZone
    participant Obs as ZuraffaObservability
    participant Core as Zuraffa core
    participant SDK as dartastic SDK

    Main->>Cap: fork guarded zone (before any binding touch)
    Cap-->>Main: returns Zone
    Main->>Zone: run(() async { ... })
    Zone->>Obs: init()
    Obs->>Core: TraceObserver.instance = OtelTracer
    Zone->>Obs: enableOtelReporting(...)
    Obs->>Core: addFailureReporter(OtelFailureReporter)
    Obs->>SDK: OTel.initialize(BatchSpanProcessor + OTLP/HTTP)
    Zone->>Core: runGuarded(() => runApp(app))
    Core-->>SDK: uncaught errors -> SEVERE log + failure.* span
```

The ordering rule is load-bearing because `WidgetsFlutterBinding.ensureInitialized()` records the current zone, and `runApp` asserts against that recorded zone on every call. Fork the capture zone first, then run the *entire* boot inside it. The complete wiring, including the Flutter sibling package and `runGuarded`, is in [Boot Ordering for a Flutter App Inside the Capture Zone](7-boot-ordering-for-a-flutter-app-inside-the-capture-zone).

Sources: [README.md](README.md#L101-L158), [facade.dart](lib/src/facade.dart#L104-L119)

## Install and Requirements

Adding the package is a single command, and it requires a compatible core version. Because the repository resolves `zuraffa` to a local sibling checkout via `dependency_overrides`, a sibling checkout of `arrrrny/zuraffa` at `../zuraffa` is needed for `dart pub get`, `dart analyze`, and `dart test` to run locally.

Sources: [README.md](README.md#L51-L57), [README.md](README.md#L164-L181)

```bash
dart pub add zuraffa_observability
```

Sources: [README.md](README.md#L51-L55)

## Where to Go Next

The catalog is arranged so you can read straight down. Start with the quick start to get a span exported end to end, then pick a "First Win" that matches your immediate goal, and only then go deep.

| If you want to… | Read next |
| --- | --- |
| Get from `pubspec` to your first exported span | [Quick Start: From pubspec to Your First Exported Span](2-quick-start-from-pubspec-to-your-first-exported-span) |
| Turn on OTLP export in one call | [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting) |
| Trace a business operation | [Tracing Business Operations with OtelTracer](4-tracing-business-operations-with-oteltracer) |
| Auto-trace every use case | [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering) |
| Capture uncaught errors | [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture) |
| Understand *why* the split exists | [Why This Package Exists: Seam Ownership in Core Versus Companion](12-why-this-package-exists-seam-ownership-in-core-versus-companion) |
| Understand the one-import rule | [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package) |