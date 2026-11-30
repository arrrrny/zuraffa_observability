`installGlobalErrorCapture()` does one small thing — it forks `Zone.current` and hands you back the guarded zone — but that single fork silently relocates the ambient `Zone.current` for your entire boot. In a Flutter app this collides with a second, independent rule that Flutter enforces at mount time: the binding remembers the zone it was born in, and `runApp` refuses to run in any other. This page dissects the **binding-zone ordering invariant** that reconciles the two, the precise `Zone mismatch.` failure that appears when the invariant is broken, and why the failure is not a crash but a steady stream of telemetry noise. It is the deep-dive companion to the operational checklist in [Boot Ordering for a Flutter App Inside the Capture Zone](7-boot-ordering-for-a-flutter-app-inside-the-capture-zone) and the mechanism study in [Forking the Zone: How Escaped Errors Reach Both Logs and Spans](23-forking-the-zone-how-escaped-errors-reach-both-logs-and-spans).

## The Two Zones That Must Agree

The invariant is fundamentally an **equality between two zone identities** that are established at two different moments in `main()`. The first identity is recorded by Flutter when the binding is initialized; the second is the zone in which `runApp` actually mounts the widget tree. `installGlobalErrorCapture()` sits between them and changes what the second identity is, which is why it is load-bearing rather than incidental.

```mermaid
flowchart TD
    A["main() starts<br/>Zone.current = ROOT"] --> B["installGlobalErrorCapture()<br/>Zone.current.fork() → CAPTURE"]
    B --> C["captureZone.run(async { ... })<br/>Zone.current = CAPTURE inside the closure"]
    C --> D{"First binding touch<br/>(ensureInitialized / dotenv / Hive)"}
    D -->|inside CAPTURE| E["BindingBase._debugBindingZone = CAPTURE"]
    D -->|before the fork, in ROOT| F["BindingBase._debugBindingZone = ROOT"]
    E --> G["runApp() → debugCheckZone('runApp')<br/>current zone == CAPTURE?"]
    F --> G
    G -->|binding zone == mount zone| H["OK — clean boot"]
    G -->|binding zone != mount zone| I["'Zone mismatch.'<br/>debug-only assert, per boot"]
```

The diagram makes the structural point explicit: the binding's recorded zone (`BindingBase._debugBindingZone`) and the mount zone are captured at different points, and the fork is the only operation that can move the mount zone away from the root the binding would otherwise have recorded. The invariant is satisfied precisely when both arrows land on the same zone identity.

Sources: [facade.dart](lib/src/facade.dart#L104-L119), [README.md](README.md#L101-L125)

## The Mechanism: What the Binding Records and What `runApp` Asserts

Flutter's `WidgetsFlutterBinding.ensureInitialized()` records `Zone.current` into the private field `BindingBase._debugBindingZone` the first time the binding is created. On every mount, `runApp` (through its internal `_runWidget` path) calls `debugCheckZone('runApp')`, which asserts that the zone currently executing is identical to the recorded binding zone. The check is a **debug-only assertion** — it does not throw in release builds — but in debug it fires on every single boot where the two identities diverge. This is the entire contract: one recorded zone, one asserted zone, and a requirement that they be the same object.

| Element | When it is set | What it holds | Consequence if it diverges |
| --- | --- | --- | --- |
| `BindingBase._debugBindingZone` | First `ensureInitialized()` (explicit or implicit) | The `Zone.current` at binding creation | Becomes the reference the mount is checked against |
| `debugCheckZone('runApp')` | Every `runApp` / `_runWidget` call | Compares current zone to the recorded zone | Emits `Zone mismatch.` per boot (debug) |
| Build mode | Compile time | `assert` semantics | Release builds skip the check entirely |

Because the assertion is an `assert`, the failure is invisible in production and only surfaces during development — which is exactly why it is easy to ship and hard to notice until the debug console fills up. The rest of this page is about the one scenario that produces the divergence and the discipline that prevents it.

Sources: [README.md](README.md#L119-L125), [example/README.md](example/README.md#L65-L72)

## Why `installGlobalErrorCapture` Makes This Load-Bearing

The reason this package is implicated at all is that its capture primitive is a **zone fork of the current zone**. `installGlobalErrorCapture` executes `Zone.current.fork(...)` with a `ZoneSpecification` whose only override is `handleUncaughtError`, stores the derived zone in `_captureZone`, and returns it. To actually capture escaped errors, the caller must run the boot *inside* that returned zone — `captureZone.run(() async { ... })`. The moment the boot runs inside the closure, `Zone.current` is the capture zone, not the root zone `main()` started in.

```mermaid
flowchart LR
    subgraph ROOT["ROOT zone (before the fork)"]
        A["main() entry"]
    end
    subgraph CAP["CAPTURE zone (captureZone.run)"]
        B["init / enableOtelReporting"]
        C["ensureInitialized() → binding records CAP"]
        D["runGuarded → runApp mounts in CAP"]
    end
    A -->|fork| B
    B --> C --> D
    style CAP fill:#e8f5e9
```

The hazard is asymmetric: if *any* binding touch happens **before** the fork — an explicit `ensureInitialized()` at the top of `main()`, or an implicit one inside a package such as `dotenv.load()` or `Hive.initFlutter()` — the binding is created in the root zone and records root. Then `runApp`, executing inside the capture zone, mounts in a different zone and the assertion fires. The fork does not merely *permit* the mismatch; by relocating `Zone.current` it is the direct cause of it whenever the ordering is wrong.

Sources: [facade.dart](lib/src/facade.dart#L78-L119), [README.md](README.md#L107-L114)

## The Zone Mismatch Failure

The observable symptom is a `Zone mismatch.` line printed on **every** boot in debug builds. It is not fatal — the isolate keeps running — but in a fully wired observability app it is worse than cosmetic: the assertion is routed through the Flutter error handlers (`FlutterError.onError` / `PlatformDispatcher.instance.onError`) into the same uncaught-error funnel, so each occurrence is also reported as a `failure.*` span. The failure therefore **pollutes the very telemetry pipeline it is meant to feed**, generating a spurious failure span per launch that has nothing to do with a real application fault. This is the concrete failure behind zik_zak#1031 referenced throughout the wiring docs.

| Property | Value |
| --- | --- |
| Trigger | Binding initialized in a different zone than `runApp` mounts in |
| Build visibility | Debug-only (`assert`); silent in release |
| Frequency | Once per boot / mount |
| Side effect | Routed as a `failure.*` span into the capture funnel |
| Root cause | A binding touch (explicit or implicit) executed before the capture fork |

The failure is thus a **false positive generator**: it looks like an application error in your traces but is really a boot-ordering defect. Distinguishing it from a genuine escaped error is the practical reason the ordering rule exists at all.

Sources: [README.md](README.md#L119-L125), [example/README.md](example/README.md#L65-L72)

## The Ordering Invariant

The invariant that keeps the two zone identities equal is a three-part discipline, and each part closes a specific gap through which the binding can end up in the wrong zone. The single sentence form is: **the Flutter binding must be initialized inside the zone `runApp` runs in.** The three rules below are how that sentence is enforced in practice.

| Rule | Requirement | Why it matters |
| --- | --- | --- |
| Fork first | Call `installGlobalErrorCapture()` at the very top of `main()`, ahead of any binding touch | The fork must precede the binding's creation so the binding records the capture zone |
| Wrap the whole boot | Run the *entire* boot inside `captureZone.run(...)`, not only `runApp` | A binding touch during configuration is as fatal as one in `main` itself |
| Re-enter the same zone | A second `main()` (integration tests) must enter the already-armed zone | The fork is idempotent, so re-entry must reuse it rather than re-fork |

The subtlety in rule one is that "binding touch" is broader than an explicit `ensureInitialized()` call. Packages such as `dotenv` and `Hive` initialize the binding internally, so a call that looks unrelated to Flutter can still record the binding zone prematurely. The fork must therefore be the *first* statement in `main()`, before any package initialization that might reach the binding.

Sources: [README.md](README.md#L101-L117), [facade.dart](lib/src/facade.dart#L104-L119)

## Correct Versus Incorrect Boot

The difference between a clean boot and a polluted one is small in code but absolute in effect. The correct form places the fork as the only statement outside the capture closure and keeps `ensureInitialized()` — which is idempotent — inside it. The incorrect form inverts the two, initializing the binding in the root zone before the fork exists.

| Aspect | Correct | Incorrect |
| --- | --- | --- |
| First statement in `main()` | `await installGlobalErrorCapture()` | `WidgetsFlutterBinding.ensureInitialized()` |
| Scope of `captureZone.run` | The entire boot, `runApp` included | Absent, or wraps `runApp` only |
| Binding's recorded zone | Capture zone | Root zone |
| `runApp` mount zone | Capture zone | Capture zone |
| Debug console | Clean | `Zone mismatch.` per boot |
| Telemetry | Real errors only | Spurious `failure.*` span per launch |

```dart
// CORRECT — fork is the only statement outside the capture closure.
Future<void> main() async {
  final captureZone =
      await ZuraffaObservability.installGlobalErrorCapture();
  await captureZone.run(() async {
    ZuraffaObservability.init();
    await ZuraffaObservability.enableOtelReporting(/* ... */);
    WidgetsFlutterBinding.ensureInitialized(); // idempotent; inside the zone
    await Zuraffa.runGuarded(() async {
      runApp(const MyApp());
    });
  });
}
```

Note that `runGuarded` sits *inside* the capture zone rather than wrapping it: the outer fork is what guarantees the binding and the mount agree, while `runGuarded` layers core's own uncaught-error handling on top. Inverting their nesting would reintroduce the mismatch the outer fork exists to prevent.

Sources: [README.md](README.md#L127-L158), [example/README.md](example/README.md#L46-L63)

## Idempotency and the Re-entry Path

The fork is a process-wide, one-shot operation. `installGlobalErrorCapture` guards itself with an `_installed` boolean: the first call forks the zone and stashes it in `_captureZone`, and every subsequent call short-circuits and returns that same zone. This idempotency is what makes the re-entry rule safe — a second `main()` in a Flutter integration test simply awaits the call again and re-enters the identical armed zone rather than nesting a redundant fork. The `captureZone` getter exposes the armed zone for callers that need to reuse it explicitly, and `resetCaptureForTesting` clears both fields so a test can arm a fresh zone.

| Member | Role |
| --- | --- |
| `_installed` | One-shot guard; flips on the first call |
| `_captureZone` | The armed zone, returned to and reused by callers |
| `captureZone` (getter) | Read access to the armed zone, or `null` before arming |
| `resetCaptureForTesting` | Test-only reset so a fresh zone is armed next call |

Because the second `main()` reuses the same zone, its (idempotent) `ensureInitialized()` also records that same zone, so the binding and mount stay in agreement across re-entries without any additional coordination.

Sources: [facade.dart](lib/src/facade.dart#L26-L30), [facade.dart](lib/src/facade.dart#L103-L129)

## Distinguishing the Capture Zone from the Ambient-Context Zone

A frequent source of confusion is that the word "zone" names two unrelated mechanisms in this stack. The **capture zone** is the fork `installGlobalErrorCapture` creates to guard against escaped *errors*; the **ambient-context zone** is the fork dartastic creates to carry an active *span* across `await` boundaries. Both are `Zone.fork` operations, but they are orthogonal: one propagates error handling, the other propagates span context, and neither depends on the other.

| Dimension | Capture zone | Ambient-context zone |
| --- | --- | --- |
| Created by | `installGlobalErrorCapture` (`Zone.current.fork`) | dartastic `Context#run` / `withSpan` |
| Carries | `handleUncaughtError` override | The active `Context`/`Span` as a zone value |
| Purpose | Route escaped errors to logs + spans | Ambient span reads with no explicit passing |
| Ordering constraint | Must precede the first binding touch | None relative to the binding |
| Test proof | `global_error_capture_test.dart` | `zone_context_parity_test.dart` |

The ordering invariant on this page applies **only** to the capture zone. The ambient-context zone can be forked freely at any point during a trace without affecting the binding, which is why the parity tests can nest traces arbitrarily deep without any boot-ordering concern.

Sources: [facade.dart](lib/src/facade.dart#L110-L116), [otel_tracer.dart](lib/src/otel_tracer.dart#L127-L151)

## How the Invariant Is Verified

The proof surface for this page is split across two test suites, and it is worth being precise about what each one does and does not cover. The **capture fork itself** is proven end to end in `global_error_capture_test.dart`: it arms the real zone via `installGlobalErrorCapture()`, then throws from inside it with `zone.run(() => scheduleMicrotask(() => throw error))`, using a microtask so the throw is genuinely uncaught and must travel the zone tree to reach the handler. That confirms the fork captures — the precondition the ordering rule protects.

The **ambient-context survival** across the boot's nested zones is proven separately in `zone_context_parity_test.dart`, which reads the active span ambiently inside two nested async hops and asserts the span is still visible with no explicit passing. This matters for the boot because the correct wiring nests a capture zone, a `runGuarded` zone, and per-trace zones; the parity test is the evidence that ambient reads survive that nesting.

| Guarantee | Test | Technique |
| --- | --- | --- |
| The fork captures escaped errors | `global_error_capture_test.dart` | `zone.run` + `scheduleMicrotask` throw, assert SEVERE OTLP record |
| Ambient span survives nested async zones | `zone_context_parity_test.dart` | Read `Context.current.span` after two async hops |
| Concurrent traces do not bleed | `zone_context_parity_test.dart` | Two missions, distinct span ids, parent zone reads null |
| Binding/mount zone equality | Not covered here | Flutter-internal `assert`; enforced by the boot ordering, not this package |

The last row is the honest boundary: the `Zone mismatch.` assertion lives inside Flutter's binding, and this package is pure Dart with no Flutter dependency, so the equality itself is not asserted by a test in this repository. It is enforced structurally by the boot ordering and observable only in a Flutter debug run — which is exactly why the ordering discipline, rather than a test, is the guarantee this page exists to document.

Sources: [global_error_capture_test.dart](test/global_error_capture_test.dart#L137-L163), [zone_context_parity_test.dart](test/zone_context_parity_test.dart#L68-L124)

## Next Steps

Having understood *why* the fork must precede the first binding touch, return to the operational checklist that turns this invariant into a step-by-step boot in [Boot Ordering for a Flutter App Inside the Capture Zone](7-boot-ordering-for-a-flutter-app-inside-the-capture-zone). To see the fork mechanics that make the capture zone the ancestor of everything you want covered, read [Forking the Zone: How Escaped Errors Reach Both Logs and Spans](23-forking-the-zone-how-escaped-errors-reach-both-logs-and-spans). To confirm the ambient span context that the boot's nested zones must preserve, continue with [Zone-Scoped Ambient Context and Concurrent Trace Isolation](17-zone-scoped-ambient-context-and-concurrent-trace-isolation) and its proofs in [Zone-Context Parity Guarantees and Their Test Proofs](27-zone-context-parity-guarantees-and-their-test-proofs). Finally, for the arming surface itself — the `reportUncaughtAsSpan` flag and the idempotency contract — revisit [Capturing Uncaught Errors with installGlobalErrorCapture](6-capturing-uncaught-errors-with-installglobalerrorcapture).