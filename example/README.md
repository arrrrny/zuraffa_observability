# zuraffa_observability Example

Pub.dev-compliant, offline, self-verifying runnable example for
`zuraffa_observability`. It exercises all **57** package symbols plus all **17**
sealed `dartastic_opentelemetry` facade re-exports without importing
`dartastic_opentelemetry` directly.

## Run

```bash
cd example
dart pub get
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
dart run
```

All telemetry exports run against in-memory exporters and an ephemeral loopback
`HttpServer.bind(InternetAddress.loopbackIPv4, 0)`. No external collector or
credentials are required.

## Feature × Public Surface × Assertion Matrix

| ID | Feature Area | Public Surface | Core Assertions | Status |
| -- | ------------ | -------------- | --------------- | ------ |
| REQ-01 | Facade, Module & Sealed OTel Re-exports | `ZuraffaObservability`, `ObservabilityModule`, `classifyObservabilityFailure`, `ObservabilityPort` + 17 OTel re-exports | No direct `dartastic_opentelemetry` dep; all 17 OTel types resolve via facade; idempotent `init`/`installGlobalErrorCapture`/`ObservabilityModule` lifecycle | PASS |
| REQ-02 | Tracer, Adapter, Reporter & Capture | `OtelAdapter`, `OtelFailureReporter`, `OtelTracer`, `otelTracerProvider`, `initializeOtelForCapture`, `SimulationSpanCapture`, `SpanSnapshot`, `TelemetrySpan`, `TraceObserver`, `NoOpTraceObserver` | Nested spans, attributes, error status, `SimulationSpanCapture` reset, `NoOpTraceObserver` safety, active-span-less reporter call | PASS |
| REQ-03 | Port Seams & Concrete Adapters | `FailureReportingPort`, `SpanExportPort`, `LogExportPort`, `IncidentBundleUploadPort`, `RegistryFailureReportingPort`, `ExporterSpanExportPort`, `OtelLogExportPort`, `ExporterIncidentBundleUploadPort`, `PortFailureReporter` | All concrete adapters return typed `Result` values; HTTP 500 maps to `Err` | PASS |
| REQ-04 | Failure Queue, Store, Registry & Retry | `FailureReport`, `FailureReporter`, `FailureReportQueue`, `FailureReportStore`, `FailureReporterRegistry`, `ReportRetryPolicy`, `ExponentialBackoffRetryPolicy`, `FixedIntervalRetryPolicy`, `NoRetryPolicy` | All 3 retry policies, reporter isolation, empty flush, file store persistence | PASS |
| REQ-05 | OTLP HTTP Exporters & Flight Recorder | `OtelLogExporter`, `ZuraffaLogLevel`, `OtlpTelemetryExporter`, `OtlpIncidentBundleExporter`, `IncidentBundleExporter`, `FlightRecorderUploader` | Empty flush skips POST; `/v1/traces`, `/v1/metrics`, `/v1/logs` payloads validated; HTTP 500 returns `Err` | PASS |
| REQ-06 | v8 Scraper Telemetry & Cost | `ZfaCostSnapshot`, `ScraperFailureKind`, `ScraperFailure`, `ScraperTelemetry`, `TelemetrySpanExporter`, `InMemoryTelemetrySpanExporter`, `SellerChannel`, `PageType`, `CacheResult`, `Freshness`, `RetryAttempt` | Causal onion spans, retry + exactly-once cost accounting, full failure taxonomy | PASS |
| REQ-07 | Middleware & Redaction Policy | `OtelTelemetryMiddleware`, `RedactionTrustPolicy`, `TelemetryRedaction` | Middleware traces `Ok`/`Err` without altering return values; secrets redacted under strict & standard policies | PASS |
| REQ-08 | ZikZak Telemetry Fixture | `ZikZakPrice`, `ZikZakCacheEntry`, `ZikZakTelemetryStep`, `ZikZakTelemetryFixture`, `runZikZakPriceHydration` | Built-in & custom fixture replay; expired cache triggers hydrate + patch commit receipt | PASS |

## Known Gaps & Workarounds

None.

## Flutter Binding-Zone Ordering Note

In Flutter apps, fork the guarded capture zone **before** calling
`WidgetsFlutterBinding.ensureInitialized()`, then run initialization and
`runApp` inside that zone:

```dart
final obs = ZuraffaObservability();
final captureZone = await obs.installGlobalErrorCapture(
  reportUncaughtAsSpan: true,
);
await captureZone.run(() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
});
```
