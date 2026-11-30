This page explains the single deliberate design decision that governs the entire public surface of `zuraffa_observability`: the package re-exports a curated set of OpenTelemetry value types from its one library entry point, so a downstream application imports **only** `package:zuraffa_observability/zuraffa_observability.dart` and never reaches past the facade for `Attributes`, `Context`, or a span handle. Understanding this boundary is the prerequisite for reading every other Deep Dive page, because it is the reason the package — not the consumer — owns the choice of which OTel base library is in use. We will look at what the facade is, what it deliberately seals, the migration pain that motivated it, and the sealed replacements it provides for the few calls that used to force a direct OTel import.

## The One Import That Matters
A consumer of this package writes exactly one import line, and that line resolves to a single `library` file that composes the whole capability. The entry point re-exports the package's own modules — the facade, the tracer, the failure reporter, the telemetry hook, the test capture, and the adapter — alongside a hand-picked selection of OTel value types. There is no second import to remember, and no vendor package name to keep in the consumer's `pubspec.yaml`. The `example/README.md` states the contract plainly: the span, attribute, and context value types are re-exported from this package "so you never import an OTel package directly."
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L1-L48), [README.md](example/README.md#L1-L6)

The following diagram shows the import topology the facade enforces. The consumer sits on the left and depends on a single edge into the sealed facade. The vendor OTel package (`dartastic_opentelemetry`) sits behind the facade on the right; the dashed red edge is the dependency the design forbids — a consumer reaching directly for the vendor package.

```mermaid
graph LR
    Consumer["Consumer app<br/>import zuraffa_observability.dart"] -->|allowed| Facade["Sealed facade<br/>lib/zuraffa_observability.dart"]
    Facade -->|re-exports value types| Vendor["dartastic_opentelemetry<br/>(OTel base, hidden)"]
    Consumer -.->|forbidden: never import| Vendor
    style Consumer fill:#e8f0fe,stroke:#4285f4
    style Facade fill:#e6f4ea,stroke:#34a853
    style Vendor fill:#fce8e6,stroke:#ea4335
```

The single public entry point is the file `lib/zuraffa_observability.dart`, whose `export` directives pull in every module the consumer is allowed to touch. The dependency that the facade wraps is declared once, in `pubspec.yaml`, as `dartastic_opentelemetry: 1.1.0-beta.17` — a fact the consumer never needs to know.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L42-L47), [pubspec.yaml](pubspec.yaml#L11-L14)

## What "Sealed" Actually Seals
The word *sealed* here does not mean Dart's `sealed` class modifier; it means the public surface is a **closed allowlist**. The re-export from the vendor package uses a `show` clause that names each type explicitly, and anything not named stays internal to the package. This is a curated boundary between two categories of vendor type: the value types a consumer legitimately handles, and the SDK plumbing that only the package itself should touch.

The table below draws that line using the actual export list. The left column is re-exported and therefore part of the consumer's vocabulary; the right column is imported by the package's own source files but deliberately omitted from the `show` clause, so it remains sealed.

| Re-exported (consumer-facing value types) | Sealed internal (SDK / plumbing types) |
|---|---|
| `APISpan`, `APITracer`, `APITracerProvider` | `OTelAPI` (global provider access) |
| `Attribute`, `Attributes` | `SpanExporter`, `SimpleSpanProcessor` |
| `Context`, `ContextKey`, `SpanContext` | `BatchSpanProcessor` |
| `SpanKind`, `SpanStatusCode` | `OtlpHttpSpanExporter`, `OtlpHttpExporterConfig` |
| `SpanId`, `TraceId`, `TraceFlags`, `TraceState` | `TracerProvider` (concrete SDK provider) |
| `SpanEvent`, `SpanLink`, `OTel` | |

The evidence for this being deliberate rather than accidental is that `OTelAPI`, `SimpleSpanProcessor`, `SpanExporter`, `BatchSpanProcessor`, and the OTLP exporter types are all imported and used inside the package's implementation, yet none of them appear in the entry point's `show` list. The consumer is handed the *nouns* it needs to describe a span and its attributes, but never the *machinery* that boots the SDK or ships bytes over the network.
Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L38), [otel_tracer.dart](lib/src/otel_tracer.dart#L5-L17), [test_capture.dart](lib/src/test_capture.dart#L1-L2), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L1-L11)

## The Leak That Made the Swap Expensive
The facade is a direct response to a real, paid-for mistake, and understanding that history is the fastest way to value the boundary. The package previously built on the deprecated `opentelemetry` package (the Workiva re-export shim). When the base moved to `dartastic_opentelemetry` — the CNCF donation candidate now maintained by the OpenTelemetry Dart & Flutter SIG — the migration was expensive precisely because consumers had been reaching past the package for `Attributes` and `Context`. Because those types leaked into consumer code, every downstream app had to migrate in lockstep, with no compile-time nudge from the package that actually owned the choice.

The doc comment on the entry point names this failure mode explicitly: the leak "is what made the `opentelemetry` → `dartastic` swap expensive." The sealed facade converts a silent, cross-repo coupling into a single-file change. When the base library changes again, the package edits one `show` clause and one `pubspec.yaml`, and the consumer's source is untouched.

```mermaid
graph TD
    subgraph Before["Before the facade (leaky)"]
        C1["Consumer code"] -->|imports| OT1["opentelemetry shim"]
        C1 -->|imports| ATTR1["Attributes / Context"]
    end
    subgraph After["After the facade (sealed)"]
        C2["Consumer code"] -->|imports only| F2["zuraffa_observability"]
        F2 -->|swaps base freely| OT2["dartastic_opentelemetry"]
    end
    style OT1 fill:#fce8e6,stroke:#ea4335
    style ATTR1 fill:#fce8e6,stroke:#ea4335
    style F2 fill:#e6f4ea,stroke:#34a853
```

The table below contrasts the two migration experiences the facade is designed to separate — the lockstep cost consumers used to bear versus the isolated change they now avoid.

| Dimension | Without the facade (leaky) | With the sealed facade |
|---|---|---|
| Consumer imports | Vendor OTel package + this package | This package only |
| Base-library swap | Every consumer migrates in lockstep | One `show` clause + `pubspec.yaml` edit |
| Compile-time nudge | None — silent breakage | Package boundary absorbs the change |
| Owner of the OTel choice | Diffused across all consumers | The package alone |

Sources: [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L17), [CHANGELOG.md](CHANGELOG.md#L7-L25)

## Sealed Replacements for Escape-Hatch Calls
A facade is only airtight if the handful of operations that used to *require* a direct OTel import are also routed through it. Two such escape hatches existed: reading the ambient span from the current context, and reading the active span/span-context for stamping artifacts. The package closes both with first-class replacements that live on `OtelTracer`, so the consumer's "one import" holds even for these low-level reads.

`OtelTracer.spanFromContext([Context])` is documented as "the sealed replacement for the OTel packages' `spanFromContext(Context())`" — a consumer that previously imported a vendor API file for that single call now imports nothing but this package. Likewise, `currentSpanContext` and `currentSpan` read the ambient span and its W3C identifiers without the consumer ever naming a `Context` type from the vendor package. These are the pressure-release valves that keep the allowlist from springing a leak under real usage.
Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L127-L151)

The interaction diagram below shows how these sealed accessors sit between the consumer and the vendor context, so ambient-context reads never cross the facade boundary directly.

```mermaid
classDiagram
    class Consumer
    class OtelTracer {
        +spanFromContext(Context?) APISpan?
        +currentSpanContext SpanContext?
        +currentSpan APISpan?
        +startSpan(name, Attributes?, SpanKind) APISpan
        +trace(name, fn, Attributes?) Future~T~
    }
    class VendorContext {
        <<dartastic Context>>
    }
    Consumer --> OtelTracer : only import
    OtelTracer --> VendorContext : reads internally
    style OtelTracer fill:#e6f4ea,stroke:#34a853
    style VendorContext fill:#fce8e6,stroke:#ea4335
```

Note that the public method signatures themselves speak in the re-exported vocabulary: `startSpan` returns `APISpan` and takes `Attributes?` and `SpanKind`, and `trace` / `traceSync` accept the same. A consumer calling these methods is already using the value types the facade re-exports, which is exactly why the re-export list and the method signatures are designed to agree.
Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L178-L195), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L236)

## The Test Seam Is Sealed Too
The same sealing principle extends to verification. A consumer that wants to assert on span names, attributes, and status does not import the vendor SDK to install an in-memory exporter; it uses the package's own sealed test seam. `initializeOtelForCapture(SpanExporter, ...)` boots the SDK with a single span processor, and the `OtelAdapter` — exported from the entry point — implements the vendor `SpanExporter` interface while also satisfying core's light `SimulationSpanCapture` seam. The consumer hands an adapter in and reads captured `SpanSnapshot` records back, never naming a vendor type.

This is what makes the test story consistent with the production story: the same "build it here, assert it here, import nothing external" discipline applies whether the consumer is shipping spans to a collector or capturing them in a unit test. The doc comment on the test seam states the goal directly — a consumer "no longer imports `dartastic_opentelemetry` (or the old `opentelemetry`) directly."
Sources: [test_capture.dart](lib/src/test_capture.dart#L4-L42), [otel_adapter.dart](lib/src/otel_adapter.dart#L4-L13)

## The Payoff: One Owner of the OTel Choice
The sealed facade reduces a fleet-wide architectural risk to a single-file responsibility. Because the consumer's only import is the facade, and the facade's only vendor dependency is declared in `pubspec.yaml`, the package becomes the sole owner of the OpenTelemetry base. The value types the consumer touches are stable nouns; the SDK plumbing that could change between `opentelemetry` and `dartastic` (or any successor) is sealed behind the allowlist. That is the structural guarantee that lets the next base-library migration be a one-file edit instead of a lockstep scramble — the outcome the `7.6.0` migration was reorganized to protect.

To continue building the mental model, read [Module Responsibilities and Dependency Direction](14-module-responsibilities-and-dependency-direction) for how the sealed modules depend on one another, then [The dartastic Migration: Replacing the Workiva opentelemetry Shim](15-the-dartastic-migration-replacing-the-workiva-opentelemetry-shim) for the full story of the swap this facade was built to make cheap. For the value types themselves and the complete re-exported surface, see [Public API Surface and Re-Exported Value Types](29-public-api-surface-and-re-exported-value-types).