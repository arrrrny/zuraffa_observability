Every span in this package is born, optionally made **ambient**, and then ended — but the three entry points on `OtelTracer` divide that lifecycle differently. `startSpan` hands you a span and walks away; `trace` and `traceSync` keep the span alive for the duration of a callback and then close it for you. The dividing line is **activation**: whether the span becomes readable from the surrounding zone without being passed explicitly. This page dissects that line at the level of the dartastic primitives underneath, so you can reason precisely about when a span is current, when it is merely created, and who is responsible for ending it.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L215)

## The Two Lifecycle Contracts
The package exposes exactly three ways to create a span, and they collapse into two contracts. The **manual contract** is `startSpan` plus an explicit `endSpan` / `endSpanWithError` call you own. The **scoped contract** is `trace` (asynchronous) or `traceSync` (synchronous), where the span's lifetime is bound to a callback you supply. The decisive property that separates them is not creation but **activation** — dartastic's `startSpan` deliberately never activates the span it returns, so a bare `startSpan` produces a span that exists but is invisible to ambient reads until you either activate it yourself or wrap it in `trace`.

| Dimension | `startSpan` | `trace` / `traceSync` |
| --- | --- | --- |
| Span created | Yes, immediately | Yes, internally |
| Span activated (ambient) | **No** — never activates | **Yes** — for the callback's duration |
| Who ends the span | You (`endSpan` / `endSpanWithError`) | The wrapper, automatically |
| Error status on throw | Manual — you catch and call `endSpanWithError` | Automatic — caught, recorded, rethrown |
| Return value | The `APISpan` handle | The callback's result (`Future<T>` / `T`) |
| Async support | Caller's responsibility | `trace` (async) and `traceSync` (sync) variants |
| Nested async ambient read | Only if you activate it | Works across `await` hops (zone-scoped) |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L178-L195), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284)

The relationship between the three entry points is not flat — `trace` and `traceSync` are built **on top of** `startSpan`. Both scoped methods capture the ambient context, call `startSpan` with that captured parent, activate the returned span, run the callback, and end the span. `startSpan` is therefore the shared primitive; the scoped methods are lifecycle-management shells around it.

```mermaid
flowchart TD
    A["OtelTracer entry point"] --> B["startSpan(name)"]
    A --> C["trace(name, fn)"]
    A --> D["traceSync(name, fn)"]
    B -->|"returns span, NOT activated"| E["You own endSpan / endSpanWithError"]
    C -->|"captures parent, calls startSpan"| F["withSpan(span).run(fn)"]
    D -->|"captures parent, calls startSpan"| G["withSpan(span).runSync(fn)"]
    F -->|"auto end / endWithError"| H["Span ended"]
    G -->|"auto end / endWithError"| H
    E -->|"manual end"| H
```

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284)

## startSpan: Creation Without Activation
`startSpan` is a thin pass-through to the underlying dartastic tracer, and its most important documented property is a negative one: the span it returns is **not activated**. The method resolves a parent from `parentContext ?? Context.current`, delegates to `_getTracer().startSpan(...)`, and returns the handle — nothing more. Because activation never happens, `currentSpanId` and `currentSpanContext` will not report this span until you either run it inside `Context.current.withSpan(span).run(...)` yourself or hand it to `trace`-style wrapping. This is a deliberate design choice inherited from dartastic, and it is the exact behavioral seam the migration had to preserve.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L195)

The practical consequence is that the manual contract is safe but verbose, and it is easy to leak a span if any code path forgets to end it. The class documentation frames the trade-off directly: prefer `trace` when possible because it handles the lifecycle automatically, and reserve `startSpan` for cases where you need the raw handle — for example, to stash it across callback phases that are not a single lexical scope. The canonical manual pattern is a `try` / `catch` that ends the span on success and routes failures through `endSpanWithError`.

```dart
// Manual contract — you own the end, and the span is never ambient.
final span = OtelTracer.instance.startSpan(
  'inventory.reserve',
  attributes: Attributes.of({'product.id': productId}),
);
try {
  await reserveInventory(productId);
  span.end();
} catch (e, st) {
  OtelTracer.instance.endSpanWithError(span, e, st);
}
```

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L48-L59)

The `TelemetryHook` is the archetypal `startSpan` consumer precisely because its lifecycle is split across three hook phases rather than one lexical block. It starts the span in the `pre` phase, stashes the handle in `context.metadata`, and ends it in the `success` or `failure` phase — a shape that `trace` cannot express because there is no single callback spanning all three phases.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L169)

## trace and traceSync: Activation as Zone Forking
The scoped methods turn the manual contract into an automatic one by adding exactly two things around `startSpan`: **activation** and a **guaranteed end**. `trace` captures `Context.current` as the parent, starts the span against it, then runs the callback inside `parentContext.withSpan(span).run(...)`. `traceSync` is identical except it uses `runSync` for non-async work. The `withSpan(...).run(...)` / `runSync(...)` pair is the activation mechanism: it forks a zone that carries the span as its ambient context, so any code executing inside the callback — including nested async continuations — reads the span back from `Context.current` without it ever being passed as an argument.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L217-L284)

The end is guaranteed by the `try` / `catch` inside the wrapper. On a clean return, `endSpan(span)` runs and the callback's result is returned; if the callback throws, `endSpanWithError(span, e, st)` records the error status and exception before rethrowing. Because the `catch` rethrows, the caller still observes the original failure — the span lifecycle never swallows the error. This is the structural advantage over the manual contract: the happy path, the error path, and the activation are all handled in one place, and the caller only supplies the operation.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L247-L284)

```mermaid
sequenceDiagram
    participant Caller
    participant Tracer as OtelTracer
    participant Ctx as Context (zone)
    participant Span as APISpan

    Caller->>Tracer: trace('cart.checkout', fn)
    Tracer->>Ctx: Context.current (capture parent)
    Tracer->>Span: startSpan(name, parentContext)
    Note over Span: created, NOT yet ambient
    Tracer->>Ctx: parentContext.withSpan(span).run(fn)
    Note over Ctx: zone forked — span now ambient
    Ctx->>Span: fn() executes (awaits allowed)
    alt fn returns
        Ctx->>Span: endSpan(span)
        Ctx-->>Caller: result
    else fn throws
        Ctx->>Span: endSpanWithError(span, e, st)
        Ctx-->>Caller: rethrow
    end
```

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L257)

The synchronous variant matters because activation is not free of ceremony: `traceSync` mirrors `trace` line for line but swaps `.run` for `.runSync` and drops the `async` / `await`, returning a plain `T`. Choosing between them is a mechanical decision driven by whether the wrapped operation is synchronous, not a semantic one — both provide identical activation and end guarantees within their execution model.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L259-L284)

## The Activation Mechanism Underneath
Activation is the single concept that explains every behavioral difference on this page, so it is worth isolating. In dartastic, a span is "current" only when it lives in the ambient `Context` of the executing zone. `withSpan(span)` produces a derived context carrying that span, and `run` / `runSync` execute a callback inside a zone fork seeded with that context. The `currentSpanContext` getter reads `Context.current.spanContext` and filters out invalid (all-zeros) contexts, which is why an ambient read inside `trace` returns the active span while the same read after `startSpan` alone returns `null`.

```mermaid
flowchart LR
    subgraph Manual["startSpan (no activation)"]
        S1["startSpan returns span"] --> S2["Context.current unchanged"]
        S2 --> S3["currentSpanId == null"]
    end
    subgraph Scoped["trace / traceSync (activation)"]
        T1["startSpan returns span"] --> T2["withSpan(span)"]
        T2 --> T3["run / runSync forks zone"]
        T3 --> T4["Context.current carries span"]
        T4 --> T5["currentSpanId == span id"]
    end
```

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L127-L151)

A subtlety that the scoped methods handle for you is **parent capture ordering**. Both `trace` and `traceSync` read `Context.current` *before* forking, so the new span is correctly linked as a child of whatever span was active at the call site. If activation happened before the parent was captured, nested traces would attach to the wrong parent; capturing first is what makes `trace`-inside-`trace` produce a proper parent/child chain rather than a flat set of siblings.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L237-L245)

Because activation is zone-scoped, it survives `await` hops: a span activated by `trace` remains ambient across nested asynchronous continuations that never received the span explicitly. The zone-parity tests assert exactly this — a span started through `OtelTracer.trace` is readable ambiently after two `Future.delayed` hops, and `traceSync` produces the same ambient read for synchronous code. The deeper isolation guarantees (concurrent traces never bleeding into one another) are covered on the [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation) page.

Sources: [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L68-L142)

## Ending a Span: endSpan Versus endSpanWithError
Whichever entry point you use, every span terminates through one of two methods, and the distinction is purely about the recorded status. `endSpan` calls `span.end()` on a clean span. `endSpanWithError` first sets `SpanStatusCode.Error` with the error's string form, records the exception and stack trace, and only then ends the span. Both wrap their work in a `try` / `catch` that logs a warning rather than throwing, so a misbehaving span never crashes the caller — a property that matters most in the manual contract, where the end call sits in your own `catch` block and must not itself throw.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L197-L215)

The scoped methods pick the correct terminator for you based on whether the callback threw, which is why the error path in `trace` calls `endSpanWithError` and the success path calls `endSpan`. In the manual contract you make that choice explicitly, and the `TelemetryHook` demonstrates both branches: success ends with `endSpan` after attaching a duration attribute, while failure routes through `endSpanWithError` with the failure's stack trace.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L247-L284), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L136-L169)

## Choosing the Right Entry Point
The decision reduces to two questions: is the operation's lifetime a single lexical/async scope, and do you need the span to be ambient inside it? When both answers favor scoping, `trace` / `traceSync` is correct. When the span must outlive a single callback — because it is assembled across hook phases, or because you need to activate it manually — `startSpan` is the tool, and you inherit responsibility for ending it.

| Situation | Use | Why |
| --- | --- | --- |
| Wrapping one async business operation | `trace` | Auto activation + auto end across `await` |
| Wrapping one synchronous computation | `traceSync` | Same guarantees, synchronous model |
| Span assembled across multiple phases | `startSpan` + manual end | No single callback spans the phases |
| You need to activate the span yourself | `startSpan` + `withSpan().run` | dartastic `startSpan` never activates |
| Nested traces needing parent/child links | `trace` inside `trace` | Parent captured before fork |

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L163-L284)

One final property applies to all three entry points and prevents a class of surprise: before the SDK is initialized, `_getTracer` falls back to dartastic's no-op API tracer, so every span operation is inert rather than throwing. The lifecycle contract therefore holds even in tests or early startup — spans are created, activated, and ended against a no-op backend until `OtelFailureReporter.initialize` registers the real provider.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L68-L74), [otel_tracer.dart](lib/src/otel_tracer.dart#L321-L329)

## Where to Go Next
Having established how a span is created, activated, and ended, the natural next step is the isolation guarantees that make zone-scoped activation safe under concurrency — read [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation). To see how the active span's identifiers are read back and stamped onto artifacts, continue to [Stamping Artifacts with Active Trace and Span Identifiers](18-stamping-artifacts-with-active-trace-and-span-identifiers). For the automatic, hook-driven alternative to manual `trace` calls, see [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering).