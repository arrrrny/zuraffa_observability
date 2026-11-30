Every app eventually throws somewhere no `try`/`catch` is watching — a stray microtask, a timer callback, an isolate event. `ZuraffaObservability.installGlobalErrorCapture` is the pure-Dart half of the observability package that closes that gap: it forks the current zone with an uncaught-error handler so that errors escaping *all* guarded code still land in your telemetry pipeline. This page walks intermediate developers through what the call actually arms, the two output paths an escaped error takes, the idempotency guarantee, and the ordering rules that make it work in a real Flutter boot.

Sources: [facade.dart](lib/src/facade.dart#L78-L119)

## What the Call Arms

`installGlobalErrorCapture` performs one focused action: it takes `Zone.current` and forks it with a `ZoneSpecification` whose `handleUncaughtError` routes every escaped error into a private funnel. The forked zone is stored and returned, so you can run your application (or its guarded bootstrap) inside it. Nothing else in the process changes — no global handlers are replaced, no Flutter binding is touched. The method is `async` and returns the guarded `Zone` it created.

```dart
static Future<Zone> installGlobalErrorCapture({
  bool reportUncaughtAsSpan = true,
}) async {
  if (_installed) return _captureZone!;
  _installed = true;

  final guarded = Zone.current.fork(
    specification: ZoneSpecification(
      handleUncaughtError: (self, parent, zone, error, stackTrace) {
        _captureUncaught(error, stackTrace, reportUncaughtAsSpan);
      },
    ),
  );
  _captureZone = guarded;
  return guarded;
}
```

The single configuration knob is **`reportUncaughtAsSpan`**, which defaults to `true`. It controls whether an escaped error is *also* emitted as a failure span, on top of always being logged. The parameter table below summarizes the surface.

| Parameter | Type | Default | Effect |
| --- | --- | --- | --- |
| `reportUncaughtAsSpan` | `bool` | `true` | When `true`, the escaped error is additionally reported as an `UnknownFailure` through `FailureReporterRegistry`, becoming a `failure.*` span. When `false`, only the SEVERE log path runs. |

Sources: [facade.dart](lib/src/facade.dart#L104-L119)

## The Two Output Paths of an Escaped Error

When an error escapes every `try`/`catch` in the guarded zone (and every zone it forks), the handler `_captureUncaught` runs. It always does one thing and conditionally does a second, giving each escaped error a dual identity in telemetry: a **log record** and, optionally, a **failure span**.

```mermaid
flowchart TD
    A["Error escapes all try/catch<br/>inside guarded zone"] --> B["handleUncaughtError<br/>_captureUncaught(error, stack)"]
    B --> C["_captureLogger.severe(<br/>'Uncaught error', error, stack)"]
    C --> D["Logger 'ZuraffaErrorCapture'<br/>SEVERE record"]
    D --> E["OtelLogExporter batches<br/>→ OTLP /v1/logs"]
    E --> F["exception.type<br/>exception.message<br/>exception.stacktrace"]
    B --> G{"reportUncaughtAsSpan?"}
    G -- "true (default)" --> H["FailureReporterRegistry.reportFailure(<br/>UnknownFailure.from(error, stack))"]
    H --> I["OtelFailureReporter<br/>→ failure.* span"]
    G -- "false" --> J["Log path only"]
```

The **log path** is unconditional and reuses infrastructure you already configured. The SEVERE record is emitted on a dedicated logger named `ZuraffaErrorCapture`, which the already-registered `OtelLogExporter` picks up (it listens on `Logger.root.onRecord` for `remoteLogLevel` and above) and batches to OTLP `/v1/logs` with `exception.type`, `exception.message`, and `exception.stacktrace` attributes — no new export path is introduced.

The **span path** is gated by `reportUncaughtAsSpan`. When enabled, the error is wrapped as an `UnknownFailure` and pushed through `FailureReporterRegistry.instance.reportFailure`, which the registered `OtelFailureReporter` turns into a `failure.*` span. This is the exact seam the flag controls, which is why the test suite asserts at the registry boundary rather than decoding the trace wire format.

Sources: [facade.dart](lib/src/facade.dart#L131-L145), [global_error_capture_test.dart](test/global_error_capture_test.dart#L73-L91)

## Idempotency and Capture-State Introspection

The capture is a process-wide, one-shot arming. The first call forks the zone and flips an internal `_installed` flag; every subsequent call short-circuits and returns the *same* zone created by the first call. This makes it safe to call from multiple entry points (for example, a re-entrant `main()` in integration tests) without stacking nested handlers.

Two supporting members round out the surface. The `captureZone` getter exposes the armed zone (or `null` before it ran) so callers can inspect or reuse it, and `resetCaptureForTesting` clears the state so a fresh zone is armed on the next call — a test-only affordance that production callers never need.

| Member | Kind | Purpose |
| --- | --- | --- |
| `installGlobalErrorCapture(...)` | method | Forks and arms the guarded zone (idempotent). |
| `captureZone` | getter | Returns the armed `Zone`, or `null` before arming. |
| `resetCaptureForTesting()` | method | Clears capture state so the next call re-arms. Test-only. |

Sources: [facade.dart](lib/src/facade.dart#L26-L30), [facade.dart](lib/src/facade.dart#L107-L129)

## Running Inside the Guarded Zone

Arming the zone is only half the job — the code you want guarded must actually *run* inside it. The returned zone is the boundary: an error only hits the handler if it escapes within that zone or a zone forked from it. The test suite demonstrates the minimal pattern: arm the zone, then `zone.run(...)` a microtask that throws.

```dart
final zone = await ZuraffaObservability.installGlobalErrorCapture();
zone.run(() {
  scheduleMicrotask(() => throw StateError('boom-from-zone'));
});
```

The three acceptance behaviors are each proven against a fake OTLP collector: an uncaught zone error produces a batched SEVERE log record carrying the exception attributes; with the span flag on, an `UnknownFailure` reaches a registered reporter; and with the flag off, no failure report is produced at all while the SEVERE log still fires.

| Scenario | Flag | Expected telemetry |
| --- | --- | --- |
| Uncaught zone error | default | SEVERE OTLP log record with `exception.*` attributes |
| Uncaught zone error | `true` | SEVERE log **and** an `UnknownFailure` report → `failure.*` span |
| Uncaught zone error | `false` | SEVERE log only; no failure report reaches reporters |

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L137-L229)

## Ordering Rules for a Real App

In a Flutter application, `installGlobalErrorCapture` is step 2 of a four-piece wiring, and its position is load-bearing. You must fork the capture zone **before the first binding touch** and run the entire boot — `runApp` included — inside the returned zone. Calling `ensureInitialized()` in the root zone and then mounting in the capture zone triggers Flutter's `Zone mismatch.` assertion. Because the funnel routes through `Logger`, the captured errors flow to your OTLP logs automatically through the exporter you already registered. The precise boot ordering, the binding-zone invariant, and the Flutter-side handlers (`FlutterError.onError` / `PlatformDispatcher.instance.onError`, which live in the sibling `zuraffa_flutter` package) are covered in dedicated pages.

Sources: [README.md](README.md#L101-L162), [facade.dart](lib/src/facade.dart#L93-L101)

## Where to Go Next

Having armed the funnel, continue with the boot sequence that makes it effective in a Flutter app: [Boot Ordering for a Flutter App Inside the Capture Zone](7-boot-ordering-for-a-flutter-app-inside-the-capture-zone). To understand the mechanism that carries escaped errors to both logs and spans, read [Forking the Zone: How Escaped Errors Reach Both Logs and Spans](23-forking-the-zone-how-escaped-errors-reach-both-logs-and-spans), and for the invariant that governs where the binding may be initialized, see [The Binding-Zone Ordering Invariant and the Zone Mismatch Failure](24-the-binding-zone-ordering-invariant-and-the-zone-mismatch-failure). To confirm the export side is already in place before you arm capture, revisit [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting).