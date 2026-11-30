This page is a code-archaeology account of the single largest dependency change in this package's history: the swap of the deprecated `opentelemetry` re-export shim (a Workiva-maintained façade over the abandoned upstream) for `dartastic_opentelemetry` 1.1.0-beta.17, the CNCF donation candidate whose maintainers are now the OpenTelemetry Dart & Flutter SIG. The migration is deliberately narrow in *observable behavior* — span names, attribute keys, and the `enableOtelReporting(...)` signature are byte-for-byte unchanged — but deep in *type shape*, which is why it landed as a major version bump (7.5.0 → 8.0.0). The goal of this page is to make the transformation legible: what the old base actually was, why replacing it was more expensive than it should have been, the precise API-shape deltas, and the one semantic change (span activation) that the new base forces every caller to internalize.

Sources: [CHANGELOG.md](CHANGELOG.md#L5-L36), [pubspec.yaml](pubspec.yaml#L11-L14)

## The Deprecated Base: What the Workiva Shim Actually Was

Before the migration, this package depended on `opentelemetry: ^0.18.11`. That package was not the OpenTelemetry SDK itself — it was a **re-export shim** maintained by Workiva that surfaced the `opentelemetry_api` and `opentelemetry_sdk` packages under a single import. The shim is now deprecated, and the upstream packages it wrapped are abandoned, so building a long-lived observability capability on top of it meant building on a foundation with no maintainer and no forward path. Every source file that touched telemetry imported `package:opentelemetry/api.dart` (and, for the SDK bootstrap, the SDK entrypoint) and consumed types like `Span`, `Tracer`, `List<Attribute>`, `StatusCode`, `contextWithSpan`, and `globalTracerProvider` directly from that shim.

Sources: [CHANGELOG.md](CHANGELOG.md#L7-L14), [README.md](README.md#L20-L26)

The migration commit (`9c3cb12`, issue #4) records the exact one-line dependency change that anchors everything else: `opentelemetry: ^0.18.11` was removed and `dartastic_opentelemetry: 1.1.0-beta.17` was pinned in its place. The resolved graph now carries `dartastic_opentelemetry` as a direct main dependency and `dartastic_opentelemetry_api` transitively — the API/SDK split that the old shim also had, but under the maintained dartastic namespace.

Sources: [pubspec.yaml](pubspec.yaml#L11-L14), [pubspec.lock](pubspec.lock#L156-L171)

## Why the Swap Was Expensive: The Facade Leak

The migration's own commit message and the sealed-facade doc comment both name the root cause of the expense: **consumers reached past this package for OTel value types**. A downstream app that needed `Attributes` to pass into `OtelTracer.trace`, or `Context` to call `spanFromContext(Context())`, imported `package:opentelemetry/api.dart` directly. That meant the choice of OTel base was effectively owned by every consumer, not by the package that was supposed to own it — so when the base changed, every consumer had to migrate in lockstep, with no compile-time nudge from the package that made the decision. The sealed facade (issue #4) is the structural fix: the value types are re-exported from `lib/zuraffa_observability.dart` so that "import this package, never an OTel package" becomes the only supported path.

Sources: [lib/zuraffa_observability.dart](lib/zuraffa_observability.dart#L8-L38), [README.md](README.md#L31-L40)

```mermaid
graph LR
    subgraph BEFORE["Before — leaked base"]
        SHIM["opentelemetry<br/>(Workiva re-export shim, deprecated)"]
        API1["opentelemetry_api<br/>(abandoned upstream)"]
        SDK1["opentelemetry_sdk<br/>(abandoned upstream)"]
        SHIM --> API1
        SHIM --> SDK1
        APP1["Downstream app"]
        PKG1["zuraffa_observability"]
        APP1 -->|reaches past| API1
        APP1 --> PKG1
        PKG1 --> SHIM
    end
    subgraph AFTER["After — sealed base"]
        DART["dartastic_opentelemetry<br/>1.1.0-beta.17 (SIG-maintained)"]
        FACADE["zuraffa_observability<br/>sealed facade re-exports"]
        APP2["Downstream app"]
        APP2 -->|imports only| FACADE
        FACADE --> DART
        PKG2["zuraffa_observability"] --> DART
    end
```

The diagram makes the asymmetry explicit: on the left, the consumer has two arrows — one to the package and one *past* it to the abandoned API package; on the right, the consumer has a single arrow into the facade, and only the facade (and the package internals) touch dartastic.

Sources: [lib/zuraffa_observability.dart](lib/zuraffa_observability.dart#L20-L38)

## The New Base: dartastic_opentelemetry

`dartastic_opentelemetry` reorganizes the API/SDK split under an `API`-prefixed naming convention and a single `OTel` / `OTelAPI` entrypoint pair. The API types are prefixed to disambiguate them from the concrete SDK implementations: the interface a span handle implements is `APISpan`, the tracer interface is `APITracer`, and the provider interface is `APITracerProvider`. The SDK side is reached through `OTel` (which throws `StateError` until initialized), while `OTelAPI` provides the no-op implementation used before the SDK boots. This split is what lets the tracer stay inert pre-initialization without throwing — a property the old shim also had, but expressed differently.

Sources: [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L5-L17), [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L321-L329)

```mermaid
graph TD
    subgraph API["dartastic API layer (OTelAPI — no-op before boot)"]
        APITracer["APITracer"]
        APISpan["APISpan"]
        APITracerProvider["APITracerProvider"]
        Context["Context / SpanContext"]
        Attr["Attribute / Attributes"]
        Status["SpanStatusCode (Unset/Ok/Error)"]
    end
    subgraph SDK["dartastic SDK layer (OTel — live after initialize)"]
        Provider["TracerProvider"]
        BSP["BatchSpanProcessor"]
        OTLP["OtlpHttpSpanExporter"]
    end
    OTel["OTel.initialize(...)"] --> Provider
    Provider --> BSP
    BSP --> OTLP
    Provider -. implements .-> APITracerProvider
    APITracerProvider --> APITracer
    APITracer --> APISpan
```

Sources: [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L1-L11), [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L104)

## API-Shape Migration: The Precise Deltas

The migration is a type-shape change, not a behavior change. The table below is the complete map an advanced developer needs to port call sites; every row is drawn from the actual diff of `otel_tracer.dart` and the surrounding source.

| Concern | Old (`opentelemetry` shim) | New (`dartastic_opentelemetry`) |
|---|---|---|
| Span handle | `Span` | `APISpan` |
| Tracer | `Tracer` | `APITracer` |
| Provider | `TracerProvider` (via `globalTracerProvider`) | `APITracerProvider` (via `OTel.tracerProvider()` / `OTelAPI.tracerProvider()`) |
| Attributes argument | `List<Attribute>` (e.g. `[Attribute.fromString('k', v)]`) | `Attributes` (e.g. `Attributes.of({'k': v})`) |
| Status enum | `StatusCode` | `SpanStatusCode` (`Unset` / `Ok` / `Error`) |
| Ambient span read | `spanFromContext(Context())` | `OtelTracer.spanFromContext([Context])` or `Context.current.span` |
| Set one attribute | `span.setAttribute(attribute)` | `span.addAttributes(Attributes.of({k: v}))` |
| Add event | `span.addEvent(name, attributes: [...])` | `span.addEventNow(name, attributes)` |
| Activation | `contextWithSpan(Context(), span)` + `Context.attach`/`detach` + `runZoned` | `Context.current.withSpan(span).run(...)` / `.runSync(...)` |
| SDK bootstrap | `TracerProviderBase(resource:, processors: [...])` + `registerGlobalTracerProvider` | `OTel.initialize(endpoint:, serviceName:, spanProcessor:, ...)` |

Sources: [CHANGELOG.md](CHANGELOG.md#L15-L25), [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L103-L151), [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L300-L315)

## The One Semantic Change: startSpan No Longer Activates

Every row in the table above is a mechanical rename except one, and it is the row that matters most. In the old shim, activation was a manual, imperative dance: build a context with `contextWithSpan(Context(), span)`, `Context.attach` it to get a detach token, run the body inside `runZoned`, and `Context.detach` the token in every exit path (success, error, rethrow). The new base forbids that pattern — `startSpan` **never** activates a span. Activation is zone-scoped and declarative: `withSpan(span).run(...)` forks a zone carrying the context, and `runSync(...)` does the same synchronously. The detach-token bookkeeping disappears entirely because the zone fork *is* the scope.

Sources: [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L163-L195), [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L231-L284)

```mermaid
flowchart TD
    START["OtelTracer.trace(name, fn)"] --> PARENT["parentContext = Context.current<br/>(captured BEFORE fork)"]
    PARENT --> SPAN["span = startSpan(name, parentContext)<br/>NOT activated"]
    SPAN --> RUN["parentContext.withSpan(span).run(fn)"]
    RUN --> OK{"fn returns?"}
    OK -->|yes| END["endSpan(span)"]
    OK -->|throws| ERR["endSpanWithError(span, e, st)<br/>then rethrow"]
    RUN -. forks a zone carrying span .-> ZONE["Ambient reads inside fn<br/>see this span via Context.current"]
```

The critical subtlety, encoded as a comment in the source, is that `parentContext` is captured **before** the fork so the new span links as a child of whatever was active at the call site — not of itself. A developer porting from the old `attach`/`detach` code must delete the token handling and trust the zone fork; reintroducing manual `Context.attach` against dartastic would double-activate.

Sources: [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L237-L257)

## Bootstrap Rewiring: OTel.initialize

The SDK bootstrap moved from the old provider-assembly pattern to a single `OTel.initialize(...)` call inside `OtelFailureReporter.initialize`. The old code assembled a `TracerProviderBase` with a resource and a processor list and then registered it globally; the new code hands the collector endpoint, service name, an `Authorization: Bearer` header (when an API key is present), and a `BatchSpanProcessor` wrapping an `OtlpHttpSpanExporter` to `OTel.initialize`. Three flags preserve prior behavior exactly: `enableMetrics: false` and `enableLogs: false` keep dartastic from configuring pipelines this package owns itself, and `detectPlatformResources: false` keeps the resource to `service.name` instead of merging host/arch detection. A `StateError` from a second call is swallowed so re-initialization reuses the existing global provider.

Sources: [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L72-L119)

```mermaid
sequenceDiagram
    participant App
    participant Reporter as OtelFailureReporter
    participant OTel as OTel (dartastic SDK)
    participant BSP as BatchSpanProcessor
    participant Exp as OtlpHttpSpanExporter
    participant AP as ArtifactPublisher
    App->>Reporter: initialize()
    Reporter->>OTel: OTel.initialize(endpoint, serviceName, spanProcessor, metrics:off, logs:off)
    OTel->>BSP: installs processor
    BSP->>Exp: wraps exporter (endpoint + Bearer header)
    OTel-->>Reporter: global TracerProvider ready
    Reporter->>AP: spanContextProvider = currentTraceId/currentSpanId
    Note over Reporter,OTel: StateError (already initialized) → reuse existing provider
```

Sources: [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L118)

## Preserved Inertness and Dispose-Time Flush

Two behaviors survive the migration unchanged, and both are load-bearing for correctness. First, **inertness before boot**: `_getTracer()` calls `OTel.tracerProvider()` and, on `StateError` (SDK not yet initialized), falls back to `OTelAPI.tracerProvider()` — the no-op API tracer — so `TelemetryHook` and `OtelTracer` stay silent instead of throwing before `enableOtelReporting` runs. The doc comment states this is "exactly as the pre-dartastic shim behaved." Second, the **dispose-time `forceFlush`**: because `BatchSpanProcessor` buffers ended spans, `OtelFailureReporter.dispose` awaits `provider.forceFlush()` so teardown exports buffered spans rather than dropping them; the helper guards against a no-op provider that has no processors and no `forceFlush`.

Sources: [lib/src/otel_tracer.dart](lib/src/otel_tracer.dart#L321-L329), [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L260-L292)

## The Parity Proof: Why the Migration Is Safe

The migration's central risk is that a consumer depends not on the *mechanism* of activation but on its *promise*: an ambient span read (`Context.current.span`) inside nested async code and widget builds, with no explicit span passing. The old shim kept that promise via zone-attached context; dartastic keeps it via zone-forked context — same promise, different mechanism. `test/zone_context_parity_test.dart` exists specifically to prove the promise survived, and its header comment is the clearest statement of the invariant in the codebase. It asserts three things against a live dartastic SDK: a span started through `OtelTracer` is readable ambiently inside nested async hops; two concurrent traces never read each other's ambient span (no bleed across zones); and `traceSync` activates ambiently for synchronous code.

Sources: [test/zone_context_parity_test.dart](test/zone_context_parity_test.dart#L1-L21), [test/zone_context_parity_test.dart](test/zone_context_parity_test.dart#L68-L142)

| Parity guarantee | Test | What it rules out |
|---|---|---|
| Ambient read inside nested async | `a span started through OtelTracer is readable ambient inside nested async execution` | A span that is only visible to the code that explicitly holds it |
| No cross-trace bleed | `two concurrent traces never read each other's ambient span` | Zone leakage between concurrent missions |
| Synchronous activation | `traceSync activates the span ambiently for synchronous code` | A sync path that silently fails to activate |
| Clean teardown | `expect(_readAmbient().span, isNull)` after each | Activation leaking back into the parent zone |

Sources: [test/zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L142)

The simulation adapter was ported in lockstep: `OtelAdapter` now implements dartastic's `otel.SpanExporter` (the same production interface the live OTLP/HTTP exporter implements) while still producing the identical `SpanSnapshot` shape — name, status, attributes — that the simulation certification asserts on. This means the capture-and-assert pipeline runs unchanged against the new base.

Sources: [lib/src/otel_adapter.dart](lib/src/otel_adapter.dart#L4-L13), [test/otel_adapter_test.dart](test/otel_adapter_test.dart#L1-L9)

## What Deliberately Did Not Change

The migration's discipline is visible in what was *held constant*. Span names (`failure.<Type>`, `usecase.<Name>`), attribute keys (`failure.type`, `usecase.duration_ms`, `http.status_code`, and the full failure-category set), and the public `enableOtelReporting(...)` signature all carry over verbatim — the CHANGELOG states this explicitly, and the diff confirms the attribute-construction sites only changed *how* an `Attributes` object is built, never the keys inside it. The `OtelLogExporter` → OTLP `/v1/logs` pipeline is untouched because metrics and logs export stay off in the dartastic bootstrap, so this package remains the sole owner of its log path.

Sources: [CHANGELOG.md](CHANGELOG.md#L12-L14), [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L131-L159), [lib/src/otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L193-L257)

## Where to Go Next

The migration is best understood as the foundation beneath the rest of the Deep Dive. To see how the sealed facade that resulted from it keeps consumers off OTel packages entirely, read [The Sealed Facade: Why Consumers Never Import an OTel Package](13-the-sealed-facade-why-consumers-never-import-an-otel-package). To see the activation semantics this page introduced in full detail, continue to [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation) and [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation). For the bootstrap that `OTel.initialize` performs, see [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter), and for the test proof that the ambient-read promise survived, see [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs).