An error that escapes every `try`/`catch` in your app is, by default, a dead end: Dart's root zone prints it to stderr and moves on, and no telemetry ever sees it. `ZuraffaObservability.installGlobalErrorCapture()` closes that gap with a single, deliberate act of **zone forking** — it derives a child zone whose uncaught-error handler routes each escaped error into *two* independent export pipelines at once. This page dissects that fork: the `ZoneSpecification` that arms it, the hierarchical inheritance that makes it cover the whole async tree, and the single funnel (`_captureUncaught`) that fans one error out to both a `SEVERE` log record and a `failure.*` span. It is the deep-dive companion to the getting-started treatment in [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture).

## The Escape Problem and Why a Fork Is the Answer

Dart executes asynchronous work inside **zones** — lightweight execution scopes that form a tree. When an uncaught error surfaces in a zone (a fire-and-forget future that throws, a `scheduleMicrotask` that blows up, an async gap with no surrounding `catch`), the runtime does not hand it to the nearest `try` — there is none. Instead it walks *up* the zone tree, offering the error to each ancestor zone's `handleUncaughtError` handler until one consumes it. The **root zone's** default handler merely dumps the error to the console. To intercept escaped errors before they reach that terminal sink, you must interpose a zone of your own between the running code and the root — which is exactly what forking produces.

The mechanism is compact. `installGlobalErrorCapture` forks `Zone.current` with a custom `ZoneSpecification` whose only override is `handleUncaughtError`, then records and returns the derived zone so the caller can run the application inside it.

```dart
final guarded = Zone.current.fork(
  specification: ZoneSpecification(
    handleUncaughtError: (self, parent, zone, error, stackTrace) {
      _captureUncaught(error, stackTrace, reportUncaughtAsSpan);
    },
  ),
);
_captureZone = guarded;
return guarded;
```

Two properties of this fork are load-bearing. First, it forks the **current** zone, so it must be called *before* the code you intend to guard begins running — the guarded zone can only protect work that executes inside it (`captureZone.run(...)` or a `runApp` mounted within it). Second, the handler is **terminal**: once `handleUncaughtError` consumes the error, the runtime considers it handled and the isolate keeps running rather than crashing. The fork therefore converts a fatal, invisible event into a routine, observable one.
Sources: [facade.dart](lib/src/facade.dart#L104-L119)

## Inheritance: One Fork Covers the Whole Async Tree

The reason a single fork suffices for an entire application is Dart's zone **inheritance** rule. When code running inside the guarded zone forks a further zone — and frameworks do this constantly, for every async operation, every `scheduleMicrotask`, every `Future` chain — the child zone inherits its parent's `handleUncaughtError` unless it explicitly overrides it. The guarded handler thus sits at the root of a subtree that grows to encompass all asynchronous work the app performs, so an error thrown arbitrarily deep in the async call graph still propagates up to the one handler armed at the top.

```mermaid
flowchart TD
    Root["Root zone<br/>(default: print to stderr)"]
    Guarded["Guarded zone<br/>handleUncaughtError = _captureUncaught"]
    ChildA["Child zone A<br/>(inherits handler)"]
    ChildB["Child zone B<br/>(inherits handler)"]
    Grand["Grandchild<br/>(inherits handler)"]

    Root -->|fork at startup| Guarded
    Guarded -->|app forks async work| ChildA
    Guarded -->|app forks async work| ChildB
    ChildA --> ChildB
    ChildB --> Grand

    Err["Escaped error<br/>deep in async tree"] -.->|walks up zone tree| Grand
    Grand -.-> ChildB -.-> ChildA -.-> Guarded
    Guarded -->|consumed| Funnel["_captureUncaught"]
```

This is also why the *ordering* of the fork relative to the rest of boot matters so much — the guarded zone must be the ancestor of everything you want covered, a constraint explored fully in [The Binding-Zone Ordering Invariant and the Zone Mismatch Failure](24-the-binding-zone-ordering-invariant-and-the-zone-mismatch-failure). It is worth distinguishing this **capture zone** from the *ambient-context* zone that dartastic forks to carry an active span (see [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation)): both are zone forks, but one guards against escaped *errors* while the other propagates ambient *span context*. They are orthogonal mechanisms that happen to share the same underlying primitive.
Sources: [facade.dart](lib/src/facade.dart#L78-L119)

## The Single Funnel: One Error, Two Destinations

Every escaped error, regardless of which descendant zone it originated in, lands in one private method — `_captureUncaught`. This funnel is the whole point of the design: it is the *only* place an uncaught error is handled, and it deliberately does two independent things with it. The two branches share nothing but the `error` and `stackTrace` arguments, which means each export path can be enabled, disabled, or fail without affecting the other.

```mermaid
flowchart LR
    E["Escaped error<br/>(error, stackTrace)"]
    E --> F["_captureUncaught"]

    F -->|always| L["_captureLogger.severe<br/>Logger('ZuraffaErrorCapture')"]
    L --> OE["OtelLogExporter<br/>(Logger.root.onRecord, ≥ remoteLogLevel)"]
    OE --> LOGS["OTLP /v1/logs<br/>SEVERE + exception.* attrs"]

    F -->|if reportUncaughtAsSpan| R["FailureReporterRegistry.reportFailure<br/>UnknownFailure.from(error, stack)"]
    R --> Q["Batch queue"]
    Q --> OFR["OtelFailureReporter.reportBatch"]
    OFR --> SPANS["OTLP /v1/traces<br/>failure.UnknownFailure span"]

    classDef always fill:#2d6a4f,stroke:#081c15,color:#fff;
    classDef optional fill:#7d4191,stroke:#10002b,color:#fff;
    class L,OE,LOGS always;
    class R,Q,OFR,SPANS optional;
```

The green branch is unconditional — the log always fires. The purple branch is gated by the `reportUncaughtAsSpan` flag (default `true`). The method body is short enough to read as a specification of the whole contract:

```dart
static void _captureUncaught(
  Object error,
  StackTrace stackTrace,
  bool reportUncaughtAsSpan,
) {
  _captureLogger.severe('Uncaught error', error, stackTrace);

  if (reportUncaughtAsSpan) {
    FailureReporterRegistry.instance.reportFailure(
      UnknownFailure.from(error, stackTrace),
    );
  }
}
```
Sources: [facade.dart](lib/src/facade.dart#L131-L145)

## Path A — The `SEVERE` Log Record to OTLP Logs

The log branch is deliberately indirect: it does not talk to any exporter. It emits a `SEVERE` record on a **named** logger, `Logger('ZuraffaErrorCapture')`, passing the error and stack trace as the record's `error` and `stackTrace` fields. This record then travels the *same* path as every other log in the app. The already-registered `OtelLogExporter` listens on `Logger.root.onRecord`, compares each record's level against `remoteLogLevel` (default `WARNING`), and enqueues anything at or above it — so a `SEVERE` record always clears the filter and is batched to OTLP `/v1/logs`. The exporter's payload builder lifts the record's `error` and `stackTrace` into dedicated `exception.*` attributes, which is what makes an uncaught error queryable as an exception in the log backend rather than an opaque string.

| OTLP field | Source | Notes |
|---|---|---|
| `severityText` | `record.level.name` | `SEVERE` for the capture path |
| `severityNumber` | `_severityNumber(level)` | `SEVERE` maps to `17` (ERROR) |
| `body` | `record.message` | The literal `'Uncaught error'` |
| `exception.message` | `record.error.toString()` | Present only when `error != null` |
| `exception.type` | `record.error.runtimeType` | e.g. `StateError` |
| `exception.stacktrace` | `record.stackTrace.toString()` | Present only when a stack was supplied |

A subtle but consequential detail: the capture path uses a **named child** logger, whereas the core funnel (below) logs on `Logger.root` precisely so that no logger-level configuration can suppress it. A named logger's own level is applied *before* the record reaches the root handlers, so a consumer who sets `Logger('ZuraffaErrorCapture').level = Level.OFF` could silence the capture path — a sharper edge than the core funnel's root-logger choice. The full log pipeline, batching, and backoff live in [The Logger to OTLP Logs Pipeline and remoteLogLevel](21-the-logger-to-otlp-logs-pipeline-and-remoteloglevel).
Sources: [facade.dart](lib/src/facade.dart#L17-L24), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L120-L133), [otel_log_exporter.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/otel_log_exporter.dart#L329-L395)

## Path B — The `UnknownFailure` to a `failure.*` Span

The span branch is a single fire-and-forget call into the failure subsystem. `UnknownFailure.from(error, stackTrace)` wraps the raw error — whose runtime type is, by definition, unknown because it escaped typed handling — into the framework's fallback `AppFailure`, carrying the original error as `cause` and preserving the originating stack trace. `FailureReporterRegistry.reportFailure` enqueues a `FailureReport` and returns immediately; it never throws and never blocks the error handler. On the next flush, the registered `OtelFailureReporter.reportBatch` materializes the report as a span named `failure.UnknownFailure`, sets an error status, and records the exception with its stack trace.

| Span element | Value |
|---|---|
| Span name | `failure.${report.failure.runtimeType}` → `failure.UnknownFailure` |
| Status | `SpanStatusCode.Error` with the failure message |
| `failure.type` | `UnknownFailure` |
| `failure.message` | `error.toString()` |
| `failure.cause` | The original error's `toString()` |
| Exception event | `recordException(failure, stackTrace: report.stackTrace ?? failure.stackTrace)` |

Note the `report.stackTrace ?? report.failure.stackTrace` fallback in the reporter: the capture path passes the stack *inside* the `UnknownFailure` (via `.from`), not on the report, so the reporter must read it back off the failure to enrich the span. The general mapping from every `AppFailure` subtype to span attributes is catalogued in [Mapping AppFailure Types to Spans and Attributes](19-mapping-appfailure-types-to-spans-and-attributes).
Sources: [facade.dart](lib/src/facade.dart#L140-L144), [failure.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure.dart#L605-L626), [failure_reporter_registry.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/failure_reporter_registry.dart#L141-L161), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L121-L186)

## The `reportUncaughtAsSpan` Switch

The single knob on `installGlobalErrorCapture` selects whether the span branch runs. It is a pure OR with the log branch — turning it off never suppresses the log, it only removes the `failure.*` span. This lets an operator keep uncaught errors visible in logs while avoiding span-volume inflation, or vice versa by disabling log export upstream.

| `reportUncaughtAsSpan` | Log branch (`SEVERE` → OTLP logs) | Span branch (`failure.UnknownFailure`) |
|---|---|---|
| `true` (default) | Always fires | Fires |
| `false` | Always fires | Skipped entirely |

The three tests in the capture suite pin exactly this matrix: one asserts a `SEVERE` OTLP record with `exception.type`/`exception.message`/`exception.stacktrace` for an uncaught zone error; one asserts an `UnknownFailure` reaches a registered reporter when the flag is on; and one asserts *no* report reaches any reporter when the flag is off, while the log path is untouched.
Sources: [facade.dart](lib/src/facade.dart#L104-L119), [global_error_capture_test.dart](test/global_error_capture_test.dart#L137-L229)

## Idempotency and the Capture-Zone Lifecycle

Arming the fork is a process-wide, one-shot operation guarded by an `_installed` boolean. The first call forks the zone and stashes it in `_captureZone`; every subsequent call short-circuits and returns that same zone, so re-entrant boots (a second `main()` in integration tests, for instance) all mount inside the identical guarded zone rather than nesting redundant forks. The `captureZone` getter exposes the armed zone for callers that need to run later work inside it, and `resetCaptureForTesting` clears both fields so a test can arm a fresh zone — a seam production callers never touch.

| Member | Role |
|---|---|
| `_installed` | One-shot guard; a second call is a no-op |
| `_captureZone` | The armed zone, returned to and reused by callers |
| `captureZone` (getter) | Read access to the armed zone, or `null` before arming |
| `resetCaptureForTesting()` | Test-only reset that re-arms a fresh zone |

Because the whole mechanism is a zone fork with no timers, ports, or subscriptions of its own, it adds no live work to the isolate and needs no shutdown — the resource it holds is a zone reference, not an open handle.
Sources: [facade.dart](lib/src/facade.dart#L26-L30), [facade.dart](lib/src/facade.dart#L107-L129)

## How This Package Half Relates to the Core Funnel and the Guarded Boot

`installGlobalErrorCapture` is the **pure-Dart capture half** of a larger, layered contract. The core package owns an `UncaughtErrorFunnel` whose `captureUncaught` is *the* canonical funnel — the one entry point every family surface (Flutter's `FlutterError.onError`, `PlatformDispatcher.instance.onError`, isolate error ports, guarded zones) is meant to route into. This package's zone fork is a peer entry point that reproduces the same two-branch contract (a `SEVERE` log plus an optional failure span) for the specific case of a plain `runZonedGuarded`-style zone, which is why the two must stay behaviorally aligned. The Flutter widget-binding handlers cannot live here (this package is pure Dart by design); they live in the sibling `zuraffa_flutter` package and feed the same funnel.

| Surface | Owner | Mechanism | Log target | Failure type |
|---|---|---|---|---|
| `installGlobalErrorCapture` | `zuraffa_observability` (this package) | `Zone.current.fork` + `handleUncaughtError` | `Logger('ZuraffaErrorCapture')` | `UnknownFailure.from` |
| `UncaughtErrorFunnel.captureUncaught` | `zuraffa` core | Direct call from any handler | `Logger.root` | `AppFailure.from` |
| `runGuarded` | `zuraffa` core | `runZonedGuarded(body, captureUncaught)` | `Logger.root` (via funnel) | `AppFailure.from` |
| `ZuraffaFlutterErrorCapture.install` | `zuraffa_flutter` | `FlutterError.onError` / `PlatformDispatcher.onError` | via core funnel | `AppFailure.from` |

In a fully wired app the two zone-based mechanisms **compose** rather than compete: `installGlobalErrorCapture()` forks the capture zone first, and `Zuraffa.runGuarded(...)` then runs the boot inside it, layering core's own `runZonedGuarded` handling on top. The README's "Complete capture wiring" section assembles all four pieces, and the ordering constraint that makes the composition safe is the subject of the next page.
Sources: [uncaught_error_funnel.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/uncaught_error_funnel.dart#L10-L72), [uncaught_error_funnel.dart](https://github.com/arrrrny/zuraffa/blob/v7.6.0/lib/src/core/uncaught_error_funnel.dart#L195-L205), [README.md](README.md#L73-L99), [README.md](README.md#L160-L162)

## Test Proofs of the Fork

The capture suite proves the fork end to end without coupling to the trace wire format. It arms the real zone via `installGlobalErrorCapture()`, then throws from inside it with `zone.run(() => scheduleMicrotask(() => throw error))` — the microtask ensures the throw is genuinely *uncaught* and must travel the zone tree to reach the handler. For the log branch it decodes the captured OTLP `resourceLogs` payload and asserts a `SEVERE` record carrying the three `exception.*` attributes. For the span branch it substitutes a capturing `FailureReporter` at the registry boundary — the exact seam `reportUncaughtAsSpan` gates — so the test observes the report one step before it becomes a span, failing if the branch is removed without needing to decode protobuf traces. This design keeps the two paths independently verifiable, mirroring their independence at runtime.
Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L25-L91), [global_error_capture_test.dart](test/global_error_capture_test.dart#L137-L229)

## Where to Go Next

Having seen how one fork feeds both pipelines, continue into [The Binding-Zone Ordering Invariant and the Zone Mismatch Failure](24-the-binding-zone-ordering-invariant-and-the-zone-mismatch-failure) to understand why the fork must precede the first Flutter binding touch. For the mechanics of each destination, read [The Logger to OTLP Logs Pipeline and remoteLogLevel](21-the-logger-to-otlp-logs-pipeline-and-remoteloglevel) and [Mapping AppFailure Types to Spans and Attributes](19-mapping-appfailure-types-to-spans-and-attributes). To see how the ambient-context zone differs from this capture zone, turn to [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation) and its test proofs in [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs).