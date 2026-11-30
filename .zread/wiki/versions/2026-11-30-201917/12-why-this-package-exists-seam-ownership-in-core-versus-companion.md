This page explains the architectural reason `zuraffa_observability` exists as a *separate* package rather than a feature inside core: the split is organized around **who owns a seam versus who owns its heavy implementation**. Core (`zuraffa`) defines light, vendor-free contracts with inert defaults; this companion ships the heavyweight OpenTelemetry-backed implementations and wires them in at startup. Understanding this ownership boundary is the prerequisite for reading every other Deep Dive page, because each one examines a single seam from one side of that line.

Sources: [README.md](README.md#L14-L29), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L1-L18)

## The Problem: Observability Without the Weight
Core Zuraffa wants to surface real trace and span identifiers on the objects it already produces — hook contexts, use-case results, artifact stamps — and it wants first-class failure reporting and a simulation capture-and-assert path for its `otel` simulation family. The difficulty is that all of those capabilities are backed by an OpenTelemetry SDK, and that SDK is heavy. The package pins `dartastic_opentelemetry: 1.1.0-beta.17` as a direct dependency, and that dependency stack is exactly what a core-only consumer should never be forced to download, compile, or reason about. The resolution, recorded as spec 1653-trim-heavy-deps (issue #1661), was to move the otel-backed tracer, failure reporter, telemetry hook, and simulation span capture *out* of the core package while keeping the capabilities reachable for the consumers who opt in. In `zuraffa` ≤6.x these APIs lived inside `package:zuraffa` itself; the companion is where they now reside.

Sources: [pubspec.yaml](pubspec.yaml#L11-L14), [README.md](README.md#L20-L26)

## The Pattern: Seams Are Contracts, Implementations Are Plugins
The organizing principle is stated verbatim in core's seam definition: **"Seams are contracts; the heavy implementations are plugins."** Core owns a set of abstract, vendor-free interfaces, each with a safe default (typically a no-op that yields `null` identifiers). The companion owns the concrete, vendor-typed classes that satisfy those interfaces, and it installs them by assigning the process-wide singleton at startup. This inverts the usual dependency intuition: the *consumer-facing contract* lives in the lean package, and the *heavy dependency* lives in the optional one, so the arrow of dependence points from companion to core and never the reverse.

```mermaid
graph LR
    subgraph Core["Core package: zuraffa (lean, vendor-free)"]
        TO["TraceObserver\n+ _NoOpTraceObserver"]
        FR["FailureReporter\n+ FailureReporterRegistry"]
        SS["SimulationSpanCapture\n+ SpanSnapshot"]
        HK["Hook / HookRegistry"]
        OLE["OtelLogExporter\n(http + logging only)"]
    end
    subgraph Comp["Companion: zuraffa_observability (heavy)"]
        OT["OtelTracer"]
        OFR["OtelFailureReporter"]
        OA["OtelAdapter"]
        TH["TelemetryHook"]
        FAC["ZuraffaObservability.init / enableOtelReporting"]
    end
    OT -. implements .-> TO
    OFR -. implements .-> FR
    OA -. implements .-> SS
    TH -. implements .-> HK
    FAC -. constructs + registers .-> OLE
    FAC -. wires at startup .-> TO
    FAC -. wires at startup .-> FR
    Comp -->|depends on| Core
```

Sources: [trace_observer.dart](../zuraffa/lib/src/core/trace_observer.dart#L1-L9), [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L75)

## What Core Owns: The Seam Inventory
Core's side of the boundary is a small, stable set of contracts. The most important is `TraceObserver`, an abstract class exposing only `currentTraceId` and `currentSpanId`, whose static `instance` defaults to a `_NoOpTraceObserver` that returns `null` for both — the same values core produced before any observer existed. Core's hook-context assembly and its `UseCase` / `StreamUseCase` execution read identifiers *through this interface*, never through a vendor type. Alongside it sit `FailureReporter` (with `FailureReporterRegistry` and the `Zuraffa.addFailureReporter` registration point), `SimulationSpanCapture` with its `SpanSnapshot` value type, and the `Hook` / `HookRegistry` pipeline. A subtle but load-bearing member of this inventory is `OtelLogExporter`: despite its name, it is **vendor-free** — it imports only `dart:convert`, `package:http`, and `package:logging` — so it stays in core, and the companion merely constructs and registers it through `Zuraffa.registerOtelLogExporter`. The boundary is therefore drawn by *vendor-typing*, not by feature name: anything that can be expressed without an OTel type stays in core.

| Seam (owned by core) | Vendor-free? | Core default | Companion implementation |
|---|---|---|---|
| `TraceObserver` | Yes | `_NoOpTraceObserver` (null ids) | `OtelTracer` |
| `FailureReporter` + `FailureReporterRegistry` | Yes | Empty registry | `OtelFailureReporter` |
| `SimulationSpanCapture` / `SpanSnapshot` | Yes | Injected, none by default | `OtelAdapter` |
| `Hook` / `HookRegistry` | Yes | No hooks registered | `TelemetryHook` |
| `OtelLogExporter` (+ `registerOtelLogExporter`) | Yes (http + logging) | `null` | Constructed & registered by `enableOtelReporting` |

Sources: [trace_observer.dart](../zuraffa/lib/src/core/trace_observer.dart#L12-L35), [failure_reporter.dart](../zuraffa/lib/src/core/failure_reporter.dart#L61-L87), [simulation_adapters.dart](../zuraffa/lib/src/simulation/simulation_adapters.dart#L622-L655), [otel_log_exporter.dart](../zuraffa/lib/src/core/otel_log_exporter.dart#L1-L13), [zuraffa.dart](../zuraffa/lib/zuraffa.dart#L995-L1041)

## What the Companion Owns: The Vendor-Backed Half
The companion's side is every class that touches an OpenTelemetry type. `OtelTracer implements TraceObserver`, `OtelFailureReporter extends FailureReporter`, `OtelAdapter implements otel.SpanExporter, SimulationSpanCapture`, and `TelemetryHook extends Hook` — each one is a concrete plugin that satisfies a core contract while importing `dartastic_opentelemetry` freely. The `ZuraffaObservability` facade is the single entry point that ties these plugins to core's registration points, and `test_capture.dart` provides the *sealed test seam* (`initializeOtelForCapture`) so tests can capture spans in memory without importing a vendor package themselves. Because all of these live here, the heavy dependency is quarantined to the optional package: a consumer that never enables observability never pulls it in.

| Concern | Core (`zuraffa`) | Companion (`zuraffa_observability`) |
|---|---|---|
| OTel dependency | None | `dartastic_opentelemetry` (heavy) |
| Seam contracts | Defines abstract seams + inert defaults | — |
| Vendor-backed implementations | — | `OtelTracer`, `OtelFailureReporter`, `OtelAdapter`, `TelemetryHook` |
| Wiring | Exposes registration points | `init()` / `enableOtelReporting()` call them |
| Log exporter | Vendor-free `OtelLogExporter` lives here | Constructs + registers it |
| Consumer import cost | Always present | Only when observability is enabled |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L75), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L40-L40), [otel_adapter.dart](lib/src/otel_adapter.dart#L13-L13), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L50-L50), [test_capture.dart](lib/src/test_capture.dart#L4-L17)

## Activation: One Call Swaps the No-Op for the Real Observer
The seam is inert until it is wired, and wiring is a single assignment. `ZuraffaObservability.init()` sets `TraceObserver.instance = OtelTracer.instance`, replacing the no-op default with the vendor-backed observer. From that moment, core's use cases and hooks read real W3C identifiers through the unchanged `TraceObserver` contract; before it, they read `null` exactly as they did in a core-only app. This is why the seam can ship with a safe default at all — the contract is always satisfied, and the *capability* is what init turns on. The companion's own test pins this behavior: it calls `init()` and asserts `TraceObserver.instance` is the very same object as `OtelTracer.instance`, so an empty or accidental no-op wiring cannot pass.

```mermaid
sequenceDiagram
    participant App
    participant Comp as ZuraffaObservability
    participant Seam as TraceObserver.instance
    participant Impl as OtelTracer
    App->>Comp: init()
    Comp->>Seam: instance = OtelTracer.instance
    Note over Seam: was _NoOpTraceObserver (null ids)
    App->>Seam: (later) useCase reads currentTraceId
    Seam-->>App: real id, sourced from Impl
```

Sources: [facade.dart](lib/src/facade.dart#L32-L36), [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L13-L30)

## Why a Separate Package, Not a Core Flag
A feature flag inside core would still ship the heavy dependency to every consumer and still couple the OTel version to core's release cadence. A companion package avoids both: core stays lean and vendor-free, the capability becomes opt-in (the README frames it as `zfa plugin enable observability`), and the heavy stack versions independently — within the fleet's mono-version policy, but isolated from core's own dependency graph. Crucially, the dependency direction is one-way: the companion depends on core, core never names a vendor, and the seam contracts are the only surface the two share. The sealed re-export surface in `lib/zuraffa_observability.dart` (the value types a consumer needs) is the *consumer-facing* consequence of this same ownership decision, and it is examined on its own page.

Sources: [README.md](README.md#L51-L65), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L48)

## Where to Go Next
Having established *why* the package exists and *which side owns each seam*, continue with the pages that drill into one boundary each: [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package) for the consumer-facing re-export surface, and [Module Responsibilities and Dependency Direction](14-module-responsibilities-and-dependency-direction) for the file-by-file responsibility map and the enforced dependency arrows. To see how the vendor base under these plugins was swapped without changing the seams, read [The dartastic Migration: Replacing the Workiva opentelemetry Shim](15-the-dartastic-migration-replacing-the-workiva-opentelemetry-shim). For the runtime behavior of the most important seam, continue to [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation), and for the test-side seam, see [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton).