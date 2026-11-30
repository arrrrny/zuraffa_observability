When you add `zuraffa_observability` to your app, you get exactly **one import line** to remember: `package:zuraffa_observability/zuraffa_observability.dart`. That single line is the entire contract between your application and the observability layer. Everything you are meant to touch — the facade you call at startup, the tracer you wrap business logic in, and even the OpenTelemetry value types you pass around — flows through this one barrel file. This page is your map of that surface: what is exported, where each symbol originally lives, and why the package deliberately re-exports third-party types instead of making you import them yourself.

The guiding idea is the **sealed facade**. A downstream app should never write `import 'package:dartastic_opentelemetry/...'`. If it did, the app would be coupled to a specific OTel vendor, and swapping that vendor (which this package already did once, moving from the Workiva `opentelemetry` shim to `dartastic`) would force every consumer to migrate in lockstep with no compile-time safety net. By re-exporting the value types here, the package that *owns* the vendor choice is the only place that has to change.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L18)

## The One Barrel File

The public entry point is a pure `library;` with a list of `export` directives and no executable code of its own. It re-exports selected symbols from three origins — the `dartastic_opentelemetry` package, the core `zuraffa` package, and this package's own `src/` modules — and nothing else. Reading it top to bottom tells you the complete story of what a consumer can name.

```dart
// lib/zuraffa_observability.dart (the whole public surface)
library;

export 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart'
    show APISpan, APITracer, /* ...value types... */ TraceState;

export 'package:zuraffa/zuraffa.dart' show SimulationSpanCapture, SpanSnapshot;

export 'src/facade.dart';
export 'src/otel_adapter.dart';
export 'src/otel_failure_reporter.dart';
export 'src/otel_tracer.dart';
export 'src/telemetry_hook.dart';
export 'src/test_capture.dart';
```

Notice the asymmetry: the two third-party exports use a `show` clause that names every symbol explicitly, while the six local `src/` exports are **whole-file** exports. This is intentional. The vendor surface is deliberately narrow and enumerated so a vendor upgrade cannot silently widen what leaks to consumers, whereas the package's own modules are fully public by design.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L18-L48)

## The Three Sources of Exported Symbols

The diagram below shows how a single import fans out into three origins. The left branch is the **sealed value-type layer** (types you pass as parameters and read back), the middle branch is the **core seam types** the companion plugs into, and the right branch is the **package's own classes and functions** that you actually call.

```mermaid
graph TD
    A["import 'package:zuraffa_observability/...'"] --> B["dartastic_opentelemetry<br/>(re-exported value types)"]
    A --> C["zuraffa core<br/>(seam value types)"]
    A --> D["src/ modules<br/>(this package's API)"]

    B --> B1["APISpan, APITracer, APITracerProvider"]
    B --> B2["Attribute, Attributes"]
    B --> B3["Context, ContextKey, SpanContext"]
    B --> B4["TraceId, SpanId, TraceFlags, TraceState"]
    B --> B5["SpanKind, SpanStatusCode"]
    B --> B6["SpanEvent, SpanLink, OTel"]

    C --> C1["SimulationSpanCapture"]
    C --> C2["SpanSnapshot"]

    D --> D1["ZuraffaObservability (facade)"]
    D --> D2["OtelTracer"]
    D --> D3["OtelFailureReporter"]
    D --> D4["TelemetryHook"]
    D --> D5["OtelAdapter"]
    D --> D6["initializeOtelForCapture"]
```

If you are just starting out, you only need the right-hand branch (the classes you call) plus a couple of value types from the left (mainly `Attributes` and `Attribute`). The rest of the value types matter when you read span data back or work with ambient context directly.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L47)

## Re-Exported Value Types (the Sealed Facade)

These are the OpenTelemetry types the package permits you to use without ever importing an OTel package. Group them by role and the surface becomes far less intimidating than the flat `show` list suggests.

| Group | Symbols | What a beginner uses them for |
|---|---|---|
| **Span handle & tracer** | `APISpan`, `APITracer`, `APITracerProvider` | `APISpan` is the object `OtelTracer.startSpan` hands back; you call `.end()` on it. The other two appear in advanced/manual setups. |
| **Attributes** | `Attribute`, `Attributes` | The key/value pairs you attach to a span. Build them with `Attributes.of({'order.id': id})`. |
| **Ambient context** | `Context`, `ContextKey`, `SpanContext` | `Context.current` is the "who am I inside right now" zone value; `SpanContext` carries the trace/span IDs. |
| **Identity types** | `TraceId`, `SpanId`, `TraceFlags`, `TraceState` | The W3C identifiers that make up a trace. You rarely construct these; you read them as strings via `OtelTracer.currentTraceId`. |
| **Status & kind enums** | `SpanKind`, `SpanStatusCode` | `SpanKind.internal` is the default when starting a span; `SpanStatusCode.Error` marks a failure. |
| **Annotations & links** | `SpanEvent`, `SpanLink` | Timestamped notes (`SpanEvent`) and pointers to related spans (`SpanLink`). |
| **SDK entry point** | `OTel` | The global SDK singleton, used internally to initialize; exposed for the sealed test seam. |

The most important consequence for a beginner: when a method signature asks for an `Attributes` or returns an `APISpan`, the type is already in scope from your single import. You never need a second `import`, and you can never accidentally bind to the wrong OTel vendor.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L38)

## Re-Exported Core Seam Types

Two symbols are re-exported from the core `zuraffa` package rather than from the OTel vendor. They exist so the companion and the core can talk without the core taking a heavy dependency. `SimulationSpanCapture` is the lightweight interface the core defines for capturing spans, and `SpanSnapshot` is the plain data record (name, status, attributes) that the in-memory exporter produces. You meet both when you assert on captured spans in tests, and they are covered in depth in [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter).
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L40-L40)

## This Package's Own Public API

The six whole-file exports are the classes and functions you actually invoke. The table lists the single top-level symbol each module contributes, so you can predict what an import gives you.

| Export module | Public symbol | Kind | Role |
|---|---|---|---|
| `src/facade.dart` | `ZuraffaObservability` | class (static-only) | Startup facade: `init`, `enableOtelReporting`, `installGlobalErrorCapture`. |
| `src/otel_tracer.dart` | `OtelTracer` | singleton class | Create and manage spans; read active trace/span IDs. |
| `src/otel_failure_reporter.dart` | `OtelFailureReporter` | class | Turn each `AppFailure` into an error span. |
| `src/telemetry_hook.dart` | `TelemetryHook` | class (a `Hook`) | Auto-wrap every `UseCase` in a span. |
| `src/otel_adapter.dart` | `OtelAdapter` | final class | In-memory capture-and-assert exporter for tests. |
| `src/test_capture.dart` | `initializeOtelForCapture` | top-level function | Boot the SDK for span capture in tests. |

`ZuraffaObservability` is a private-constructor class (`ZuraffaObservability._()`) that exposes only static members, so you never instantiate it — you call `ZuraffaObservability.enableOtelReporting(...)` directly. `OtelTracer` is a singleton reached via `OtelTracer.instance`. Both patterns are covered in [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting) and [Tracing Business Operations with OtelTracer](4-tracing-business-operations-with-oteltracer).
Sources: [facade.dart](lib/src/facade.dart#L14-L53), [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L89)

## Why Re-Exports Instead of Direct Imports

The `show` clause is the enforcement mechanism of the sealed facade. Because the barrel enumerates every re-exported vendor symbol, two guarantees follow. First, a vendor upgrade can only change the consumer-visible surface if someone edits this file — the change is reviewed in one place. Second, a consumer literally cannot reach an unlisted vendor type through this package, so the coupling stays minimal. The library doc comment states this rationale directly: consumers previously "reached past this package for `Attributes` and `Context` and had to migrate in lockstep," which is exactly the failure mode the enumerated re-export prevents.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L38)

## Where to Go Next

Now that you know the shape of the surface, follow the catalog to see each symbol in action. Start with [Quick Start: From pubspec to Your First Exported Span](2-quick-start-from-pubpubspec-to-your-first-exported-span) for the smallest working program, then move to [Tracing Business Operations with OtelTracer](4-tracing-business-operations-with-oteltracer) to learn the span lifecycle methods (`startSpan`, `trace`, `traceSync`) that dominate the `OtelTracer` surface. When you want to know how the attributes you pass are named and structured, continue to [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions). For the reasoning behind why the value types live behind a sealed facade at all, read [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package).