import 'package:zuraffa_core/zuraffa_core.dart';

import '../seam/failure_report.dart';
import '../seam/failure_reporter_registry.dart';
import '../seam/incident_bundle_exporter.dart';
import '../seam/otel_log_exporter.dart';
import '../seam/telemetry_span.dart';
import '../v8/span_recorder.dart';

/// A capability port of the observability module.
///
/// Ports are the module's injectable contract: the module composes them, the
/// application supplies implementations. Every method takes the caller's
/// [ZfaContext] as its trailing named argument (the `ZFA006` context-last
/// convention) and answers a typed [Result] instead of throwing.
abstract interface class ObservabilityPort {
  /// Stable port identifier.
  String get id;
}

/// Reports failures to every configured backend.
abstract interface class FailureReportingPort implements ObservabilityPort {
  /// Enqueues [failure] for export.
  ///
  /// An [Err] means the report could not be accepted (a backend refused it);
  /// delivery itself stays batched and fire-and-forget behind the port.
  Future<Result<void, AppFailure>> reportFailure(
    AppFailure failure, {
    StackTrace? stackTrace,
    Map<String, String>? attributes,
    required ZfaContext context,
  });
}

/// Exports ended telemetry spans.
abstract interface class SpanExportPort implements ObservabilityPort {
  /// Exports one ended [span].
  Future<Result<void, AppFailure>> exportSpan(
    TelemetrySpan span, {
    required ZfaContext context,
  });
}

/// Owns the OTLP log pipeline's lifecycle.
abstract interface class LogExportPort implements ObservabilityPort {
  /// Starts listening to log records.
  Future<Result<void, AppFailure>> startLogExport({
    required ZfaContext context,
  });

  /// Flushes queued log records.
  Future<Result<void, AppFailure>> flushLogs({required ZfaContext context});

  /// Flushes and closes the pipeline.
  Future<Result<void, AppFailure>> stopLogExport({required ZfaContext context});
}

/// Uploads an exported incident bundle.
///
/// The bundle is the crash artifact of a `ZfaFlightRecorder`
/// (`zuraffa_core#351`): a port keeps delivery injectable, so an app can ship
/// it to a collector, an issue attachment, or its own backend.
abstract interface class IncidentBundleUploadPort implements ObservabilityPort {
  /// Uploads [bundle].
  ///
  /// An [Err] means the destination rejected it or could not be reached;
  /// the bundle itself is already frozen and safe to retry.
  Future<Result<void, AppFailure>> uploadIncidentBundle(
    ZfaIncidentBundle bundle, {
    required ZfaContext context,
  });
}

/// [FailureReportingPort] over the package's [FailureReporterRegistry].
final class RegistryFailureReportingPort implements FailureReportingPort {
  const RegistryFailureReportingPort(this.registry);

  /// The registry reports are routed through.
  final FailureReporterRegistry registry;

  @override
  String get id => 'failure-reporter-registry';

  @override
  Future<Result<void, AppFailure>> reportFailure(
    AppFailure failure, {
    StackTrace? stackTrace,
    Map<String, String>? attributes,
    required ZfaContext context,
  }) async {
    if (!registry.hasReporters) {
      return Result.err(
        AppFailure.unexpected(
          message: 'No failure reporter is registered',
          code: 'observability.no_reporter',
        ),
      );
    }
    registry.reportFailure(
      failure,
      stackTrace: stackTrace,
      attributes: attributes,
    );
    return const Ok<void, AppFailure>(null);
  }
}

/// [SpanExportPort] over a [TelemetrySpanExporter].
final class ExporterSpanExportPort implements SpanExportPort {
  const ExporterSpanExportPort(this.exporter);

  /// The sink ended spans are handed to.
  final TelemetrySpanExporter exporter;

  @override
  String get id => 'telemetry-span-exporter';

  @override
  Future<Result<void, AppFailure>> exportSpan(
    TelemetrySpan span, {
    required ZfaContext context,
  }) async {
    try {
      exporter.export(span);
      return const Ok<void, AppFailure>(null);
    } on Object catch (error, stackTrace) {
      return Result.err(AppFailure.from(error, stackTrace));
    }
  }
}

/// [LogExportPort] over an [OtelLogExporter].
final class OtelLogExportPort implements LogExportPort {
  OtelLogExportPort(this.exporter);

  /// The OTLP/HTTP log exporter this port drives.
  final OtelLogExporter exporter;

  @override
  String get id => 'otel-log-exporter';

  @override
  Future<Result<void, AppFailure>> startLogExport({
    required ZfaContext context,
  }) async {
    exporter.start();
    return const Ok<void, AppFailure>(null);
  }

  @override
  Future<Result<void, AppFailure>> flushLogs({
    required ZfaContext context,
  }) async {
    try {
      await exporter.flush();
      return const Ok<void, AppFailure>(null);
    } on Object catch (error, stackTrace) {
      return Result.err(AppFailure.from(error, stackTrace));
    }
  }

  @override
  Future<Result<void, AppFailure>> stopLogExport({
    required ZfaContext context,
  }) async {
    try {
      await exporter.dispose();
      return const Ok<void, AppFailure>(null);
    } on Object catch (error, stackTrace) {
      return Result.err(AppFailure.from(error, stackTrace));
    }
  }
}

/// [IncidentBundleUploadPort] over an [IncidentBundleExporter].
final class ExporterIncidentBundleUploadPort
    implements IncidentBundleUploadPort {
  const ExporterIncidentBundleUploadPort(this.exporter);

  /// The sink the bundle is handed to.
  final IncidentBundleExporter exporter;

  @override
  String get id => 'otlp-incident-bundle-exporter';

  @override
  Future<Result<void, AppFailure>> uploadIncidentBundle(
    ZfaIncidentBundle bundle, {
    required ZfaContext context,
  }) async {
    try {
      final accepted = await exporter.upload(bundle);
      if (!accepted) {
        return Result.err(
          AppFailure.network(
            message: 'The incident bundle was not accepted by its destination',
            code: 'observability.incident_upload_rejected',
          ),
        );
      }
      return const Ok<void, AppFailure>(null);
    } on Object catch (error, stackTrace) {
      return Result.err(AppFailure.from(error, stackTrace));
    }
  }
}

/// A [FailureReporter] that forwards every batch to a [FailureReportingPort].
///
/// The bridge that keeps the v8 composition typed: a reporter registered with
/// the registry still speaks `List<FailureReport>`, while the capability is
/// expressed as [FailureReportingPort].
final class PortFailureReporter extends FailureReporter {
  PortFailureReporter(this.port, this.context);

  /// The port every report is forwarded to.
  final FailureReportingPort port;

  /// The context the report is made under.
  final ZfaContext context;

  @override
  String get id => 'port:${port.id}';

  @override
  Future<void> reportBatch(List<FailureReport> reports) async {
    for (final report in reports) {
      final result = await port.reportFailure(
        report.failure,
        stackTrace: report.stackTrace,
        attributes: report.attributes,
        context: context,
      );
      if (result case Err(:final failure)) {
        // Throwing signals a retryable delivery failure to the queue.
        throw failure;
      }
    }
  }
}
