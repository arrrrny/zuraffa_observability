The dartastic migration replaced the OpenTelemetry base under this package without changing a single line of consumer code — and one test file is the entire reason that was safe. `test/zone_context_parity_test.dart` is a **behavioral contract test**: it does not assert on how spans are activated internally, but on the *observable promise* consumers depend on — that a span started deep in one call is readable ambiently, with no explicit passing, across async hops, across concurrent traces, and across the synchronous path. This page dissects those guarantees and the exact proofs that pin them, treating the test as executable specification for the ambient-context contract. The underlying zone mechanism itself is covered in [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation); here the focus is the *evidence*.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L1-L21), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L47-L66)

## The Migration This Test Exists to Guard

The file's own header states its reason for being: it is "the zone-context parity test the dartastic migration exists for," added in the commit that swapped the base to `dartastic_opentelemetry 1.1.0-beta.17` (issue #4). Before the swap, the Workiva `opentelemetry` re-export shim activated a span by *mutating* a shared context and attaching it to the Dart zone — `contextWithSpan(Context(), span)` plus `Context.attach`, read back ambiently with `spanFromContext(Context())`. Consumers, notably the downstream `zik_zak` app, depend on that ambient read inside widget builds and nested async closures (listing sheets, parsing/scrape providers) and never pass a span explicitly.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L1-L13), [otel_tracer.dart](lib/src/otel_tracer.dart#L145-L151)

dartastic keeps the *promise* — read the active span with no explicit passing — but swaps the *mechanism*: `startSpan` no longer activates, and activation becomes `withSpan`, i.e. `Context#run` / `Context#runSync`, which fork a zone carrying the context. The migration's risk is therefore not "does it compile" but "did the ambient read survive the mechanism swap." The parity test is the proof that it did.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L10-L20), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L257)

```mermaid
flowchart LR
    subgraph OLD["Pre-migration — Workiva shim"]
        O1["contextWithSpan(Context(), span)"] --> O2["Context.attach"]
        O2 --> O3["read: spanFromContext(Context())"]
    end
    subgraph NEW["dartastic"]
        N1["startSpan (no activation)"] --> N2["withSpan(span)"]
        N2 --> N3["Context.run / runSync<br/>forks a Zone"]
        N3 --> N4["read: Context.current.span"]
    end
    O3 -. "same observable promise" .-> N4
```

## The Parity Harness: A Live SDK, a Discarding Exporter

Activation is an SDK behavior, not a pure-Dart one, so the parity tests cannot run against a no-op tracer — they must run against a live dartastic SDK. `setUpAll` therefore calls `otel.OTel.initialize` directly with `serviceName: 'zone-parity-test'`, a `SimpleSpanProcessor` wrapping a `_DiscardingExporter`, metrics and logs disabled, and `detectPlatformResources: false`; `tearDownAll` calls `otel.OTel.reset()`. This is the same global provider that `OtelFailureReporter.initialize()` installs in production, which is precisely why the test is representative rather than a mock.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L48-L66), [facade.dart](lib/src/facade.dart#L43-L76)

The exporter is deliberately inert. `_DiscardingExporter` implements the real `otel.SpanExporter` interface but keeps nothing — `export`, `forceFlush`, and `shutdown` are all empty — because every assertion in this file reads the *ambient context*, never what an exporter received. That is the dividing line from [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter): the `OtelAdapter` proves *what spans were produced*; the parity test proves *what the ambient read sees while code runs*.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L146-L157), [otel_adapter.dart](lib/src/otel_adapter.dart#L13-L38)

| Harness choice | Value in the parity test | Why it matters |
| --- | --- | --- |
| SDK boot | `OTel.initialize` (live, global) | Activation is SDK behavior; a no-op tracer cannot prove parity |
| Span processor | `SimpleSpanProcessor` | Per-span, synchronous export path — no batching to wait on |
| Exporter | `_DiscardingExporter` (keeps nothing) | Assertions target ambient context, not exported spans |
| Metrics / logs | Both `false` | Only the trace/activation path is under test |
| Platform resources | `detectPlatformResources: false` | Keeps the global resource deterministic |
| Teardown | `await OTel.reset()` | Honors the process-wide singleton contract (see next page) |

The singleton discipline here is the same one documented in [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton): because dartastic keeps one global SDK per process, the reset in `tearDownAll` is mandatory, not cosmetic. Note the parity test boots the SDK *directly* rather than through the `initializeOtelForCapture` seam, because it needs the `SimpleSpanProcessor` wiring with its own discarding exporter and is specifically exercising activation, not the seam.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L53-L66), [test_capture.dart](lib/src/test_capture.dart#L29-L42)

## The Ambient-Read Probe: Modeling the Consumer

Every guarantee is expressed through one small probe that imitates how a real consumer reads context. The `AmbientRead` typedef captures the three things a consumer cares about — the span handle, its `SpanContext`, and its name — and `_readAmbient()` reads them straight off `Context.current` with no span argument, exactly as `zik_zak` does inside a build. `_readAmbientAsync()` wraps that read in two nested `Future<void>.delayed(Duration.zero)` hops, reproducing the shape of a widget build or a scrape/parsing provider that yields to the event loop before reading.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L29-L45)

```mermaid
flowchart TD
    A["_readAmbient()"] --> B["context = Context.current"]
    B --> C["span = context.span"]
    C --> D["spanContext = context.spanContext"]
    D --> E["name = span?.name"]
    E --> F["AmbientRead(span, spanContext, name)"]
    G["_readAmbientAsync()"] --> H["await Future.delayed(zero)"]
    H --> I["await Future.delayed(zero)"]
    I --> A
```

## Guarantee 1 — Ambient Read Survives Nested Async

The first test starts a span through `OtelTracer.trace('zone-context.outer', ...)`, and inside the wrapped computation records `tracer.currentSpanId`, then reads ambiently both immediately (`afterFirstHop`) and after two async hops (`afterSecondHop`). The assertions pin the full promise: both reads are non-null, both report the name `zone-context.outer`, both report a `spanId` equal to the id the tracer saw internally, the post-hop read still carries a non-null span, and its `spanContext.isValid` is `true`. Nothing was passed down — the span is ambient across the async boundary.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L68-L92), [otel_tracer.dart](lib/src/otel_tracer.dart#L118-L140)

| Assertion | Proves |
| --- | --- |
| `afterFirstHop.name == 'zone-context.outer'` | The ambient read sees the started span synchronously |
| `afterSecondHop.name == 'zone-context.outer'` | The span survives two async hops with no explicit passing |
| `spanId == spanIdSeenInside` (both hops) | The ambient span *is* the tracer's span, not a fresh one |
| `afterSecondHop.span != null` | The handle, not just the id, crosses the async boundary |
| `spanContext.isValid == true` | The crossed context is a valid W3C context |

## Guarantee 2 — Concurrent Traces Never Bleed

The second test launches two "missions" through `Future.wait`, each calling `trace` with a different name and a different delay (`alpha` at 15 ms, `beta` at 1 ms) so their lifetimes genuinely overlap. Each mission records its own `currentSpanId` and its own ambient read after async hops. The test then asserts each mission read back *its own* span by name and by id, that `alpha`'s and `beta`'s span ids differ, and — the directional half — that the parent zone's `_readAmbient().span` is `null`. Isolation is thus proven in both directions: no cross-read between siblings, and no leak back into the parent.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L124)

```mermaid
flowchart LR
    P["Parent zone — span == null"] --> ZA["Fork A: trace('...alpha')"]
    P --> ZB["Fork B: trace('...beta')"]
    ZA --> RA["reads name alpha, id A"]
    ZB --> RB["reads name beta, id B"]
    RA --> C1["alpha.id != beta.id"]
    RB --> C1
    RA --> C2["parent.span == null"]
    RB --> C2
```

## Guarantee 3 — The Synchronous Path Is Symmetric

The third test proves `traceSync` behaves identically for synchronous code. It calls `tracer.traceSync('zone-context.sync', () { ... return 42; })`, records `currentSpanId` and an ambient read inside the callback, and asserts the return value is `42`, the inside read reports the name `zone-context.sync` with a matching span id, and the parent zone's ambient span is again `null`. This closes the last gap: the async activation (`run`) and the sync activation (`runSync`) are two code paths in the tracer, and the parity test exercises both so neither can silently diverge.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L126-L142), [otel_tracer.dart](lib/src/otel_tracer.dart#L260-L284)

| Path | Tracer method | Activation call | Parity test |
| --- | --- | --- | --- |
| Async | `trace` | `withSpan(span).run(...)` | Guarantee 1 & 2 |
| Sync | `traceSync` | `withSpan(span).runSync(...)` | Guarantee 3 |

## What the Parity Test Deliberately Does Not Prove

The test's scope is intentionally narrow, and its boundaries are as important as its assertions. It never inspects exported spans — the discarding exporter guarantees that — so questions of span *content*, attributes, and status belong to [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter). It never re-tests the `initializeOtelForCapture` seam, so the singleton/reset contract belongs to [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton). And it treats the zone-fork activation mechanism as a given, so the *why* behind `withSpan(...).run` belongs to [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation) and the lifecycle split between `startSpan` and `trace` to [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation). The parity test is the contract, not the implementation.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L146-L157), [test_capture.dart](lib/src/test_capture.dart#L1-L28)

## Where to Go Next

With the ambient-context contract proven, the natural next step is to see how spans are verified against a real collector rather than a discarding sink — continue to [Integration Testing Against a Live OTLP Collector](28-integration-testing-against-a-live-otlp-collector). To understand the migration that motivated this test in the first place, read [The dartastic Migration: Replacing the Workiva opentelemetry Shim](15-the-dartastic-migration-replacing-the-workiva-opentelemetry-shim).