Verifying telemetry without a collector is a plumbing problem, not an assertion problem: the interesting question is whether a span with the right name, status, and attribute keys actually reaches an exporter, and the network is noise. `OtelAdapter` removes that noise by implementing the **real production `SpanExporter` interface** and writing every ended span into a plain in-memory list, so the whole `TelemetryHook` → `OtelTracer` → dartastic SDK pipeline executes unchanged and the test reads results back as `SpanSnapshot` records. This page covers the adapter's dual-interface design, the boot seam that installs it, the assertion API it exposes, and the reset discipline the process-wide SDK singleton imposes.

Sources: [otel_adapter.dart](lib/src/otel_adapter.dart#L4-L13), [test_capture.dart](lib/src/test_capture.dart#L1-L11)

## One Class, Two Interfaces

The design decision that makes the adapter useful is that it is not a mock. It is a `final class` that simultaneously implements dartastic's `otel.SpanExporter` — the same interface the live OTLP/HTTP exporter implements — and core's light `SimulationSpanCapture` seam. Because the vendor-typed half lives in the companion while the seam half lives in `zuraffa` core, the adapter is the exact point where the dependency direction of the split becomes concrete: core never names an OTel type, and the vendor-typed exporter never leaks into core.

```mermaid
classDiagram
    class SpanExporter {
        <<dartastic interface>>
        +export(List~Span~ spans)
        +forceFlush()
        +shutdown()
    }
    class SimulationSpanCapture {
        <<zuraffa core seam>>
    }
    class OtelAdapter {
        -List~SpanSnapshot~ _captured
        -bool _shutdown
        +captured
        +spanNames
        +byName(String)
        +hasSpan(String)
        +isShutdown
        +reset()
    }
    class SpanSnapshot {
        <<core value type>>
        +String name
        +SpanStatusCode status
        +Map attributes
    }
    SpanExporter <|.. OtelAdapter
    SimulationSpanCapture <|.. OtelAdapter
    OtelAdapter ..> SpanSnapshot : produces
```

The historical note matters for reading the test suite: the adapter was moved out of core's simulation module by spec `1653-trim-heavy-deps` (issue #1661), and when the base migrated to dartastic the tests moved with it and were re-pointed at the `SpanSnapshot` shape the simulation certification already asserted on. That continuity is why the assertions in the suite read as wire-format pins rather than as tests of the adapter itself.

Sources: [otel_adapter.dart](lib/src/otel_adapter.dart#L1-L13), [otel_adapter_test.dart](test/otel_adapter_test.dart#L1-L9), [zuraffa_observability.dart](lib/zuraffa_observability.dart#L40-L40)

## What Actually Lands in Memory

`export` is the only method that does work. For each ended span it flattens the vendor attribute list into a plain `Map<String, Object>` and appends a `SpanSnapshot` carrying exactly three things: `name`, `status`, and `attributes`. Everything else a span carries — events, links, kind, timestamps, the resource — is dropped at this boundary. Assertions therefore operate on the triple the simulation certification cares about, and nothing in the suite depends on the vendor span object surviving.

| Member | Kind | Contract |
| --- | --- | --- |
| `captured` | getter | All records in export order, wrapped in `List.unmodifiable` |
| `spanNames` | getter | Just the names, in export order |
| `byName(name)` | method | First record with that name, or `null` |
| `hasSpan(name)` | method | `byName(name) != null` |
| `isShutdown` | getter | Whether `shutdown()` was called |
| `reset()` | method | Clears the buffer between scenarios |
| `export(spans)` | override | No-op after `shutdown()`; otherwise appends snapshots |
| `forceFlush()` | override | Deliberately empty — there is nothing to flush |
| `shutdown()` | override | Sets the latch; later exports are silently discarded |

The shutdown latch is the one behavioural subtlety worth internalising: `export` returns early when `_shutdown` is true, so spans ended after a `shutdown()` call vanish rather than raising. A test that unexpectedly captures nothing should check the latch before suspecting the pipeline.

Sources: [otel_adapter.dart](lib/src/otel_adapter.dart#L13-L38), [otel_adapter.dart](lib/src/otel_adapter.dart#L40-L67)

## Booting the Capture

Installing the adapter means booting the dartastic SDK with it as the **only** span processor. The package exposes a sealed helper for exactly that, `initializeOtelForCapture(exporter, {serviceName, endpoint})`, which wraps `OTel.initialize` with `SimpleSpanProcessor(exporter)`, metrics off, logs off, and platform resource detection off. The suite's own adapter tests predate the helper and use a private `boot()` with an explicit `serviceName` and `endpoint`; both routes produce the same wiring.

| Aspect | `initializeOtelForCapture` | Test-local `boot()` |
| --- | --- | --- |
| Processor | `SimpleSpanProcessor(exporter)` | `SimpleSpanProcessor(adapter)` |
| Metrics / logs | Off / off | Off / off |
| Platform resource detection | Off | Off |
| `serviceName` / `endpoint` | Default `null` → dartastic defaults and `OTEL_*` env vars | Pinned (`'simulation-test'`, `http://localhost:4318`) |
| Vendor import needed | No — types come from the facade | Yes (`otel.OTel`, `otel.SimpleSpanProcessor`) |

`SimpleSpanProcessor` is what makes the loop tight: export happens at `span.end()` rather than on a batch timer, so a single `await Future<void>.delayed(Duration.zero)` is enough to let the microtask run before asserting. This is the sharpest contrast with production, where `BatchSpanProcessor` and the OTLP HTTP exporter sit behind the same interface and require an explicit `flush()`.

Sources: [test_capture.dart](lib/src/test_capture.dart#L29-L42), [otel_adapter_test.dart](test/otel_adapter_test.dart#L31-L51), [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L28-L36)

## The Capture-and-Assert Loop

Every capture test in the repository follows the same five steps. The flowchart below is the canonical shape; the code that follows is the real wire-format test from the telemetry hook suite.

```mermaid
flowchart TD
    A["setUp: adapter = OtelAdapter()<br/>await OTel.reset()"] --> B["boot: initializeOtelForCapture(adapter)<br/>or local boot() with SimpleSpanProcessor"]
    B --> C["exercise the real pipeline<br/>hook / OtelTracer / OTel.tracer()"]
    C --> D["span.end() → SimpleSpanProcessor → adapter.export"]
    D --> E["await Future.delayed(Duration.zero)"]
    E --> F["assert: spanNames / byName / hasSpan<br/>attributes and status"]
    F --> G["tearDown: await OTel.reset()"]
```

```dart
setUp(() async {
  capture = OtelAdapter();
  await otel.OTel.reset();
  await otel.OTel.initialize(
    serviceName: 'telemetry-hook-test',
    endpoint: 'http://127.0.0.1:4318',
    spanProcessor: otel.SimpleSpanProcessor(capture),
    enableMetrics: false,
    enableLogs: false,
    detectPlatformResources: false,
  );
});

// ... drive HookPhase.pre then HookPhase.success through the hook ...
await Future<void>.delayed(Duration.zero);

final span = capture.byName('usecase.PlaceOrderUseCase');
expect(span, isNotNull, reason: 'captured: ${capture.spanNames.join(', ')}');
expect(span!.attributes['usecase.name'], 'PlaceOrderUseCase');
expect(span.attributes['usecase.phase'], 'success');
expect(span.attributes['usecase.duration_ms'], 12);
```

Two habits in that snippet are worth copying. The `reason:` argument dumps `spanNames` on failure, which converts an opaque null assertion into a direct answer about what was captured. And the assertions target **exact attribute keys and values** — `usecase.name`, `usecase.phase`, `usecase.duration_ms` — which is what makes the test a migration guard: a base swap that renames a key fails here instead of silently changing the wire format.

Sources: [telemetry_hook_test.dart](test/telemetry_hook_test.dart#L167-L226), [otel_adapter_test.dart](test/otel_adapter_test.dart#L41-L59)

## What the Capture Proves, and What It Cannot

The adapter test suite pins three distinct claims, and it is useful to keep them separate when reading a failure.

| Test | Claim it pins |
| --- | --- |
| `captures spans produced through the real SDK pipeline` | A span started via `OTel.tracer()` and ended reaches the adapter with its attribute map intact, and an unrelated name is absent |
| `capture-and-assert: ended spans report their status` | `SpanStatusCode.Unset` for a clean span, `SpanStatusCode.Error` for one with `setStatus(Error, 'boom')` |
| `implements the production SpanExporter interface` | `OtelAdapter` is an `otel.SpanExporter`; `forceFlush()` and `shutdown()` are callable and `isShutdown` flips |

Beyond those, the seam test adds two contracts that only exist because the SDK is global: `serviceName` lands in the `service.name` **resource** attribute (read from `OTel.defaultResource`, not from a span, since the adapter discards resources), and a second `initializeOtelForCapture` in the same process throws `StateError`. The seam forwards that error rather than swallowing it, so a test suite that boots twice fails loudly.

Sources: [otel_adapter_test.dart](test/otel_adapter_test.dart#L61-L85), [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L38-L60)

## Reset Discipline

dartastic keeps one process-wide SDK, and `OTel.initialize` refuses to replace an already-registered provider. The practical rule is therefore mechanical: construct a fresh `OtelAdapter` and `await OTel.reset()` in `setUp`, then `await OTel.reset()` again in `tearDown`, so each test owns its own provider and its own empty capture buffer. Production code never trips over this because `OtelFailureReporter` absorbs the repeat; only test bootstrap and a re-entrant `main()` that bypasses `enableOtelReporting` surface it. The full singleton semantics and the sealed-seam rationale are dissected in [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton).

Sources: [otel_adapter_test.dart](test/otel_adapter_test.dart#L20-L29), [test_capture.dart](lib/src/test_capture.dart#L13-L17), [otel_tracer.dart](lib/src/otel_tracer.dart#L313-L322)

## Capture Points in This Repository

| Location | Capture style | What it asserts |
| --- | --- | --- |
| `test/otel_adapter_test.dart` | `OtelAdapter` + local `boot()` | Adapter contract: names, attributes, status, shutdown |
| `test/test_capture_seam_test.dart` | `initializeOtelForCapture` | Seam wiring, `service.name` override, single-boot `StateError` |
| `test/telemetry_hook_test.dart` | `OtelAdapter` + `SimpleSpanProcessor` | Hook wire format: `usecase.<Name>` and its attribute keys |
| `test/global_error_capture_test.dart` | Fake `http.Client` + capturing `FailureReporter` | Log and failure-report paths, observed one step before the wire |

The last row is the deliberate counter-example: when the assertion target is an OTLP log record or a failure report rather than a span, the suite captures at the HTTP transport or the registry boundary instead, so the test does not have to decode a protobuf trace payload. `OtelAdapter` is the right seam precisely when the thing under test is a span.

Sources: [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L1-L8), [global_error_capture_test.dart](test/global_error_capture_test.dart#L73-L91), [example/README.md](example/README.md#L30-L37)

## Troubleshooting

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| `StateError` from the boot call | Second `OTel.initialize` in one process | `await OTel.reset()` in `setUp` before booting |
| `byName(...)` returns `null` | Span ended after `shutdown()`, or the microtask has not run | Check `isShutdown`; add `await Future<void>.delayed(Duration.zero)` |
| Attribute assertion fails but the span exists | Key renamed, or value flattened to a different type | Compare against the exact key set in [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions) |
| `service.name` assertion fails | `serviceName` left `null`, so the env var or dartastic default won | Pass `serviceName` explicitly to pin it |
| Spans captured but status is `Unset` | `setStatus` never called on the span | Set status explicitly, as `endSpanWithError` does |

Sources: [test_capture.dart](lib/src/test_capture.dart#L19-L25), [otel_adapter.dart](lib/src/otel_adapter.dart#L40-L47), [otel_tracer.dart](lib/src/otel_tracer.dart#L205-L214)

## Where to Go Next

The adapter is one half of the verification story; the seam that installs it and the singleton it must respect are covered in [The Sealed Test Seam and the Process-Wide SDK Singleton](26-the-sealed-test-seam-and-the-process-wide-sdk-singleton). For proofs that ambient context behaves correctly under concurrency — read through the same boot pattern — continue to [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs), and for the same pipeline pointed at a real Docker collector rather than memory, see [Integration Testing Against a Live OTLP Collector](28-integration-testing-against-a-live-otlp-collector). To understand which attribute keys the hook emits and why they are pinned, read [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering) and [Span and Log Attribute Naming Conventions](30-span-and-log-attribute-naming-conventions).