import 'dart:async';

import 'package:logging/logging.dart';
import 'package:zuraffa_core/zuraffa_core.dart';

import 'otel_failure_reporter.dart';
import 'seam/failure_report.dart';
import 'seam/failure_reporter_registry.dart';
import 'seam/flight_recorder_uploader.dart';
import 'seam/log_level.dart';
import 'seam/otel_log_exporter.dart';
import 'seam/retry_policy.dart';
import 'seam/trace_observer.dart';

/// Facade for the observability capability.
///
/// The core `Zuraffa.enableOtelReporting(...)` convenience moved here
/// (spec 1653-trim-heavy-deps, issue #1661). In v8 the facade is a plain
/// object composed by `ObservabilityModule` or by the app: the failure
/// registry, the trace observer and the log exporter are injected through the
/// constructor instead of reaching into a global service locator.
class ZuraffaObservability {
  /// Creates a facade over [failureRegistry] and [traceObserver].
  ///
  /// [failureRegistry] defaults to the process-wide registry so ambient hooks
  /// keep working; tests and the module inject their own. [crashBundleUploader]
  /// arms crash-bundle upload: an uncaught error exports the flight recorder's
  /// ring and uploads it through the uploader's port.
  ZuraffaObservability({
    FailureReporterRegistry? failureRegistry,
    TraceObserver? traceObserver,
    OtelLogExporter? logExporter,
    FlightRecorderUploader? crashBundleUploader,
  }) : failureRegistry = failureRegistry ?? FailureReporterRegistry.instance,
       _traceObserver = traceObserver ?? const NoOpTraceObserver(),
       _logExporter = logExporter,
       _crashBundleUploader = crashBundleUploader;

  /// The registry every failure report is routed through.
  final FailureReporterRegistry failureRegistry;

  final TraceObserver _traceObserver;
  OtelLogExporter? _logExporter;
  final FlightRecorderUploader? _crashBundleUploader;

  /// The logger uncaught errors are funnelled through.
  ///
  /// A SEVERE record on this logger is picked up by the already-registered
  /// [OtelLogExporter] (which listens on `Logger.root.onRecord` for
  /// `remoteLogLevel` and above) and batched to OTLP `/v1/logs` with
  /// `exception.type` / `exception.message` / `exception.stacktrace`
  /// attributes.
  static final Logger _captureLogger = Logger('ZuraffaErrorCapture');

  bool _installed = false;
  Zone? _captureZone;

  /// Wires the otel-backed [TraceObserver] so hooks and use cases surface
  /// real trace/span ids.
  TraceObserver init() {
    TraceObserver.instance = _traceObserver;
    return _traceObserver;
  }

  /// One-call OpenTelemetry failure reporting (the former
  /// `Zuraffa.enableOtelReporting`).
  Future<void> enableOtelReporting({
    required Uri collectorEndpoint,
    required String serviceName,
    String? apiKey,
    ReportRetryPolicy? retryPolicy,
    int? maxQueueSize,
    Duration? flushInterval,
    bool persistFailures = false,
    bool exportLogs = false,
    ZuraffaLogLevel remoteLogLevel = ZuraffaLogLevel.warning,
  }) async {
    await addFailureReporter(
      OtelFailureReporter(
        collectorEndpoint: collectorEndpoint,
        serviceName: serviceName,
        apiKey: apiKey,
      ),
      retryPolicy: retryPolicy,
      maxQueueSize: maxQueueSize,
      flushInterval: flushInterval,
      persistFailures: persistFailures,
    );

    if (exportLogs) {
      await registerOtelLogExporter(
        OtelLogExporter(
          collectorBaseEndpoint: collectorEndpoint,
          serviceName: serviceName,
          apiKey: apiKey,
          remoteLogLevel: remoteLogLevel,
        ),
      );
    }
  }

  /// Configures the queue and registers [reporter] with it.
  Future<void> addFailureReporter(
    FailureReporter reporter, {
    ReportRetryPolicy? retryPolicy,
    int? maxQueueSize,
    Duration? flushInterval,
    bool? persistFailures,
  }) async {
    failureRegistry.configure(
      retryPolicy: retryPolicy,
      maxQueueSize: maxQueueSize,
      flushInterval: flushInterval,
      persistFailures: persistFailures,
    );
    await failureRegistry.register(reporter);
  }

  /// Registers [exporter] as the log pipeline and starts it.
  ///
  /// The previous exporter is disposed (and the dispose awaited) first, so
  /// two exporters never listen on `Logger.root` at the same time and an
  /// error from the old dispose is not left unhandled.
  Future<void> registerOtelLogExporter(OtelLogExporter exporter) async {
    await _logExporter?.dispose();
    _logExporter = exporter..start();
  }

  /// Flushes every pending failure report.
  Future<void> flushFailureReports() => failureRegistry.flush();

  /// Disposes the log exporter and every registered failure reporter.
  Future<void> disposeFailureReporters() async {
    await _logExporter?.dispose();
    _logExporter = null;
    await failureRegistry.dispose();
  }

  /// Pure-Dart half of global error capture.
  ///
  /// Call after [init] + [enableOtelReporting]. Forks the **current** zone
  /// with an uncaught-error handler, so an error that escapes every
  /// `try`/`catch` in the guarded zone still reaches telemetry: it is logged
  /// at SEVERE through `ZuraffaErrorCapture` (→ [OtelLogExporter]), and when
  /// [reportUncaughtAsSpan] is true it is also reported as an [AppFailure]
  /// through [failureRegistry] (→ `failure.*` span via [OtelFailureReporter]).
  ///
  /// Idempotent: a second call returns the zone armed by the first.
  Future<Zone> installGlobalErrorCapture({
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

  /// The zone armed by [installGlobalErrorCapture], or `null` before it ran.
  Zone? get captureZone => _captureZone;

  /// Resets the capture state so [installGlobalErrorCapture] arms a fresh
  /// zone. Test-only: production callers never need this.
  void resetCaptureForTesting() {
    _installed = false;
    _captureZone = null;
  }

  /// The funnel every uncaught error lands in: log SEVERE (→ log exporter),
  /// optionally report a failure span, and upload the flight recorder's crash
  /// bundle when one is armed.
  void _captureUncaught(
    Object error,
    StackTrace stackTrace,
    bool reportUncaughtAsSpan,
  ) {
    _captureLogger.severe('Uncaught error', error, stackTrace);

    final failure = AppFailure.from(error, stackTrace);
    if (reportUncaughtAsSpan) {
      failureRegistry.reportFailure(failure, stackTrace: stackTrace);
    }

    final uploader = _crashBundleUploader;
    if (uploader != null) {
      unawaited(_uploadCrashBundle(uploader, failure));
    }
  }

  /// Exports and uploads the crash bundle, swallowing every error.
  ///
  /// This runs inside the uncaught-error handler: a failure here must never
  /// escape as a second uncaught error, so both a typed [Err] and a thrown
  /// error end as one warning record.
  Future<void> _uploadCrashBundle(
    FlightRecorderUploader uploader,
    AppFailure failure,
  ) async {
    try {
      final result = await uploader.uploadIncident(
        failure: failure,
        context: ZfaContext.root(),
      );
      if (result case Err(:final failure)) {
        _captureLogger.warning(
          'Crash-bundle upload failed: ${failure.message}',
        );
      }
    } on Object catch (error) {
      _captureLogger.warning('Crash-bundle upload failed', error);
    }
  }
}
