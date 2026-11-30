`installGlobalErrorCapture()` arms a zone, but arming is not capturing: an escaped error only reaches telemetry if the code that throws actually executes *inside* the returned zone. In a Flutter app that requirement collides with a second, independent constraint — Flutter's binding records the zone it was first initialized in, and `runApp` asserts against that record on every mount. This page is the ordering discipline that satisfies both at once: which of the four capture pieces runs where, why the fork must precede the first binding touch, and how to prove your boot is wired correctly rather than merely compiling. It assumes you have already armed the funnel and exported spans; the mechanism behind the zone fork is covered in [Forking the Zone: How Escaped Errors Reach Both Logs and Spans](23-forking-the-zone-how-escaped-errors-reach-both-logs-and-spans), and the invariant itself is dissected in [The Binding-Zone Ordering Invariant and the Zone Mismatch Failure](24-the-binding-zone-ordering-invariant-and-the-zone-mismatch-failure).

Sources: [README.md](README.md#L101-L125), [facade.dart](lib/src/facade.dart#L78-L119)

## The Four Pieces and Who Owns Them

The observability companion is **pure Dart** — `pubspec.yaml` declares only `dartastic_opentelemetry`, `logging`, and `zuraffa`, with no Flutter dependency — so a complete capture wiring is necessarily an assembly of pieces from three packages. That ownership split is what makes the boot order non-obvious: no single package can enforce it, and the piece that must run first (the zone fork) is not the piece that most developers reach for first (the binding).

| # | Piece | Owner | Call | Ordering role |
| --- | --- | --- | --- | --- |
| 1 | Export side | this package | `ZuraffaObservability.init()` + `enableOtelReporting(...)` | Must precede any span or log production; otherwise the tracer is inert and records have no exporter |
| 2 | Pure-Dart capture | this package | `ZuraffaObservability.installGlobalErrorCapture()` | Must precede the **first binding touch**; returns the zone the whole boot runs in |
| 3 | Flutter capture | `zuraffa_flutter` | `ZuraffaFlutterErrorCapture.install()` | Wires `FlutterError.onError` / `PlatformDispatcher.instance.onError` into the same funnel; cannot live here |
| 4 | Guarded boot | core `zuraffa` | `Zuraffa.runGuarded(...)` | Runs the app in a guarded zone so escaped errors reach the capture path armed in step 2 |

Sources: [README.md](README.md#L73-L99), [pubspec.yaml](pubspec.yaml#L11-L18)

Piece 1 is not optional preparation you can defer. `OtelTracer` resolves its tracer lazily and **falls back to dartastic's no-op API tracer** while the SDK is uninitialized, so a span started before `enableOtelReporting` is silently discarded rather than buffered — and `enableOtelReporting(exportLogs: true)` is what registers the `OtelLogExporter` that the capture funnel's SEVERE records depend on. The failure mode is silence, not an exception, which is precisely why the ordering table below treats "export before production" as a hard rule.

Sources: [otel_tracer.dart](lib/src/otel_tracer.dart#L321-L329), [facade.dart](lib/src/facade.dart#L38-L76)

## The Boot Sequence

Read the flow as a strict nesting: the fork happens in the root zone, and every subsequent step — export, Flutter capture, binding initialization, guarded mount — happens inside the zone the fork returned. The single decision point that decides whether your app is captured or merely instrumented is whether any binding touch precedes the fork.

```mermaid
flowchart TD
    A["main() starts<br/>Zone.current = root"] --> B["await installGlobalErrorCapture()<br/>(fork BEFORE any binding touch)"]
    B --> C["captureZone.run( async { ... } )"]
    C --> D["ZuraffaObservability.init()<br/>wire otel TraceObserver"]
    D --> E["await enableOtelReporting(...)<br/>OtelFailureReporter + OtelLogExporter"]
    E --> F["ZuraffaFlutterErrorCapture.install()<br/>(zuraffa_flutter)"]
    F --> G["WidgetsFlutterBinding.ensureInitialized()<br/>records Zone.current = captureZone"]
    G --> H["await Zuraffa.runGuarded(() async { runApp(app); })"]
    H --> I{"Any binding touch<br/>before step B?"}
    I -- "no" --> J["binding zone == mount zone<br/>boot captured, no assert"]
    I -- "yes" --> K["binding zone = root<br/>runApp zone = captureZone"]
    K --> L["debugCheckZone('runApp') fails<br/>'Zone mismatch.' per boot"]
    L --> M["assert routed to telemetry<br/>→ spurious failure.* span"]
```

Two properties of this flow are load-bearing and easy to lose in a refactor. First, `captureZone.run` wraps the **entire** boot, not just the `runApp` call: a binding touch that happens during configuration is exactly as fatal as one in `main` itself. Second, `ensureInitialized()` is idempotent, so keeping it inside the zone costs nothing and repairs nothing on its own — it is the *position*, not the call, that satisfies the invariant.

Sources: [README.md](README.md#L107-L125), [facade.dart](lib/src/facade.dart#L104-L119)

## The Binding-Zone Invariant

`WidgetsFlutterBinding.ensureInitialized()` records `Zone.current` as the binding's zone (`BindingBase._debugBindingZone`), and Flutter's `runApp` asserts `debugCheckZone('runApp')` against that record on every call. The invariant is therefore a single equality: **the zone that first initializes the binding must be the zone `runApp` mounts in.** Violating it does not throw in release builds — the check is a debug-only assert — but it does produce a visible, recurring symptom, and that symptom is telemetry noise rather than a crash.

| Symptom | Zone state | What actually happened | Fix |
| --- | --- | --- | --- |
| `Zone mismatch.` printed on every boot (debug) | binding = root, mount = capture | `ensureInitialized()` (explicit or implicit) ran before the fork | Move the fork to the top of `main()`, above every binding touch |
| Spurious `failure.*` spans at app start, no user action | binding = root, mount = capture | The debug assert is routed into the capture funnel as a failure report | Same as above; the spans disappear once the zones match |
| No log records and no spans for a genuinely uncaught error | boot ran outside the returned zone | `captureZone.run(...)` wrapped only part of the boot, or was never entered | Run the whole boot inside the returned zone |
| Boot works, but nothing is exported | export side ran after production began | `init()` / `enableOtelReporting()` executed after the first span or log | Export first inside the zone, before any traced work |

Sources: [README.md](README.md#L119-L125), [example/README.md](example/README.md#L65-L72)

## The Canonical main()

The reference wiring is short enough to hold in your head, and the comment markers matter more than they look: they encode the dependency direction. Note that the fork is the only statement outside `captureZone.run`, and that `runGuarded` sits *inside* the capture zone rather than wrapping it — the outer fork is what guarantees the binding and the mount agree.

```dart
import 'package:flutter/widgets.dart';
import 'package:zuraffa/zuraffa.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';
// import 'package:zuraffa_flutter/zuraffa_flutter.dart'; // step 3

Future<void> main() async {
  // 2 — fork the capture zone FIRST, before anything touches the binding
  //     (directly or through dotenv / Hive / package:flutter).
  final captureZone =
      await ZuraffaObservability.installGlobalErrorCapture();

  await captureZone.run(() async {
    // 1 — export side. Every binding touch below runs INSIDE `captureZone`,
    //     so the binding's recorded zone matches the one `runApp` mounts in.
    ZuraffaObservability.init();
    await ZuraffaObservability.enableOtelReporting(
      collectorEndpoint: Uri.parse('https://otel.example.com/v1/traces'),
      serviceName: 'my_app',
      exportLogs: true,
    );
    // ZuraffaFlutterErrorCapture.install();        // 3
    WidgetsFlutterBinding.ensureInitialized();    // idempotent; inside the zone

    // 4 — guarded boot: the whole boot, runApp included, is already in the
    //     capture zone; runGuarded adds core's own uncaught-error handling.
    await Zuraffa.runGuarded(() async {
      runApp(const MyApp());
    });
  });
}
```

Because the funnel emits through `Logger`, an escaped error needs no dedicated export path: the SEVERE record on `ZuraffaErrorCapture` is picked up by the `OtelLogExporter` registered in step 1 and batched to OTLP `/v1/logs` with `exception.type` / `exception.message` / `exception.stacktrace`.

Sources: [README.md](README.md#L127-L162), [facade.dart](lib/src/facade.dart#L17-L24)

## What Counts as a Binding Touch

The trap is that `ensureInitialized()` is rarely called explicitly by application code. Any package that needs the binding will call it internally, and the first such call fixes the binding's zone for the process. The repository documents two concrete implicit offenders; treat the category, not the list, as the rule.

| Kind | Example | Documented behavior | Ordering consequence |
| --- | --- | --- | --- |
| Explicit | `WidgetsFlutterBinding.ensureInitialized()` | Records `Zone.current` | Must be inside the capture zone |
| Implicit | `dotenv.load()` | Initializes the binding internally | Must run inside the capture zone |
| Implicit | `Hive.initFlutter()` | Initializes the binding internally | Must run inside the capture zone |
| Implicit | any other package that requires the binding | Same mechanism, package-specific | Audit before moving boot steps out of the zone |

Sources: [README.md](README.md#L107-L117), [example/README.md](example/README.md#L50-L62)

## Ordering Constraints Beyond the Binding

The binding invariant is the famous one, but a correct boot satisfies four independent constraints. They are listed here as a checklist because they fail silently and in different ways: the binding constraint fails loudly in debug, the export constraint fails by omission, and the SDK constraint fails only in tests that re-enter the process.

| Constraint | Requirement | Failure if violated | Evidence |
| --- | --- | --- | --- |
| Capture before binding | fork precedes first binding touch | `Zone mismatch.` + spurious failure spans | `installGlobalErrorCapture` forks `Zone.current` and returns it |
| Export before production | `init()` + `enableOtelReporting()` before any traced/logged work | spans dropped on the no-op tracer; no log exporter | `OtelTracer` falls back to the no-op API tracer |
| Hook after export | `Zuraffa.registerHook(TelemetryHook())` after export is wired | use-case spans inert | the hook starts spans through `OtelTracer.instance` |
| One SDK per process | `OTel.initialize` runs once; the reporter swallows the repeat `StateError` | second initialization throws outside the reporter | `OtelFailureReporter.initialize` catches `StateError` |

Sources: [facade.dart](lib/src/facade.dart#L104-L119), [otel_tracer.dart](lib/src/otel_tracer.dart#L157-L161), [otel_failure_reporter.dart](lib/src/otel_failure_reporter.dart#L90-L110), [telemetry_hook.dart](lib/src/telemetry_hook.dart#L19-L30)

The test seam makes the one-per-process rule explicit rather than incidental: `initializeOtelForCapture` forwards dartastic's contract and **throws** on a second call in the same process, which is why suites call `OTel.reset()` between tests instead of relying on a no-op second boot. Production code never hits this because the reporter absorbs the repeat, but a boot path that initializes the SDK a second time — for instance a re-entrant `main()` that bypasses `enableOtelReporting` — will surface it.

Sources: [test_capture.dart](lib/src/test_capture.dart#L11-L18), [test_capture_seam_test.dart](test/test_capture_seam_test.dart#L14-L31)

## Re-Entry: Integration Tests and a Second main()

Flutter integration tests frequently call `main()` again to mount a second application instance in the same process. That path must re-enter the **same** armed zone, and it may keep its `ensureInitialized()` because the call is idempotent. `installGlobalErrorCapture` is itself idempotent — the first call flips an internal flag and every later call returns the zone the first call created — so a second `main()` that simply awaits it again is already correct, and `ZuraffaObservability.captureZone` exposes that zone for callers that want to reuse it without re-forking.

| Re-entry concern | Mechanism | Guidance |
| --- | --- | --- |
| Second `main()` in one process | `installGlobalErrorCapture` returns the zone armed by the first call | Await it again; do not fork manually |
| Need the armed zone explicitly | `ZuraffaObservability.captureZone` getter (`null` before arming) | Read it rather than re-deriving it |
| Test isolation between cases | `resetCaptureForTesting()` clears the flag and the zone | Test-only; production callers never need it |
| Binding already initialized | `ensureInitialized()` is idempotent | Keep it inside the zone on every entry path |

Sources: [facade.dart](lib/src/facade.dart#L26-L30), [facade.dart](lib/src/facade.dart#L103-L129)

The suite's own `setUp` is the ordering discipline in miniature: reset the registry and the capture state, then wire the export side, then register the log exporter, and only then arm the zone and run the throwing code inside it. Reordering those lines does not produce a compile error — it produces a test that passes for the wrong reason or fails without explaining why.

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L98-L163)

## Zone Nesting and Ambient Context During Boot

The boot produces a chain of nested zones, each with a narrower error handler, and dartastic's ambient span context lives in exactly the same mechanism. That coincidence is useful: activation inside the boot is inherited by everything the boot starts, while nothing leaks back out to the parent — the property the parity suite pins when it asserts that the ambient span is `null` in the parent zone after two concurrent traces complete.

```mermaid
flowchart LR
    R["root zone<br/>(main before the fork)"] --> C["captureZone<br/>handleUncaughtError → _captureUncaught"]
    C --> G["runGuarded zone<br/>onError → core captureUncaught"]
    G --> A["app zone(s)<br/>runApp mount + route zones"]
    A --> T["trace() fork<br/>Context.withSpan(span).run(...)"]
    T --> T2["nested async<br/>ambient span readable"]
```

Sources: [facade.dart](lib/src/facade.dart#L110-L118), [otel_tracer.dart](lib/src/otel_tracer.dart#L231-L257), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L94-L124)

For an escaped error, the innermost zone with a handler is the one that fires: an error escaping the `runApp` mount is handled by core's guarded zone, while an error escaping the capture zone but outside `runGuarded` is handled by the facade's funnel. Both converge on the same telemetry outcome — a SEVERE record plus, by default, an `UnknownFailure` report that becomes a `failure.*` span — which is why the nesting is a robustness property rather than a duplication problem.

Sources: [README.md](README.md#L86-L99), [facade.dart](lib/src/facade.dart#L131-L145)

## Before and After

| Aspect | Boot that only instruments | Boot that captures |
| --- | --- | --- |
| First statement in `main()` | `WidgetsFlutterBinding.ensureInitialized()` | `await installGlobalErrorCapture()` |
| Scope of `captureZone.run` | absent, or wraps `runApp` only | the entire boot, `runApp` included |
| Binding's recorded zone | root | capture zone |
| `runApp` mount zone | capture zone (or root) | capture zone |
| Debug console | `Zone mismatch.` per boot | clean |
| Telemetry at startup | spurious `failure.*` spans | only real failures |
| Uncaught error in a timer | lost | SEVERE log + `failure.*` span |

Sources: [README.md](README.md#L101-L125), [example/README.md](example/README.md#L40-L72)

## Troubleshooting

| Check | Expected | If it differs |
| --- | --- | --- |
| Is the fork the first statement in `main()`? | yes, above every binding touch | Move it up; audit implicit touches (`dotenv`, `Hive`) |
| Does `captureZone.run` wrap the whole boot? | yes | Widen the closure; do not call `runApp` outside it |
| Is `enableOtelReporting` awaited before traced work? | yes | Move export above hooks, use cases, and first spans |
| Debug console on launch | no zone assertion | Fix the binding/mount zone mismatch first |
| Collector at startup | no unexplained `failure.*` spans | The mismatch assert is polluting the funnel |
| Uncaught error in a timer callback | SEVERE log record + failure span | Boot is outside the zone, or `exportLogs` was false |

Sources: [README.md](README.md#L107-L125), [facade.dart](lib/src/facade.dart#L78-L101)

## Verifying the Wiring Locally

Verification is behavioral, not visual: run the app in debug and confirm the console carries no zone assertion, then trigger a deliberate escaped error (a `scheduleMicrotask` throw is enough) and confirm both outputs land — a SEVERE record in your log backend and a `failure.*` span in your trace backend. The pure-Dart suite proves the same two paths without a Flutter binding, which is the right place to keep the regression: arm the zone, run the throwing code inside it, and assert on the captured OTLP payload.

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L137-L163), [README.md](README.md#L160-L162)

For the repository-level gate that must stay green while you change boot code, see [Running the Real CI Gate Locally with local_ci.sh](9-running-the-real-ci-gate-locally-with-local_ci-sh); for the sibling core checkout those commands depend on, see [Sibling Core Checkout and Dependency Override Resolution](8-sibling-core-checkout-and-dependency-override-resolution).

## Where to Go Next

With the boot ordered correctly, the funnel is live: read [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture) for the arming surface, then [The Binding-Zone Ordering Invariant and the Zone Mismatch Failure](24-the-binding-zone-ordering-invariant-and-the-zone-mismatch-failure) for the full mechanism behind the equality this page enforces. To see why ambient reads survive the boot's nested zones, continue with [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation) and its proofs in [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs). If startup spans are missing entirely rather than duplicated, the export side is the place to look: [One-Call OTLP Export with enableOtelReporting](3-one-call-otlp-export-with-enableotelreporting) and [SDK Bootstrap, BatchSpanProcessor, and the OTLP HTTP Exporter](20-sdk-bootstrap-batchspanprocessor-and-the-otlp-http-exporter). Finally, if you register use-case tracing during boot, confirm its position against [Automatic Use-Case Spans with TelemetryHook Filtering](5-automatic-use-case-spans-with-telemetryhook-filtering).