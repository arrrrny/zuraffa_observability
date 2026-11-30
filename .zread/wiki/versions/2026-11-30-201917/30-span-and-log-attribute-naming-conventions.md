Every span and log record this package emits carries attributes drawn from a small, deliberately consistent set of namespaces. Understanding that scheme is what lets you write stable queries in Jaeger, Grafana, or an OTLP log backend without guessing at keys. This page documents the naming rules, the full attribute catalog per namespace, and the two places where the package defers to OpenTelemetry semantic conventions instead of inventing its own. The scope is limited to attribute and span-name keys; the mechanics of how spans are started and exported live in [Span Lifecycle: startSpan Versus trace and traceSync Activation](16-span-lifecycle-startspan-versus-trace-and-tracesync-activation) and [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter).

## The Naming Grammar
The convention is **lowercase, dot-namespaced keys with snake_case leaves**. A key is a namespace prefix, a dot, and a leaf: `failure.resource_type`, `usecase.duration_ms`, `http.status_code`. The namespace groups related attributes so a single backend filter (`failure.*`) selects an entire family, while the snake_case leaf keeps multi-word concepts readable and consistent with OpenTelemetry's own style. Span *names* follow the same dot-joined shape — `failure.ServerFailure`, `usecase.PlaceOrderUseCase` — so a span name and its namespace read as one vocabulary.

There are three tiers of ownership. First, **package-owned namespaces** (`failure.*`, `usecase.*`, `artifact.*`) that this companion defines and controls. Second, **OpenTelemetry semantic conventions** reused verbatim (`http.status_code`, `exception.*`, `service.name`) so data interoperates with standard tooling. Third, **user-provided attributes**, which pass through unchanged and are stringified. The rest of this page enumerates each tier.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L124-L169), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L156)

## The `failure.*` Namespace
The `OtelFailureReporter` maps each `AppFailure` to a span named `failure.{runtimeType}` and enriches it with a fixed core of attributes plus type-specific ones. Every failure span carries `failure.type` (the runtime type string), `failure.message`, and `failure.timestamp` (an ISO-8601 string); `failure.cause` is added only when the failure wraps an original cause. These four form the invariant core that any failure query can rely on.

Beyond the core, `_addFailureAttributes` switches on the concrete failure type and adds a `failure.category` discriminator plus type-specific leaves. The category is the coarse bucket (`network`, `validation`, `auth`, `timeout`, and so on); the extra leaves carry the detail. The table below is the complete catalog as implemented.

| Failure type | `failure.category` | Additional attributes |
| --- | --- | --- |
| ServerFailure | — | `http.status_code` (when status present) |
| NetworkFailure | `network` | — |
| ValidationFailure | `validation` | `failure.fields` (comma-joined keys) |
| NotFoundFailure | `not_found` | `failure.resource_type`, `failure.resource_id` |
| UnauthorizedFailure | `auth` | `failure.auth_type = unauthorized` |
| ForbiddenFailure | `auth` | `failure.auth_type = forbidden`, `failure.required_permission` |
| TimeoutFailure | `timeout` | `failure.timeout_ms` |
| ConflictFailure | `conflict` | `failure.conflict_type` |
| CacheFailure | `cache` | — |
| PlatformFailure | `platform` | `failure.platform_code` |
| CancellationFailure | `cancellation` | — |
| StateFailure | `state` | — |
| TypeFailure | `type` | — |
| UnimplementedFailure | `unimplemented` | — |
| UnsupportedFailure | `unsupported` | — |
| UnknownFailure | `unknown` | — |

Note the one deliberate exception to the `failure.*` rule: `ServerFailure` emits `http.status_code`, not `failure.status_code`, because that key is a standard OpenTelemetry semantic convention and reusing it keeps HTTP spans queryable alongside other instrumented services. When a companion artifact was published, the reporter also records an `artifact.published` span event carrying `artifact.id`.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L130-L145), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L188-L258)

## The `usecase.*` Namespace
`TelemetryHook` wraps every traced use case in a span named `{spanNamePrefix}.{UseCaseName}`, where the prefix defaults to `usecase` and is configurable via the `spanNamePrefix` constructor argument. The attribute set is small and phase-driven. At span start it stamps `usecase.name` (the use case runtime type name) and `usecase.phase = started`. On success it appends `usecase.phase = success` and, when a duration is available, `usecase.duration_ms` as an integer millisecond count. On failure it sets `usecase.phase = failure` and routes the error through `endSpanWithError`, so the exception itself is recorded by the tracer rather than as a `usecase.*` key.

The `usecase.phase` attribute is the key design choice here: a single span reports its own lifecycle stage as it mutates, so a backend query can filter to `usecase.phase = failure` across all use cases without inspecting status codes. Because the prefix is configurable, a consumer that wants a different namespace (say `job.*` for background work) can set `spanNamePrefix` while keeping the same attribute keys.

Sources: [telemetry_hook.dart](lib/src/telemetry_hook.dart#L57-L79), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L123-L156)

## Standard Semantic Conventions and Resource Attributes
Three attribute families are not owned by this package but appear on its telemetry, and you should treat them as fixed external contracts. The **resource attribute** `service.name` is set from the `serviceName` you pass to `enableOtelReporting` and stamped onto every exported span; the test seam documents that assertions on `service.name` run against whatever the process resolved. The **`exception.*` log attributes** — `exception.type`, `exception.message`, `exception.stacktrace` — are attached to SEVERE OTLP log records produced when an uncaught error is funnelled through the `ZuraffaErrorCapture` logger; these are verified in the global error capture tests. Finally, artifacts published for a failure are stamped with `trace_id` / `span_id` metadata by core's `ArtifactPublisher`, wired here through `spanContextProvider`, so you can navigate from storage back to the originating span.

Because these keys are standardized, avoid redefining them in user attributes — pass your own domain data under a fresh namespace instead. The reporter stringifies every user-supplied value via `value.toString()`, so the attribute store stays uniformly typed as strings even when the source value was numeric or structured.

Sources: [test_capture.dart](lib/src/test_capture.dart#L19-L25), [facade.dart](lib/src/facade.dart#L17-L24), [global_error_capture_test.dart](test/global_error_capture_test.dart#L159-L162), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L150-L170)

## How the Names Flow to a Backend
The diagram below shows where each namespace originates and how it reaches an OTLP endpoint, so you can trace a key from source code to the wire.

```mermaid
flowchart TD
    subgraph Producers
        FR["OtelFailureReporter"] -->|"failure.* + http.status_code + artifact.id"| SPAN1["Failure span<br/>failure.{Type}"]
        TH["TelemetryHook"] -->|"usecase.*"| SPAN2["Use-case span<br/>usecase.{Name}"]
        OT["OtelTracer"] -->|"user attributes"| SPAN3["Business span"]
        LOG["ZuraffaErrorCapture logger"] -->|"exception.*"| REC["SEVERE log record"]
    end
    SPAN1 --> BSP["BatchSpanProcessor"]
    SPAN2 --> BSP
    SPAN3 --> BSP
    BSP -->|"OTLP /v1/traces"| COL["OTLP Collector"]
    REC -->|"OTLP /v1/logs"| COL
```

The practical takeaway is that a single collector receives three attribute vocabularies over two protocols: `failure.*` and `usecase.*` on spans, `exception.*` on logs, with `service.name` and the standard HTTP keys shared across both. Learning the four package namespaces (`failure`, `usecase`, `artifact`, and the `http`/`exception`/`service` standards) is sufficient to query everything this package emits.

Sources: [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L119), [otel_adapter.dart](lib/src/otel_adapter.dart#L40-L56), [facade.dart](lib/src/facade.dart#L131-L145)

## Where to Go Next
To see how these attributes are asserted in-memory rather than shipped, read [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter). For the full list of re-exported value types that carry these attributes, see [Public API Surface and Re-Exported Value Types](29-public-api-surface-and-re-exported-value-types). To understand how the `failure.*` mapping relates to the underlying `AppFailure` hierarchy, continue with [Mapping AppFailure Types to Spans and Attributes](19-mapping-appfailure-types-to-spans-and-attributes).