import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:zuraffa_core/zuraffa_core.dart';

import 'failure_report.dart';
import 'failure_report_queue.dart';
import 'failure_report_store.dart';
import 'retry_policy.dart';

/// Registry for failure reporters.
///
/// Manages reporter registration, queue configuration, and the lifecycle of
/// failure reporting. It is a plain object, not a service locator: the
/// process-wide [instance] exists for v7-shaped consumers, while
/// `ObservabilityModule` takes a registry by constructor injection and the
/// tests construct their own.
class FailureReporterRegistry {
  /// The process-wide registry (kept for compatibility with ambient hooks).
  static final FailureReporterRegistry instance = FailureReporterRegistry();

  static final _logger = Logger('FailureReporterRegistry');

  FailureReportQueue? _queue;
  ReportRetryPolicy _retryPolicy = const ExponentialBackoffRetryPolicy();
  int _maxQueueSize = 256;
  int _maxBatchSize = 32;
  Duration _flushInterval = const Duration(seconds: 5);
  bool _persistFailures = false;
  String? _storagePath;

  final Map<String, FailureReporter> _reporters = {};

  /// Creates an empty registry.
  FailureReporterRegistry();

  /// All registered reporters.
  List<FailureReporter> get reporters =>
      List<FailureReporter>.unmodifiable(_reporters.values);

  /// Whether any reporters are registered.
  bool get hasReporters => _reporters.isNotEmpty;

  /// The current queue (`null` when no reporters are registered).
  FailureReportQueue? get queue => _queue;

  /// Configure queue parameters before registering reporters.
  void configure({
    ReportRetryPolicy? retryPolicy,
    int? maxQueueSize,
    int? maxBatchSize,
    Duration? flushInterval,
    bool? persistFailures,
    String? storagePath,
  }) {
    if (_queue != null) {
      _logger.warning(
        'configure() called after reporters were registered. '
        'Queue parameters will apply on next restart.',
      );
    }

    if (retryPolicy != null) _retryPolicy = retryPolicy;
    if (maxQueueSize != null) _maxQueueSize = maxQueueSize;
    if (maxBatchSize != null) _maxBatchSize = maxBatchSize;
    if (flushInterval != null) _flushInterval = flushInterval;
    if (persistFailures != null) _persistFailures = persistFailures;
    if (storagePath != null) _storagePath = storagePath;
  }

  /// Register a failure reporter.
  ///
  /// Initializes the reporter and creates the queue on first registration.
  /// Throws [StateError] when a reporter with the same [FailureReporter.id]
  /// is already registered.
  Future<void> register(FailureReporter reporter) async {
    if (_reporters.containsKey(reporter.id)) {
      throw StateError(
        'FailureReporter already registered: ${reporter.id}. '
        'Unregister it first.',
      );
    }

    try {
      await reporter.initialize();
    } on Object catch (error, stackTrace) {
      _logger.severe(
        'Failed to initialize reporter ${reporter.id}',
        error,
        stackTrace,
      );
      rethrow;
    }

    _reporters[reporter.id] = reporter;
    _ensureQueue();

    _logger.info('Registered failure reporter: ${reporter.id}');
  }

  /// Unregister a failure reporter by id, disposing it.
  Future<void> unregister(String id) async {
    final reporter = _reporters.remove(id);
    if (reporter == null) return;

    try {
      await reporter.dispose();
    } on Object catch (error, stackTrace) {
      _logger.warning('Error disposing reporter $id', error, stackTrace);
    }

    if (_reporters.isEmpty) {
      await _disposeQueue();
    }

    _logger.info('Unregistered failure reporter: $id');
  }

  /// Report a failure.
  ///
  /// Fire-and-forget: enqueues the failure in the batch queue and returns
  /// immediately. Never throws.
  void reportFailure(
    AppFailure failure, {
    StackTrace? stackTrace,
    Map<String, String>? attributes,
  }) {
    if (!hasReporters || _queue == null) return;

    _queue!.enqueue(
      FailureReport(
        failure: failure,
        timestamp: DateTime.now(),
        stackTrace: stackTrace,
        attributes: attributes,
      ),
    );
  }

  /// Flush all pending reports immediately.
  Future<void> flush() async {
    await _queue?.flush();
  }

  /// Dispose all reporters and the queue.
  Future<void> dispose() async {
    await _disposeQueue();

    for (final reporter in _reporters.values) {
      try {
        await reporter.dispose();
      } on Object catch (error, stackTrace) {
        _logger.warning(
          'Error disposing reporter ${reporter.id}',
          error,
          stackTrace,
        );
      }
    }
    _reporters.clear();

    _logger.info('FailureReporterRegistry disposed');
  }

  /// Reset the registry (primarily for testing).
  Future<void> reset() async {
    await dispose();
    _retryPolicy = const ExponentialBackoffRetryPolicy();
    _maxQueueSize = 256;
    _maxBatchSize = 32;
    _flushInterval = const Duration(seconds: 5);
    _persistFailures = false;
    _storagePath = null;
  }

  void _ensureQueue() {
    if (_queue != null) return;

    FailureReportStore? store;
    if (_persistFailures) {
      final path = _storagePath ?? _defaultStoragePath();
      store = FailureReportStore(filePath: path);
    }

    _queue = FailureReportQueue(
      // A live view, not a snapshot: reporters registered (or unregistered)
      // after this queue is created must still reach it.
      reporters: _reporters.values,
      maxQueueSize: _maxQueueSize,
      maxBatchSize: _maxBatchSize,
      flushInterval: _flushInterval,
      retryPolicy: _retryPolicy,
      store: store,
    );
  }

  String _defaultStoragePath() {
    final dir = Directory.systemTemp.path;
    return '$dir/zuraffa_failure_queue.json';
  }

  Future<void> _disposeQueue() async {
    await _queue?.dispose();
    _queue = null;
  }
}
