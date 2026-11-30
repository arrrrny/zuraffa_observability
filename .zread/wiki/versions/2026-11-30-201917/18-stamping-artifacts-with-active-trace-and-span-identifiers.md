Every artifact a Zuraffa application persists — a saved record, a generated file, a cached response — becomes far more useful when it can be traced back to the exact execution that produced it. This page explains the mechanism by which `zuraffa_observability` reads the **active** W3C trace and span identifiers out of the ambient execution context and hands them to the core `ArtifactPublisher`, so that any stored artifact carries the `trace_id` / `span_id` needed to jump straight to its trace in Jaeger or Grafana. The scope here is narrow and deliberate: how the identifiers are read, where they are injected, when they are (and are not) available, and the guarantees the test suite pins down. The lifecycle of the spans themselves is covered in [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation), and the ambient-context mechanics in [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation).

## The Two Halves of Stamping

Stamping is not a single call — it is a **producer** and a **consumer** joined by a single injection point. The producer is `OtelTracer`, which knows how to read the currently active span context. The consumer is the core package's `ArtifactPublisher`, which owns the artifact lifecycle and needs an identifier pair at publish time. `zuraffa_observability` never reaches into artifact storage; it simply installs a provider closure on the publisher during OpenTelemetry bootstrap, and that closure reads the ambient identifiers lazily each time an artifact is published.

```mermaid
flowchart LR
    subgraph Core["zuraffa (core)"]
        AP["ArtifactPublisher.instance"]
        Store[("Artifact storage\n+ trace_id / span_id")]
    end
    subgraph Companion["zuraffa_observability"]
        Init["OtelFailureReporter.initialize()"]
        Provider["spanContextProvider closure"]
        Tracer["OtelTracer\ncurrentTraceId / currentSpanId"]
    end
    subgraph Runtime["dartastic runtime"]
        Ctx["Context.current\n(zone-scoped active span)"]
    end

    Init -->|"installs"| Provider
    Provider -.->|"assigned to"| AP
    AP -->|"calls provider at publish time"| Provider
    Provider -->|"reads"| Tracer
    Tracer -->|"reads ambient"| Ctx
    AP -->|"writes ids onto"| Store
```

The critical design property is the **arrow direction from `ArtifactPublisher` back to the provider**: the publisher does not hold a snapshot of identifiers captured at bootstrap. It holds a function it invokes at the moment of publication, which is what allows the stamped identifiers to reflect whatever span happens to be active in the zone doing the publishing.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L112-L118), [otel_tracer.dart](lib/src/otel_tracer.dart#L61-L66)

## Reading the Active Identifiers

`OtelTracer` exposes three ambient accessors that together form the read side of stamping. `currentSpanContext` is the foundation: it reads `Context.current.spanContext` — the span dartastic activated in the current zone — and returns it only when it is non-null and `isValid`, otherwise `null`. On top of it, `currentTraceId` and `currentSpanId` stringify the context's `traceId` and `spanId` and apply a defensive filter: a value matching the all-zeros pattern `^0+$` is treated as the invalid sentinel and collapsed to `null`. Every accessor is wrapped in a `try`/`catch` that returns `null` on any failure, so a consumer stamping an artifact can never be broken by a telemetry read.

| Accessor | Returns | Format | Null when |
| --- | --- | --- | --- |
| `currentSpanContext` | `SpanContext?` | 128-bit trace + 64-bit span | No active span, or context not `isValid` |
| `currentTraceId` | `String?` | 32 lowercase hex chars | No active span, all-zeros id, or any read error |
| `currentSpanId` | `String?` | 16 lowercase hex chars | No active span, all-zeros id, or any read error |

The all-zeros guard matters because dartastic's no-op and pre-activation states surface an *invalid* context whose identifiers are zero-filled rather than absent; without the regex filter, artifacts would be stamped with a syntactically valid but meaningless `00000000...` trace id that resolves to nothing in the backend.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L95-L140)

## The Wiring Point: spanContextProvider

The single line that connects producer to consumer lives in `OtelFailureReporter.initialize()`. After dartastic's global provider is installed, the reporter assigns `ArtifactPublisher.instance.spanContextProvider` a closure that returns a Dart **record** of the shape `({String? traceId, String? spanId})`, populated from `OtelTracer.instance.currentTraceId` and `currentSpanId`. Because the closure is only *invoked* when an artifact is published, the identifiers are resolved against the live ambient context at that instant — not frozen at bootstrap time when no span is yet active.

This wiring runs as a side effect of the one-call bootstrap: `ZuraffaObservability.enableOtelReporting` calls `Zuraffa.addFailureReporter(OtelFailureReporter(...))`, which drives `initialize()`. There is no separate "enable stamping" step for the developer to remember; opting into OTLP reporting opts into artifact stamping by construction.

```mermaid
sequenceDiagram
    participant Dev as App startup
    participant Facade as ZuraffaObservability
    participant Reporter as OtelFailureReporter
    participant Pub as ArtifactPublisher
    participant Tracer as OtelTracer
    participant Zone as Zone Context

    Dev->>Facade: enableOtelReporting(...)
    Facade->>Reporter: addFailureReporter → initialize()
    Reporter->>Pub: spanContextProvider = closure
    Note over Pub: closure stored, not yet called
    Dev->>Pub: publishArtifact(...) (inside a trace)
    Pub->>Pub: invoke spanContextProvider()
    Pub->>Tracer: currentTraceId / currentSpanId
    Tracer->>Zone: Context.current.spanContext
    Zone-->>Tracer: active SpanContext
    Tracer-->>Pub: (traceId, spanId)
    Pub-->>Dev: artifact stored with trace_id / span_id
```

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L72-L119), [facade.dart](lib/src/facade.dart#L43-L76)

## When Stamping Actually Sees an ID

Because the identifiers are read from the *ambient* zone context, stamping only produces a non-null pair while a span is **active** in the publishing zone. Activation is the responsibility of `OtelTracer.trace` and `traceSync`, which wrap the computation in `parentContext.withSpan(span).run(...)` / `runSync(...)`. Inside that wrapper — including in nested `async` hops that never received the span explicitly — `currentTraceId` and `currentSpanId` resolve to the active span's ids. Outside any such wrapper, or before the SDK is initialized, both accessors return `null` and the artifact is simply stored without a trace reference.

| Situation | `currentTraceId` / `currentSpanId` | Artifact stamped? |
| --- | --- | --- |
| Publishing inside `trace` / `traceSync` | Active span's ids | Yes — full pair |
| Publishing in nested async under `trace` | Same active span's ids (zone-scoped) | Yes — full pair |
| Publishing with only `startSpan` (never activated) | `null` | No |
| Publishing before `enableOtelReporting` / SDK init | `null` | No |
| Publishing concurrently in two traces | Each zone sees its own span's ids | Yes — isolated per zone |

The distinction between `startSpan` (which creates but does **not** activate) and `trace` / `traceSync` (which activate) is the single most common reason a developer sees unstamped artifacts; it is the same distinction dissected in [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation).

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L217-L284), [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L14-L29)

## The Reverse Link: artifact.published Span Event

Stamping solves navigation *from storage back to the trace*. The failure reporter completes the loop in the opposite direction. In `reportBatch`, when a failure report carries a non-empty `artifactId` attribute — set by a companion that published an artifact for this failure — the reporter adds an `artifact.published` event to the failure span, tagged with `artifact.id`. The result is a **bidirectional bridge**: the artifact knows its `trace_id` / `span_id`, and the span knows its `artifact.id`, so an engineer starting from either end can reach the other.

```mermaid
flowchart LR
    A["Stored artifact\ntrace_id / span_id"] -->|"navigate to trace"| B["Failure / use-case span"]
    B -->|"artifact.published event\nartifact.id"| A
```

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L161-L171)

## Guarantees and Edge Cases

The stamping contract is intentionally total — it never throws and never fabricates an id. The table below enumerates the guarantees a consumer can rely on, each of which is exercised by the test suite.

| Guarantee | Mechanism | Proof |
| --- | --- | --- |
| Reads never throw | `try`/`catch` → `null` in every accessor | [otel_tracer.dart](lib/src/otel_tracer.dart#L103-L140) |
| Invalid (all-zeros) ids are suppressed | `RegExp(r'^0+$')` filter | [otel_tracer.dart](lib/src/otel_tracer.dart#L107-L121) |
| Null before any span is active | Ambient context is empty pre-activation | [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L26-L28) |
| Nested async sees the same active id | Zone-scoped activation via `withSpan.run` | [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L68-L92) |
| Concurrent traces never cross-stamp | Per-zone activation isolation | [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L124) |
| `traceSync` stamps synchronously | `withSpan.runSync` activation | [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L126-L142) |
| Consumers import no OTel package | `Context` / `SpanContext` re-exported by the sealed facade | [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L38) |

The concurrent-trace guarantee is the one most worth internalizing: because activation lives in the zone, two in-flight operations never read each other's identifiers, so an artifact published by mission *alpha* can never be stamped with mission *beta*'s span id — the parity test asserts exactly this by giving the two missions different delays and confirming each reads back its own name and id.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L124), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L38)

## Where to Go Next

With the stamping mechanism understood, the natural next steps are the surrounding tracing and export machinery. To see how the spans that get stamped are created and activated, read [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation) and [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation). To follow the identifiers all the way to the wire, continue to [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter) and [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions). For the in-memory technique used to assert on stamped output without a live collector, see [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter).