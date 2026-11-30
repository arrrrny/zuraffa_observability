Every failure that reaches an [`OtelFailureReporter`](lib/src/otel_failure_reporter.dart) is translated into exactly one OpenTelemetry span, and that translation is where the package earns its "opinionated default" label. The reporter does not merely forward an error string — it derives a **span name**, sets an **error status**, and attaches a layered set of **attributes** whose shape depends on the concrete `AppFailure` subtype. This page documents that mapping precisely: the universal attributes every failure span carries, the per-type attributes produced by the exhaustive `switch` over the sealed `AppFailure` hierarchy, the order in which attribute layers are applied (and therefore who wins on a key collision), and the two side channels — a companion-artifact event and a recorded exception — that enrich the span beyond plain attributes. The scope stops at the reporter's `reportBatch` contract; SDK bootstrap and the batch/exporter machinery belong to [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter), and the full attribute vocabulary is catalogued in [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions).

## The reportBatch Pipeline: One Span Per Failure

The mapping is driven entirely by `reportBatch`, which the core `FailureReportQueue` calls during flush with a `List<FailureReport>`. The reporter loops over the batch and, for each report, opens a span, enriches it through an ordered sequence of attribute layers, and closes it in a `finally` block so the span is always ended even if enrichment throws. The critical design decision is that **the span is created but never activated** — `startSpan` on the dartastic tracer produces a child of the ambient context without making it current, which keeps failure spans from polluting the active trace/span context that business code reads. The flowchart below traces a single report through the pipeline.

```mermaid
flowchart TD
    A[reportBatch receives List FailureReport] --> B{For each report}
    B --> C["startSpan('failure.RuntimeType')"]
    C --> D["setStatus(Error, failure.message)"]
    D --> E[Core attributes: type, message, timestamp]
    E --> F{cause != null?}
    F -->|yes| G[Add failure.cause]
    F -->|no| H[Failure-specific attributes]
    G --> H
    H --> I{report.attributes != null?}
    I -->|yes| J[Add user attributes stringified]
    I -->|no| K{artifactId present?}
    J --> K
    K -->|yes| L["addEventNow('artifact.published')"]
    K -->|no| M{stackTrace available?}
    L --> M
    M -->|yes| N[recordException with stackTrace]
    M -->|no| O[finally: span.end]
    N --> O
```

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L121-L186)

## Span Identity and Error Status

Two fields are fixed before any attribute is attached: the span **name** and the span **status**. The name is the literal string `failure.` concatenated with the failure's `runtimeType`, so a `ServerFailure` becomes `failure.ServerFailure` and an `UnknownFailure` becomes `failure.UnknownFailure`. This naming choice makes every failure span trivially greppable in a trace backend and guarantees the span name is a 1:1 function of the concrete subtype. The status is set to `SpanStatusCode.Error` with the failure's `message` as the description, which is what marks the span red in Jaeger/Grafana and lets error-rate dashboards count it. Because the name is derived from `runtimeType` rather than from any user field, two failures of the same class always collapse to the same span name — differentiation happens through attributes, not the name.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L124-L128)

## Universal Attributes Every Failure Span Carries

Before the per-type switch runs, three **core attributes** are attached to every span unconditionally, and a fourth is attached whenever the failure carries a cause. These form the baseline that a query can rely on regardless of failure subtype. Note that all values are coerced to `Object` and, where relevant, stringified — the timestamp is rendered as an ISO-8601 string rather than a native timestamp type, and the type is the `runtimeType.toString()` output.

| Attribute | Value source | Present when |
| --- | --- | --- |
| `failure.type` | `report.failure.runtimeType.toString()` | Always |
| `failure.message` | `report.failure.message` | Always |
| `failure.timestamp` | `report.timestamp.toIso8601String()` | Always |
| `failure.cause` | `report.failure.cause.toString()` | Only when `cause != null` |

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L130-L145)

## The Per-Type Mapping: An Exhaustive Switch Over a Sealed Hierarchy

The heart of the mapping is `_addFailureAttributes`, a `switch` over the failure that uses Dart 3 **object destructuring** to pull type-specific fields directly in the `case` pattern (for example `case ServerFailure(:final statusCode)`). Because `AppFailure` is a `sealed` class, the compiler proves the switch exhaustive — every subtype must be handled, so adding a new failure type to core becomes a compile error here rather than a silent gap in telemetry. This is the mechanism that keeps the mapping in lockstep with the core hierarchy. The diagram below shows the sealed family fanning into the categories the switch emits.

```mermaid
flowchart LR
    AF[AppFailure sealed] --> S[ServerFailure]
    AF --> N[NetworkFailure]
    AF --> V[ValidationFailure]
    AF --> NF[NotFoundFailure]
    AF --> U[UnauthorizedFailure]
    AF --> F[ForbiddenFailure]
    AF --> T[TimeoutFailure]
    AF --> C[ConflictFailure]
    AF --> CA[CacheFailure]
    AF --> P[PlatformFailure]
    AF --> CN[CancellationFailure]
    AF --> ST[StateFailure]
    AF --> TY[TypeFailure]
    AF --> UN[UnimplementedFailure]
    AF --> US[UnsupportedFailure]
    AF --> UK[UnknownFailure]

    S -.->|http.status_code| CAT0[(no category)]
    N -.->|category=network| CAT1[network]
    V -.->|category=validation + fields| CAT2[validation]
    NF -.->|category=not_found + resource| CAT3[not_found]
    U -.->|category=auth, auth_type=unauthorized| CAT4[auth]
    F -.->|category=auth, auth_type=forbidden + permission| CAT4
    T -.->|category=timeout + timeout_ms| CAT5[timeout]
    C -.->|category=conflict + conflict_type| CAT6[conflict]
    CA -.->|category=cache| CAT7[cache]
    P -.->|category=platform + platform_code| CAT8[platform]
    CN -.->|category=cancellation| CAT9[cancellation]
    ST -.->|category=state| CAT10[state]
    TY -.->|category=type| CAT11[type]
    UN -.->|category=unimplemented| CAT12[unimplemented]
    US -.->|category=unsupported| CAT13[unsupported]
    UK -.->|category=unknown| CAT14[unknown]
```

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L188-L258)

The exact attribute set emitted per type is enumerated below. The single most important asymmetry to internalize is that **`ServerFailure` is the only subtype that does not emit a `failure.category` attribute** — it emits `http.status_code` instead. Every other subtype sets `failure.category`, and several add a second discriminating attribute.

| Failure subtype | `failure.category` | Additional attributes (conditional) |
| --- | --- | --- |
| `ServerFailure` | *(none)* | `http.status_code` = `statusCode` (if non-null) |
| `NetworkFailure` | `network` | — |
| `ValidationFailure` | `validation` | `failure.fields` = `fieldErrors.keys.join(',')` (if non-null) |
| `NotFoundFailure` | `not_found` | `failure.resource_type`, `failure.resource_id` (each if non-null) |
| `UnauthorizedFailure` | `auth` | `failure.auth_type` = `unauthorized` |
| `ForbiddenFailure` | `auth` | `failure.auth_type` = `forbidden`, `failure.required_permission` (if non-null) |
| `TimeoutFailure` | `timeout` | `failure.timeout_ms` = `timeout.inMilliseconds` (if non-null) |
| `ConflictFailure` | `conflict` | `failure.conflict_type` (if non-null) |
| `CacheFailure` | `cache` | — |
| `PlatformFailure` | `platform` | `failure.platform_code` = `code` (if non-null) |
| `CancellationFailure` | `cancellation` | — (normally filtered out before batching — see below) |
| `StateFailure` | `state` | — |
| `TypeFailure` | `type` | — |
| `UnimplementedFailure` | `unimplemented` | — |
| `UnsupportedFailure` | `unsupported` | — |
| `UnknownFailure` | `unknown` | — |

Two mapping details reward attention. First, `TimeoutFailure` normalizes its `Duration` into a numeric `failure.timeout_ms` via `inMilliseconds`, so a query never has to parse a duration string. Second, `PlatformFailure` reads `code` — the inherited `AppFailure.code` field — and emits it as `failure.platform_code`, meaning the platform's own error code surface is preserved under a namespaced key rather than overwriting the generic `code`.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L193-L257)

## Attribute Layering and Collision Precedence

Attributes are applied in a fixed sequence, and because `addAttributes` merges by key with later writes winning, the order defines precedence. The layers, from first-applied to last-applied, are: **core attributes → cause → failure-specific attributes → user-provided attributes**. The practical consequence is that a caller-supplied entry in `report.attributes` overrides a same-named system attribute — for instance a user attribute keyed `failure.category` would replace the category the switch computed. This is a deliberate flexibility: the framework provides sensible defaults, but the caller always has the final word. The user-attribute layer also stringifies every value (`value.toString()`) before attaching, so the `Map<String, String>` on `FailureReport` maps cleanly onto OTel's `Object`-valued attribute map.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L130-L159)

## Beyond Attributes: The Artifact Event and the Recorded Exception

Two enrichment steps run after the attribute layers and are easy to miss because they do not add attributes to the span body. First, if the report's `attributes` map contains a non-empty `artifactId`, the reporter records a **span event** named `artifact.published` carrying `artifact.id`. This links the failure span forward to companion artifact storage; combined with the `trace_id`/`span_id` that [`ArtifactPublisher`](lib/src/otel_tracer.dart) stamps onto the artifact, you get bidirectional navigation between a trace and its stored artifacts (the stamping mechanism is covered in [Stamping Artifacts with Active Trace and Span Identifiers](18-stamping-artifacts-with-active-trace-and-span-identifiers)). Second, the reporter calls `recordException` with a stack trace resolved as `report.stackTrace ?? report.failure.stackTrace` — preferring the report-level trace but falling back to the one carried on the failure itself, which is exactly the path the global capture funnel uses when it builds an `UnknownFailure.from(error, stackTrace)`. This fallback is why an uncaught error captured at the zone boundary still yields a span with a decoded stack trace rather than a bare message.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L161-L181), [facade.dart](lib/src/facade.dart#L133-L145)

## Filtering: Why CancellationFailure Rarely Reaches the Switch

Although the switch handles `CancellationFailure` exhaustively, in normal operation a cancellation span is never produced, because the base `FailureReporter.shouldReport` default returns `false` for `failure is CancellationFailure` and the reporter does not override it. The `cancellation` case therefore exists to satisfy exhaustiveness and to behave correctly if a caller explicitly overrides the filter — a small but real example of the sealed hierarchy and the filter contract working together. Any other subtype passes the default filter and flows through the full pipeline above.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L245-L246), [facade.dart](lib/src/facade.dart#L54-L64)

## Verifying the Mapping

The mapping is exercised end-to-end against a live collector in the integration suite, which reports a mixed batch of `ServerFailure`, `ValidationFailure`, `NotFoundFailure`, and `TimeoutFailure` and asserts each is exported, and the global-capture test confirms that an escaped error funneled through `installGlobalErrorCapture` becomes an `UnknownFailure` report — the input to the `failure.UnknownFailure` span path. For assertion-in-memory without a collector, the [`OtelAdapter`](lib/src/otel_adapter.dart) captures span names, statuses, and the fully-merged attribute map so a test can read back the exact keys the switch produced; that capture-and-assert technique is detailed in [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter).

Sources: [otel_integration_test.dart](test/otel_integration_test.dart#L26-L103), [global_error_capture_test.dart](test/global_error_capture_test.dart#L166-L205), [otel_adapter.dart](lib/src/otel_adapter.dart#L40-L56)

## Where to Go Next

Now that the per-failure mapping is clear, follow the failure span downstream to understand how it is actually delivered — [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter) — or consult the complete key catalogue in [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions). To see how these `failure.*` spans sit alongside the happy-path business spans, read [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation).