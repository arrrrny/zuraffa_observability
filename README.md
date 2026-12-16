<!-- ZURAFFA-LAUNCH-PROMO (valid until Dec 1, 2026) -->
## 🦒 [Zuraffa Browser](https://zuraffa.com) — now live

<div align="center">
  <a href="https://zuraffa.com"><img src="https://zuraffa.com/img/zuraffa-browser-home.jpg" alt="Zuraffa Browser — 10 Browsers. One window." width="800"></a>
</div>

**[Zuraffa Browser](https://zuraffa.com)** — the multi-tasking browser for AI agents & humans — is live on the [Mac App Store](https://apps.apple.com/app/id6811352058).

🎁 **Launch offer: 6 months free with code `ZURAFFA`** — no credit card, no subscription, no payment. Redeem in-app until **Dec 1, 2026**.

---

# zuraffa_observability

OpenTelemetry capability for [Zuraffa](https://pub.dev/packages/zuraffa) —
the otel-backed tracer, failure reporter, telemetry hook, and simulation
span capture.

This is an **optional companion package**: it carries the heavyweight
[`dartastic_opentelemetry`](https://pub.dev/packages/dartastic_opentelemetry)
dependency stack so that core-only consumers stay lean
(issue [#1661](https://github.com/arrrrny/zuraffa/issues/1661)). In zuraffa
≤6.x these APIs lived in `package:zuraffa` itself — see the
[core CHANGELOG](https://github.com/arrrrny/zuraffa/blob/master/CHANGELOG.md)
for the full migration map.

Core keeps the light, vendor-free `TraceObserver` seam; call
`ZuraffaObservability.init` to wire the otel-backed observer into it.

## Sealed facade

The OTel value types a consumer needs — the span handle (`APISpan`), the
attribute types (`Attribute` / `Attributes`), the ambient context (`Context`,
`SpanContext`) and the status/span-kind enums — are re-exported from
`package:zuraffa_observability/zuraffa_observability.dart`. **Import this
package, never an OTel package**: reaching past the facade is what made the
`opentelemetry` → `dartastic_opentelemetry` swap (issue
[#4](https://github.com/arrrrny/zuraffa_observability/issues/4)) more
expensive than it needed to be.

## Features

- `ZuraffaObservability` facade — `init()` wires the otel-backed
  `TraceObserver`; `enableOtelReporting(...)` configures export;
  `installGlobalErrorCapture(...)` arms the pure-Dart uncaught-error funnel
  and, when a `FlightRecorderUploader` is injected, uploads the flight
  recorder's crash bundle for every uncaught error
- `OtelTracer` — OpenTelemetry tracer wrapper
- `OtelFailureReporter` — reports use-case failures to otel
- `ScraperTelemetry` (v8) — causal `TelemetrySpan`s + exactly-once
  `ZfaCostLedger` cost for the scraper's onion stages (intent, transport,
  parser, cache, artifact, UI-patch), with strict redaction and a stable
  failure taxonomy
- `InMemoryTelemetrySpanExporter` — in-memory mock exporter for tests
- `OtlpTelemetryExporter` — OTLP/HTTP JSON export of spans (`/v1/traces`)
  and per-operation duration metrics (`/v1/metrics`)
- `OtlpIncidentBundleExporter` + `FlightRecorderUploader` (v8) — upload a
  `ZfaFlightRecorder` crash bundle (the canonical `.zfa.trace.json`) as one
  OTLP log record (`/v1/logs`), carrying the schema, app version, record
  counts and terminal failure as attributes
- `ZikZakTelemetryFixture` — a real ZikZak-shaped telemetry fixture

## Install

```bash
dart pub add zuraffa_observability
```

Requires `zuraffa_core: ^8.0.0-dev.40`.

## Usage

Enable the capability in your Zuraffa project:

```bash
zfa plugin enable observability
```

Then import the surface you need:

```dart
import 'package:zuraffa_observability/zuraffa_observability.dart';
```

## Complete capture wiring for a Flutter app

This package is **pure Dart** (no Flutter dependency in `pubspec.yaml`, by
design) — it owns the **export** side (OTLP traces + logs) and the **pure-Dart
capture** half (zone/isolate uncaught errors). The Flutter widget-binding
handlers live in a sibling package, and the whole app boots through core's
guarded runner. Assemble all four pieces at startup:

1. **Export side** — this package:
   [`ZuraffaObservability.init()`] +
   `ZuraffaObservability.enableOtelReporting(...)` wire the otel-backed
   `TraceObserver`, the `OtelFailureReporter`, and (with `exportLogs: true`)
   the `OtelLogExporter` that ships `WARNING`+ records to OTLP `/v1/logs`.
2. **Pure-Dart capture** — this package:
   [`ZuraffaObservability.installGlobalErrorCapture()`] forks the current zone
   with an uncaught-error handler, so an error that escapes every
   `try`/`catch` is logged at `SEVERE` (→ `OtelLogExporter`) and, with
   `reportUncaughtAsSpan: true`, reported as a `failure.*` span via
   `FailureReporterRegistry`. Run the app inside the returned zone (or boot
   through step 4, which does this for you).
3. **Flutter capture** — [`arrrrny/zuraffa_flutter`](https://github.com/arrrrny/zuraffa_flutter):
   `ZuraffaFlutterErrorCapture.install()` wires `FlutterError.onError` and
   `PlatformDispatcher.instance.onError` into the same funnel (these cannot
   live here — no Flutter dependency).
4. **Guarded boot** — [`arrrrny/zuraffa`](https://github.com/arrrrny/zuraffa):
   boot the app through `Zuraffa.runGuarded(...)` so the root zone is guarded
   and every uncaught error reaches the capture path armed in step 2.

### Binding-zone ordering rule — initialize the Flutter binding *inside* the guarded boot zone

The order of steps 2 and 4 is load-bearing, and so is where the Flutter binding
is first touched. **The Flutter binding must be initialized inside the zone
`runApp` runs in.** Concretely:

1. Fork the capture zone **before the first binding touch** — call
   `installGlobalErrorCapture()` at the very top of `main()`, ahead of any
   `ensureInitialized()` (explicit, or implicit through packages such as
   `dotenv.load()` / `Hive.initFlutter()`, both of which initialize the binding
   internally).
2. Run the **entire boot** — not only `runApp` — inside the returned zone:
   every binding touch the boot makes must execute in the zone the mount runs
   in (`captureZone.run(() async { ...boot steps...; runApp(app); })`).
3. Re-entry paths (a second `main()` call in integration tests) must enter the
   same armed zone around their `runApp`, with the (idempotent)
   `ensureInitialized()` inside it.

**Why:** `WidgetsFlutterBinding.ensureInitialized()` records `Zone.current`
(`BindingBase._debugBindingZone`), and Flutter's `runApp` (via `_runWidget`)
asserts `debugCheckZone('runApp')` against it on every call. A consumer that
already called `ensureInitialized()` earlier in `main()` ends up with the
binding in the root zone and `runApp` in the capture zone → `Zone mismatch.`
per boot (debug-only assert; routed to telemetry as a `failure.*` span, which
also pollutes the funnel's output — the failure zik_zak#1031 hit).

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

Because the capture funnels uncaught errors through `Logger`, they flow to
SigNoz logs automatically through the already-registered `OtelLogExporter` —
no new export path.

## Development

This repository is a standalone split from the core `zuraffa` monorepo
(issue [#1690](https://github.com/arrrrny/zuraffa/issues/1690) §4) with full
git history preserved. Its `pubspec.yaml` declares a hosted
`zuraffa_core: ^8.0.0-dev.40` constraint (the v8 line); the package builds
against the published `zuraffa_core` with no local `dependency_overrides`.

See [PUBLISH.md](PUBLISH.md) before releasing.

## Links

- [Repository](https://github.com/arrrrny/zuraffa_observability)
- [Issue tracker](https://github.com/arrrrny/zuraffa_observability/issues)
- [Zuraffa core](https://github.com/arrrrny/zuraffa) ·
  [zuraffa on pub.dev](https://pub.dev/packages/zuraffa)
