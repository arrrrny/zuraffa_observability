import 'package:zuraffa_core/zuraffa_core.dart';

/// A single failure report with context.
///
/// Created when an [AppFailure] is captured and enqueued for reporting.
/// Contains the failure, timestamp, stack trace, and optional attributes for
/// enriching the report (e.g. operation name, user id).
class FailureReport {
  /// The failure that occurred.
  final AppFailure failure;

  /// When the failure occurred.
  final DateTime timestamp;

  /// Stack trace from where the failure originated.
  final StackTrace? stackTrace;

  /// Optional attributes to enrich the report.
  final Map<String, String>? attributes;

  const FailureReport({
    required this.failure,
    required this.timestamp,
    this.stackTrace,
    this.attributes,
  });

  @override
  String toString() =>
      'FailureReport(${failure.runtimeType}: ${failure.message}, '
      'at: $timestamp)';
}

/// Abstract contract for reporting failures to external systems.
///
/// Implement this to send failures to any backend: OpenTelemetry, Sentry, a
/// custom HTTP endpoint. [OtelFailureReporter] is the opinionated default.
abstract class FailureReporter {
  /// Unique identifier for this reporter.
  String get id;

  /// Whether this reporter should handle the given failure.
  ///
  /// Override to filter by failure type, severity, etc. By default, reports
  /// all failures except [CancelledFailure].
  bool shouldReport(AppFailure failure) => failure is! CancelledFailure;

  /// Report a batch of failures to an external system.
  ///
  /// **Throwing an exception signals a retryable failure** — the batch is
  /// retried according to the configured [ReportRetryPolicy].
  Future<void> reportBatch(List<FailureReport> reports);

  /// Called once when the reporter is registered.
  Future<void> initialize() async {}

  /// Called on shutdown or when the reporter is unregistered.
  Future<void> dispose() async {}
}
