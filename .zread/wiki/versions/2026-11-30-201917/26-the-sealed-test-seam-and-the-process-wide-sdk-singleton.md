The observability companion ships exactly one sanctioned way for a test to boot the underlying OpenTelemetry SDK and read spans back in-memory: the top-level function `initializeOtelForCapture`. That function is the **sealed test seam** — a narrow, public, barrel-exported entry point that lets a consumer hand in its own `SpanExporter` (in practice, an [OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter)) and receive every ended span without ever importing `dartastic_opentelemetry` directly. The seam exists because the dartastic SDK is a **process-wide singleton**: `OTel.initialize` installs one global provider and refuses to replace it, so test suites must coordinate boot and teardown through `OTel.reset`. This page documents the seam's contract, the singleton constraint it forwards, the canonical test pattern that satisfies both, and the failure modes that arise when the pattern is violated.

Sources: [test_capture.dart](lib/src/test_capture.dart#L1-L43), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L42-L47)

## The Seam in One Function
The entire seam is a single public function in `lib/src/test_capture.dart`. It wraps `OTel.initialize` with three deliberate choices: the caller's `SpanExporter` is wrapped in a `SimpleSpanProcessor` (so every ended span is exported synchronously on the next microtask, not batched), metrics and logs are disabled (the companion owns its own log pipeline and never exported metrics), and platform resource detection is turned off (so the resource is just `service.name` plus `service.version`, matching the pre-dartastic provider). The function returns the same `Future<void>` that `OTel.initialize` returns, so a test can `await` it before producing spans.

```mermaid
flowchart LR
    A[Test setUp] -->|await OTel.reset| B[Global SDK cleared]
    B -->|await initializeOtelForCapture| C[OTel.initialize]
    C --> D[SimpleSpanProcessor wraps<br/>consumer SpanExporter]
    D --> E[Global TracerProvider installed]
    E --> F[Test body: OtelTracer / OTel.tracer<br/>startSpan ... end]
    F --> G[Span exported on next microtask]
    G --> H[Consumer reads exporter.captured]
    H -->|tearDown: await OTel.reset| B
```

The diagram above is the full lifecycle the seam participates in. The seam itself is only the `initializeOtelForCapture` node; the surrounding reset calls are the test's responsibility, and the singleton constraint (next section) is what makes them mandatory rather than optional.

Sources: [test_capture.dart](lib/src/test_capture.dart#L29-L42), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L47)

## The Process-Wide SDK Singleton Constraint
dartastic keeps **one global SDK per process**. `OTel.initialize` installs the global `TracerProvider` and refuses to replace an already-registered provider — a second call throws a `StateError` with the message `OTel.initialize() can only be called once`. The seam does not swallow this error; it forwards it. That is a deliberate contract: a test that accidentally boots the SDK twice should fail loudly, not silently reuse the first provider with the wrong exporter attached.

The companion's own doc comment on `initializeOtelForCapture` states the rule explicitly: never rely on a second call being a no-op — call `OTel.reset` before re-initializing, typically in `setUp`. The reset is async and returns a `Future<void>`, so it must be awaited; dropping the await leaves the global provider installed and the next `initialize` throws.

| Call | Behavior | Who relies on it |
|---|---|---|
| `OTel.initialize(...)` (first call) | Installs global provider, returns `Future<void>` | Seam, production bootstrap |
| `OTel.initialize(...)` (second call) | Throws `StateError` | Seam forwards; production swallows |
| `OTel.reset()` | Clears the global provider | Every test `setUp`/`tearDown` |
| `OTel.defaultResource` | Read-only view of the installed resource | `serviceName` assertion |

Sources: [test_capture.dart](lib/src/test_capture.dart#L13-L17), [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L49-L60)

## The Canonical Test Pattern
Every test file in the suite that boots the SDK follows the same three-step shape: reset in `setUp`, boot through the seam (or through `OTel.initialize` directly when the test is specifically about the seam's own behavior), and reset again in `tearDown`. The reset in `tearDown` is not redundant — it guarantees the next test in the same file starts from a clean global even if the current test throws before its own cleanup.

The canonical pattern, taken verbatim from the seam's own coverage file, is:

```dart
setUp(() async {
  adapter = OtelAdapter();
  await OTel.reset();          // clear any provider a prior test left behind
});

tearDown(() async {
  await OTel.reset();          // leave the process clean for the next test
});

test('a consumer-built exporter receives spans through the seam', () async {
  await initializeOtelForCapture(adapter);
  OTel.tracer().startSpan('seam.span').end();
  await Future<void>.delayed(Duration.zero);   // let SimpleSpanProcessor export
  expect(adapter.spanNames, contains('seam.span'));
});
```

The `Future<void>.delayed(Duration.zero)` is the second non-obvious piece: `SimpleSpanProcessor` exports on a microtask, not synchronously inside `span.end()`, so a test that asserts immediately after `end()` without yielding will see an empty capture. The same one-microtask yield appears in `otel_adapter_test.dart` and `telemetry_hook_test.dart`, which is the tell that this is the suite-wide convention rather than a one-off.

Sources: [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L17-L36), [otel_adapter_test.dart](test/otel_adapter_test.dart#L20-L52), [telemetry_hook_test.dart](test/telemetry_hook_test.dart#L174-L189)

## What the Seam Pins
The seam's coverage file (`test_capture_seam_test.dart`) was added as a PR-review fix precisely because the seam had shipped untested — `otel_adapter_test.dart` boots the SDK through its own private `boot()` helper, so a wiring typo in `initializeOtelForCapture` would have passed the whole suite green. The file therefore pins three contracts, and each one maps to a documented behavior of the seam:

| Contract | Assertion | Why it matters |
|---|---|---|
| Consumer exporter receives spans | `adapter.spanNames` contains `'seam.span'` | Proves the seam actually wires the caller's exporter into the global pipeline |
| `serviceName` override lands in `service.name` | `OTel.defaultResource` attributes contain `service.name == 'seam-test'` | Proves the explicit argument outranks the environment, as documented |
| Second call throws | `expectLater(..., throwsStateError)` | Proves the seam forwards dartastic's singleton contract instead of swallowing it |

The `serviceName` assertion reads `OTel.defaultResource` — a dartastic API that is re-exported through the barrel — and flattens its attributes into a `Map<String, Object>` for lookup. This is the one place in the suite where a test reaches for the resource directly, and it does so only because the seam's contract is specifically about what lands in that resource.

Sources: [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L1-L7), [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L38-L60), [test_capture.dart](lib/src/test_capture.dart#L19-L25)

## Seam Versus Production Bootstrap
The seam and the production bootstrap both call `OTel.initialize`, but they differ in three ways that matter for test authors. The production path lives in `OtelFailureReporter.initialize` and is the one that runs when an app calls `ZuraffaObservability.enableOtelReporting`. It installs a `BatchSpanProcessor` with an OTLP/HTTP exporter pointed at the real collector, and it **catches** `StateError` so that creating a second `OtelFailureReporter` (common in tests and re-initialization) reuses the existing global provider instead of crashing.

| Dimension | `initializeOtelForCapture` (seam) | `OtelFailureReporter.initialize` (production) |
|---|---|---|
| Span processor | `SimpleSpanProcessor` (synchronous, per-span) | `BatchSpanProcessor` (batched, network) |
| Exporter | Caller-supplied (typically `OtelAdapter`) | `OtlpHttpSpanExporter` to the collector |
| Metrics / logs | Both `false` | Both `false` |
| Platform resources | `detectPlatformResources: false` | `detectPlatformResources: false` |
| Second-call `StateError` | Forwarded (test must see it) | Swallowed (reuse global provider) |
| Reset responsibility | Test's `setUp`/`tearDown` | Not applicable (one-shot at app boot) |

The asymmetry in `StateError` handling is the single most important distinction. A test that needs a fresh capture must reset first; production code that may run twice must tolerate the singleton. Confusing the two — for example, calling `initializeOtelForCapture` twice in one test and expecting the second exporter to receive spans — produces a `StateError`, not a silent fallback.

Sources: [test_capture.dart](lib/src/test_capture.dart#L29-L42), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L110)

## Pitfalls and Disambiguation
The singleton model creates a small set of recurring failure modes. The table below maps each symptom to its cause and the fix, drawn from the patterns the suite already enforces.

| Symptom | Cause | Fix |
|---|---|---|
| `StateError: OTel.initialize() can only be called once` | Missing or un-awaited `OTel.reset()` in `setUp` | `await OTel.reset()` before every boot |
| Capture is empty after `span.end()` | Asserted without yielding to the microtask | `await Future<void>.delayed(Duration.zero)` |
| `service.name` assertion sees the wrong value | `serviceName` not passed; environment variable won | Pass `serviceName` explicitly to pin it |
| Second test in a file sees the first test's spans | `tearDown` reset missing | Reset in both `setUp` and `tearDown` |
| Seam typo passes the suite | Test boots via a private helper instead of the seam | Add a seam-coverage test like `test_capture_seam_test.dart` |

A related but distinct singleton lives in the tracer layer: `OtelTracer.instance` is a process-wide singleton that is wired into core's `TraceObserver` seam by `ZuraffaObservability.init()`. That singleton is about *which tracer object* core sees, not about *which SDK provider* is installed — the two are orthogonal. The `trace_seam_init_test.dart` file pins the former (saving and restoring `TraceObserver.instance` around the assertion), while the seam tests pin the latter. Keeping the two singletons mentally separate avoids the mistake of calling `OTel.reset` when you actually meant to restore `TraceObserver.instance`.

Sources: [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L17-L26), [otel_tracer.dart](lib/src/otel_tracer.dart#L75-L81), [trace_seam_init_test.dart](test/trace_seam_init_test.dart#L14-L29), [facade.dart](lib/src/facade.dart#L32-L36)

## Where to Go Next
With the seam and the singleton constraint understood, the natural next step is to see how the captured spans are produced and asserted in detail — [In-Memory Capture-and-Assert with OtelAdapter](25-in-memory-capture-and-assert-with-oteladapter) covers the `OtelAdapter` itself, the `SpanSnapshot` shape, and the `byName` / `hasSpan` / `spanNames` accessors the seam feeds. From there, [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs) shows the other major test pattern that boots the SDK directly (via `setUpAll` with a discarding exporter) because it asserts on ambient context rather than on captured spans, and [Integration Testing Against a Live OTLP Collector](28-integration-testing-against-a-live-otlp-collector) covers the separate `@Tags(['integration', 'slow'])` suite that bypasses the seam entirely and talks to a real collector over HTTP.