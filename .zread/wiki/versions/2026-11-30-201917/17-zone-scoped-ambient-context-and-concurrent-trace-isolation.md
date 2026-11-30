This page explains the single mechanism that makes `OtelTracer` both **ambient** and **concurrency-safe**: the active span is not a mutable global, but a value stored in the current Dart `Zone`. Understanding this one fact answers three questions at once — why a span started deep in one call is readable by nested async code that never received it, why two in-flight traces never read each other's span, and why activation never leaks back into the parent zone. The scope here is the *context propagation machinery* itself; the span lifecycle API (`startSpan` vs `trace`) is covered in [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation), and the formal parity proofs are catalogued in [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs).

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L127-L151), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L38)

## First Principle: The Active Span Is a Zone Value, Not a Global

The pre-migration Workiva shim activated a span by mutating a shared context object and reading it back ambiently. dartastic keeps the same *promise* — read the active span with no explicit passing — but swaps the *mechanism*: the active `Context` is stored as a value inside `Zone.current`, under a private key that consumers cannot forge. `Context.current` resolves in a fixed search order — the current zone's value first, then a global fallback, then the immutable root — so the zone always wins whenever code runs inside an activated computation. Because a `Zone` is the one construct in Dart that is *automatically inherited by every asynchronous callback scheduled within it*, storing the span there means the span propagates across `await` boundaries for free, with no manual threading of a span argument. This is the architectural pivot the entire dartastic migration exists to preserve.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L127-L140), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L1-L20)

```mermaid
flowchart TD
    A["Code calls OtelTracer.trace('name', fn)"] --> B["parentContext = Context.current<br/>(captured BEFORE fork)"]
    B --> C["span = startSpan(name, parentContext)"]
    C --> D["parentContext.withSpan(span)<br/>returns a NEW Context carrying the span"]
    D --> E[".run(fn) forks a Zone<br/>zoneValues = { _zoneKey: newContext }"]
    E --> F["Inside fn: Context.current<br/>reads Zone.current[_zoneKey]"]
    F --> G["Nested async callbacks inherit<br/>the same Zone value"]
    G --> H["span.end() on success /<br/>endSpanWithError on throw"]
```

## Activation Is a Zone Fork

Activation and creation are deliberately separate steps. `startSpan` only *creates* a span as a child of the current context and never activates it; it is `trace` and `traceSync` that make a span ambient, and they do so by calling `withSpan(span)` to derive a new context and then `.run(...)` / `.runSync(...)` to fork a zone that carries it. The fork is scoped to the wrapped computation: the new zone value is visible to everything the computation schedules, and to nothing outside it. This is why the tracer's own doc comments describe nested async reads as working "because activation is zone-scoped" — the async chain stays inside the forked zone, so `Context.current` keeps resolving to the activated span at every hop.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L217-L284), [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L195)

| Concern | `startSpan` | `trace` / `traceSync` |
| --- | --- | --- |
| Creates a span | Yes | Yes (delegates to `startSpan`) |
| Activates the span ambiently | **No** | **Yes**, via `withSpan(...).run/runSync` |
| Zone forked | No | Yes, carrying the new context |
| Visible to nested async code | Only if you activate it yourself | Yes, automatically |
| Lifecycle management | Caller ends the span | Auto-ends; error status on throw |

## Concurrent Trace Isolation

Because each activation forks its *own* zone, two traces running concurrently occupy two sibling zones with two distinct `_zoneKey` values, and neither can observe the other's span. The parity test makes this concrete: it launches two "missions" through `Future.wait`, each calling `trace` with a different `delayMs` so their async bodies interleave, then reads the ambient span from inside each after two `Future.delayed` hops. Every mission reads back **its own** span — matching both by name and by span id — the two span ids are asserted to differ, and the parent zone is confirmed to see no span at all. The interleaving is the important part: it proves isolation holds precisely when a shared mutable global would have produced cross-contamination.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L124), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L39-L45)

```mermaid
flowchart LR
    subgraph Parent["Parent Zone — no span"]
        P["Future.wait([...])"]
    end
    P --> ZA["Fork Zone A<br/>_zoneKey -> Context(span=alpha)"]
    P --> ZB["Fork Zone B<br/>_zoneKey -> Context(span=beta)"]
    ZA --> RA["mission('alpha', 15ms)<br/>reads span alpha"]
    ZB --> RB["mission('beta', 1ms)<br/>reads span beta"]
    RA -. "no shared state" .- RB
    RA --> CHK["alpha.spanId != beta.spanId<br/>parent.span == null"]
    RB --> CHK
```

## The Parent-Capture Ordering Invariant

Isolation is only half the correctness story; correct *parenting* is the other half. `trace` and `traceSync` capture `Context.current` into a local `parentContext` **before** forking, then start the child span against that captured parent and activate it in a zone derived from the same parent. This ordering guarantees the new span is linked as a child of whatever span was active at the call site, even though activation immediately replaces the ambient span inside the fork. Reversing the order — reading `Context.current` after the fork — would parent the child to itself or to the wrong span. The invariant is subtle because it is invisible in the happy path and only surfaces under nesting, which is exactly why the parity test nests an outer span and asserts the inner reads are consistent with the outer span id.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L237-L257), [otel_tracer.dart](lib/src/otel_tracer.dart#L266-L284)

## Reading the Ambient Context

Consumers never pass a span; they read the ambient one. `OtelTracer.currentSpanContext` reads `Context.current.spanContext` and returns it only when valid, while `currentTraceId` and `currentSpanId` derive their hex strings from that context and guard against the all-zeros invalid id. The static `spanFromContext` is the sealed replacement for the OTel packages' `spanFromContext(Context())` call, so a consumer that once imported an OTel package for that single read now imports only this package. All of these are pure reads of the current zone's value — which is why they return `null` outside any activated computation and never throw.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L95-L151), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L18)

| Accessor | Returns | Invalid/empty behavior |
| --- | --- | --- |
| `currentSpanContext` | `SpanContext?` of the ambient span | `null` if missing or not valid |
| `currentTraceId` | 32-hex W3C trace id | `null` if missing or all-zeros |
| `currentSpanId` | 16-hex W3C span id | `null` if missing or all-zeros |
| `currentSpan` | The ambient `APISpan?` | `null` when none active |
| `spanFromContext([ctx])` | The span in `ctx` or ambient | `null` when none |

## The Isolation Boundary: Nothing Leaks Back

The final guarantee is directional: activation flows *into* the forked computation and never *out* of it. The parity test asserts this explicitly at both the async and sync boundaries — after `trace` completes, and after `traceSync` returns, `_readAmbient().span` is `null` in the parent zone. This is the behavioral contract that lets a library like this wrap arbitrary user code in a span without corrupting the caller's context, and it is the same zone discipline that the global error capture relies on when it forks the current zone to funnel escaped errors (see [Forking the Zone: How Escaped Errors Reach Both Logs and Spans](23-forking-the-zone-how-escaped-errors-reach-both-logs-and-spans)). Note that the automatic `TelemetryHook` path deliberately uses `startSpan` and stashes the span in hook metadata rather than activating it, so use-case spans are created and ended without forking a zone at all — a different lifecycle choice covered in [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering).

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L120-L142), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L134), [facade.dart](lib/src/facade.dart#L104-L119)

## Where to Go Next

Having established *why* the ambient context is zone-scoped and concurrency-safe, continue to [Stamping Artifacts with Active Trace and Span Identifiers](18-stamping-artifacts-with-active-trace-and-span-identifiers) to see how `currentTraceId` / `currentSpanId` are consumed to stamp stored artifacts, or return to [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation) for the full lifecycle API. For the executable proofs behind every claim on this page, read [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs).