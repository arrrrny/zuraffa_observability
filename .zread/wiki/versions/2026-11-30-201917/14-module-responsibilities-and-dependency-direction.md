This page dissects the six internal modules of `zuraffa_observability` as a dependency graph: what each one is accountable for, which sibling modules it is allowed to see, and which direction the arrows are permitted to point. The package is small enough to hold in one head, but its shape is deliberate — a two-level directed acyclic graph with a single composition root, a hub that everything concentrates on, and two isolated edge seams — and knowing that shape is what lets you add a capability without introducing a cycle. Cross-package ownership (which seam belongs to core and which implementation belongs here) is covered in [Why This Package Exists: Seam Ownership in Core Versus Companion](12-why-this-package-exists-seam-ownership-in-core-versus-companion); this page stays strictly inside `lib/`.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L1-L48), [pubspec.yaml](pubspec.yaml#L1-L18)

## The Module Inventory

The library is one barrel file plus six implementation modules, totalling roughly 1,100 lines of Dart. Each module carries exactly one responsibility, and the responsibility is legible from the type it exports: a composition root, a tracer, a failure reporter, a hook, and two test-facing adapters. External dependencies are narrow and non-overlapping in intent — `dartastic_opentelemetry` supplies the vendor runtime, `zuraffa` supplies the seam contracts, and `logging` supplies the diagnostic channel used by the two modules that must never throw.

| Module | LOC | Responsibility | Internal imports | External packages | Vendor-typed |
|---|---|---|---|---|---|
| `zuraffa_observability.dart` | 47 | Barrel: re-exports vendor value types, core value types, and all six modules | none | none | Re-exports only |
| `facade.dart` | 146 | Composition root: `init`, `enableOtelReporting`, `installGlobalErrorCapture` | `otel_tracer`, `otel_failure_reporter` | `zuraffa`, `logging`, `dart:async` | **No** |
| `otel_tracer.dart` | 344 | Span lifecycle, zone-scoped activation, active id accessors | none | `dartastic_opentelemetry`, `zuraffa`, `logging`, `dart:async` | Yes |
| `otel_failure_reporter.dart` | 292 | `AppFailure` → span mapping, SDK bootstrap, OTLP/HTTP export, dispose flush | `otel_tracer` | `dartastic_opentelemetry`, `zuraffa` | Yes |
| `telemetry_hook.dart` | 170 | Automatic `usecase.*` spans across the three hook phases | `otel_tracer` | `dartastic_opentelemetry`, `zuraffa` | Yes |
| `otel_adapter.dart` | 67 | In-memory `SpanExporter` implementing core's capture seam | none | `dartastic_opentelemetry`, `zuraffa` | Yes |
| `test_capture.dart` | 42 | Sealed SDK bootstrap for consumer tests | none | `dartastic_opentelemetry` | Yes |

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L47), [facade.dart](lib/src/facade.dart#L1-L14), [otel_tracer.dart](lib/src/otel_tracer.dart#L1-L17), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L1-L15), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L1-L5), [otel_adapter.dart](lib/src/otel_adapter.dart#L1-L13), [test_capture.dart](lib/src/test_capture.dart#L1-L2)

## The Internal Dependency Graph

Read the graph below as a strict hierarchy: arrows point from a consumer to the module it depends on, and no arrow ever points upward. The **facade** is the only node at depth two; **OtelTracer** is a pure sink with fan-in three and fan-out zero; the two test modules are isolated leaves that no other library module references.

```mermaid
graph TD
    BARREL["zuraffa_observability.dart<br/>barrel — exports only"]
    FACADE["facade.dart<br/>ZuraffaObservability<br/>(composition root)"]
    TRACER["otel_tracer.dart<br/>OtelTracer<br/>(hub, fan-in 3)"]
    REPORTER["otel_failure_reporter.dart<br/>OtelFailureReporter"]
    HOOK["telemetry_hook.dart<br/>TelemetryHook"]
    ADAPTER["otel_adapter.dart<br/>OtelAdapter<br/>(isolated leaf)"]
    CAPTURE["test_capture.dart<br/>initializeOtelForCapture<br/>(isolated leaf)"]

    BARREL -. "export" .-> FACADE
    BARREL -. "export" .-> TRACER
    BARREL -. "export" .-> REPORTER
    BARREL -. "export" .-> HOOK
    BARREL -. "export" .-> ADAPTER
    BARREL -. "export" .-> CAPTURE

    FACADE -->|"constructs + registers"| REPORTER
    FACADE -->|"wires into TraceObserver"| TRACER
    REPORTER -->|"reads provider + writes name"| TRACER
    HOOK -->|"startSpan / endSpan"| TRACER
```

Sources: [facade.dart](lib/src/facade.dart#L6-L7), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L13-L13), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L5-L5), [otel_adapter.dart](lib/src/otel_adapter.dart#L1-L2), [test_capture.dart](lib/src/test_capture.dart#L1-L2)

The shape matters more than the individual edges. Because `TelemetryHook` and `OtelFailureReporter` both depend on `OtelTracer` and neither depends on the other, the **happy path and the error path stay mutually independent**: you can register the hook without configuring export, or configure export without registering the hook, and neither module needs a conditional import or a null check on the other. The hook reaches spans only through the tracer's public methods, and the reporter reaches the tracer only for the instrumentation name and the shared provider.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L134), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L110-L118)

## Layer Zero: The Barrel Is the Only Public Door

`lib/zuraffa_observability.dart` contains no logic — only three groups of `export` directives, and the grouping is itself the architecture. The first group re-exports eighteen **vendor value types** from `dartastic_opentelemetry` under a `show` clause (`APISpan`, `Attribute`, `Attributes`, `Context`, `SpanContext`, `SpanKind`, `SpanStatusCode`, and the id/flag types), which is the sealed facade examined in [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package). The second re-exports exactly two **core value types**, `SimulationSpanCapture` and `SpanSnapshot`, so a consumer can type an in-memory capture without naming core either. The third exports the six implementation modules, making `src/` an implementation detail rather than an import path.

No module under `lib/src/` imports the barrel. That single constraint is what keeps the graph acyclic: if `otel_tracer.dart` reached for a sibling through the public library URI, the barrel would become a cycle hub and every module would transitively depend on every other. The barrel is a **sink for exports and a source for consumers**, never an intermediate node.

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L47), [otel_adapter.dart](lib/src/otel_adapter.dart#L2-L2)

## The Composition Root Speaks No Vendor

`facade.dart` is the only module that imports more than one sibling, and — the detail most readers miss — it is the **only module that never imports `dartastic_opentelemetry` at all**. Its vocabulary is `package:zuraffa` plus `package:logging`: it assigns `TraceObserver.instance`, it calls `Zuraffa.addFailureReporter`, it calls `Zuraffa.registerOtelLogExporter`, and it reports through `FailureReporterRegistry.instance`. Vendor typing stops one layer below it, at the capability modules, so the composition root can be read and reasoned about without knowing which OTel package is in play.

The three responsibilities it composes are strictly ordered by construction. `init()` is a single assignment that swaps the otel-backed observer into core's light seam. `enableOtelReporting(...)` builds an `OtelFailureReporter`, hands it to core's registry with the retry/queue policy, and — when `exportLogs` is true — constructs core's **vendor-free** `OtelLogExporter` and registers it for disposal, which is why the log pipeline never appears as a module in this package. `installGlobalErrorCapture(...)` forks the current zone with an uncaught-error handler whose funnel logs at `SEVERE` on a dedicated logger and optionally re-reports the error as an `UnknownFailure`.

Sources: [facade.dart](lib/src/facade.dart#L1-L7), [facade.dart](lib/src/facade.dart#L34-L36), [facade.dart](lib/src/facade.dart#L43-L76), [facade.dart](lib/src/facade.dart#L104-L145)

## The Hub: Why OtelTracer Imports No Sibling

`OtelTracer` is the module every other capability module leans on, and it leans on nothing. It implements core's `TraceObserver` seam, owns the span lifecycle (`startSpan` without activation, `trace` / `traceSync` with zone-scoped activation, `endSpan` / `endSpanWithError`), and exposes the active-context accessors — `currentSpanContext`, `currentTraceId`, `currentSpanId`, `currentSpan`, and the static `spanFromContext`. Its only external dependencies are the vendor package, the core seam type, and `logging` for the non-throwing diagnostics that wrap every span mutation.

Two design consequences follow from the hub staying a leaf. First, **the provider lookup is centralized**: `_getTracer()` falls back to the no-op API tracer when the SDK is not initialized, and the top-level `otelTracerProvider()` helper exposes the same fallback so a sibling can reach the global provider without importing the vendor package itself — which is exactly how `OtelFailureReporter` resolves and flushes it. Second, **activation semantics live in one place**: only `trace` and `traceSync` call `withSpan(...).run(...)`, so the ambient-context behaviour that the zone-parity tests pin is a property of one module rather than a convention spread across three.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L81), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284), [otel_tracer.dart](lib/src/otel_tracer.dart#L321-L344), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L270-L292)

Note the asymmetry between **import direction and mutation direction**. The import arrow runs reporter → tracer, but at runtime the reporter *writes into* the tracer (`OtelTracer.instance.instrumentationName = instrumentationName`) and *reads from* it (`currentTraceId` / `currentSpanId` wired into core's `ArtifactPublisher.spanContextProvider`). Data flows upward while the compile-time dependency points downward — the intended arrangement, since it lets the tracer stay ignorant of who configures it.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L53-L63), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L110-L118)

## The Two Isolated Edge Seams

`otel_adapter.dart` and `test_capture.dart` are structurally identical in the graph — **zero internal imports, zero internal importers** — and they exist for the same reason: they are the package's two outward-facing seams, and a seam that depended on the tracing spine could not be swapped without dragging the spine along. `OtelAdapter` is a `final class` implementing the *real* vendor `otel.SpanExporter` interface alongside core's `SimulationSpanCapture`, so the production `TelemetryHook` / `OtelTracer` pipeline runs unchanged against it and every ended span is asserted from memory. `initializeOtelForCapture` boots the vendor SDK with a caller-supplied exporter as the only span processor, metrics and logs off, and forwards the vendor's one-shot initialization contract rather than swallowing it.

Their isolation is also why they are reachable **only** through the barrel: nothing in `lib/src/` wires them, so a consumer that wants in-memory capture must import the public library and compose the two itself. That is the sealed test seam described in [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton).

Sources: [otel_adapter.dart](lib/src/otel_adapter.dart#L13-L18), [otel_adapter.dart](lib/src/otel_adapter.dart#L40-L66), [test_capture.dart](lib/src/test_capture.dart#L29-L42)

## External Dependency Direction by Layer

The same hierarchy holds when the vendor and core packages are drawn in. The **vendor package** is touched by every capability module and both edge seams, but never by the composition root or the barrel. **Core** is touched for seam types only — `TraceObserver`, `Hook` / `HookContext` / `HookPhase`, `FailureReporter`, `SimulationSpanCapture` / `SpanSnapshot`, and the `AppFailure` hierarchy — and the arrow points companion → core in every case, never the reverse.

```mermaid
graph LR
    subgraph L0["Public surface"]
        BARREL["barrel"]
    end
    subgraph L1["Composition"]
        FACADE["facade.dart"]
    end
    subgraph L2["Capabilities"]
        TRACER["otel_tracer.dart"]
        REPORTER["otel_failure_reporter.dart"]
        HOOK["telemetry_hook.dart"]
    end
    subgraph L3["Edge seams"]
        ADAPTER["otel_adapter.dart"]
        CAPTURE["test_capture.dart"]
    end

    VENDOR[("dartastic_opentelemetry<br/>1.1.0-beta.17")]
    CORE[("zuraffa ^7.6.1<br/>seam contracts only")]
    LOG[("logging ^1.3.0")]

    L2 --> VENDOR
    L3 --> VENDOR
    L2 --> CORE
    L3 --> CORE
    FACADE --> CORE
    FACADE --> LOG
    TRACER --> LOG
    BARREL -. "re-exports value types" .-> VENDOR
    BARREL -. "re-exports value types" .-> CORE
```

Sources: [pubspec.yaml](pubspec.yaml#L11-L18), [otel_tracer.dart](lib/src/otel_tracer.dart#L3-L17), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L4-L4), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L15-L15), [otel_adapter.dart](lib/src/otel_adapter.dart#L1-L2), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L40)

## The Direction Rules, Stated as Constraints

The graph above is not enforced by a lint rule — `analysis_options.yaml` enables only `strict-casts` — so it is a **review invariant** rather than a machine-checked one. Stated explicitly, the rules a change must satisfy are these.

| # | Rule | Rationale | Verified by |
|---|---|---|---|
| 1 | No module under `lib/src/` imports the barrel | Prevents the barrel becoming a cycle hub | Import lists of all six modules |
| 2 | Only `facade.dart` imports more than one sibling | Keeps the composition root the single place where capabilities meet | `facade.dart` imports exactly two siblings |
| 3 | `otel_tracer.dart` imports no sibling | The hub must stay a leaf so hook and reporter cannot cycle through it | `otel_tracer.dart` has no relative imports |
| 4 | Vendor types stop at the capability layer | The composition root stays readable and swappable | `facade.dart` imports no vendor package |
| 5 | Core is consumed for seam types only | The companion never reaches into core internals | `show` clauses on every `zuraffa` import |
| 6 | New capabilities attach as new leaves, or hang off the tracer | Adding a module must not add depth or a back edge | Graph shape above |

Sources: [analysis_options.yaml](analysis_options.yaml#L1-L3), [facade.dart](lib/src/facade.dart#L1-L7), [otel_tracer.dart](lib/src/otel_tracer.dart#L1-L17), [otel_adapter.dart](lib/src/otel_adapter.dart#L1-L2), [test_capture.dart](lib/src/test_capture.dart#L1-L2)

Rule 4 has a subtle payoff worth naming: because the composition root never names the vendor, the expensive `opentelemetry` → `dartastic_opentelemetry` migration touched only the capability modules and the barrel's `show` list, leaving `facade.dart` — the file consumers actually call — untouched. The sealed facade is what converts a vendor swap from a lockstep consumer migration into a local edit, the subject of [The dartastic Migration: Replacing the Workiva opentelemetry Shim](15-the-dartastic-migration-replacing-the-workiva-opentelemetry-shim).

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L18), [facade.dart](lib/src/facade.dart#L9-L13)

## How the Test Suite Mirrors the Boundary

The seven test files split cleanly along the same line, and the split is the cheapest available proof that the direction holds for consumers. Four files import **only** the public package (plus core where a seam type must be named): `trace_seam_init_test.dart` asserts that `ZuraffaObservability.init()` installs `OtelTracer.instance` into `TraceObserver.instance`, `test_capture_seam_test.dart` boots through `initializeOtelForCapture` and pins both the `service.name` override and the second-call `StateError`, and `otel_integration_test.dart` / `global_error_capture_test.dart` exercise the composed pipeline end to end. The remaining three — `otel_adapter_test.dart`, `telemetry_hook_test.dart`, `zone_context_parity_test.dart` — import `dartastic_opentelemetry` directly to construct vendor-side assertions, which is a deliberate test-only leak, not a consumer pattern.

| Test file | Imports vendor package | Imports core | Exercises |
|---|---|---|---|
| `trace_seam_init_test.dart` | No | Yes | Seam wiring via `init()` |
| `test_capture_seam_test.dart` | No | No | Sealed capture bootstrap |
| `otel_integration_test.dart` | No | Yes | Composed export pipeline |
| `global_error_capture_test.dart` | No | Yes | Zone capture funnel |
| `otel_adapter_test.dart` | Yes | No | Adapter against real exporter API |
| `telemetry_hook_test.dart` | Yes | Yes | Hook span emission |
| `zone_context_parity_test.dart` | Yes | No | Ambient-context parity |

Sources: [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L9-L28), [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L10-L36), [otel_adapter_test.dart](test/otel_adapter_test.dart#L12-L14), [telemetry_hook_test.dart](test/telemetry_hook_test.dart#L1-L4), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L25-L27)

## Reading Next

With the module map in hand, the natural progression is outward and then downward. [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package) explains the barrel's re-export list as an API contract; [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation) opens up the hub module's central distinction; [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter) descends into the reporter's initialization path; and [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter) covers the isolated edge seam that this page deliberately left at the graph's periphery.