import 'dart:async';

import 'package:logging/logging.dart';

import 'failure_report.dart';
import 'failure_report_store.dart';
import 'retry_policy.dart';

/// In-memory bounded queue that batches failure reports for delivery.
///
/// Follows the OpenTelemetry batch-processor conventions:
/// - Failures are enqueued and flushed periodically in batches
/// - The queue has a maximum size; the oldest report is dropped when full
/// - On flush, reports are delivered to every registered reporter
/// - Failed deliveries are retried according to the [ReportRetryPolicy];
///   a batch whose reporter exhausts the policy is dropped, not retried
///   forever
///
/// ## Persistence
/// When a [FailureReportStore] is provided, reports survive app restarts:
/// - On creation: persisted reports are loaded and prepended to the queue
/// - On flush failure: remaining reports are saved to disk
/// - On successful flush: the persistence file is cleared
///
/// ## Key behaviors
/// - **Fire-and-forget**: enqueue never blocks the caller
/// - **Bounded**: drops the oldest reports when full
/// - **Batch flush**: reduces network overhead by grouping failures
/// - **Never crashes**: reporter errors are caught and logged
class FailureReportQueue {
  static final _logger = Logger('FailureReportQueue');

  /// Maximum number of reports to hold in the queue.
  final int maxQueueSize;

  /// Maximum number of reports per batch export.
  final int maxBatchSize;

  /// Time between automatic flush cycles.
  final Duration flushInterval;

  /// Retry policy for failed deliveries.
  final ReportRetryPolicy retryPolicy;

  /// Optional disk-backed store for persistence across app restarts.
  final FailureReportStore? store;

  final List<FailureReport> _queue = [];

  /// The registered reporters, read live on every use: a reporter registered
  /// after this queue was created (or removed from it) is still honoured.
  final Iterable<FailureReporter> _reporters;
  Timer? _flushTimer;
  bool _isDisposed = false;
  bool _isFlushing = false;
  bool _isInitialized = false;

  /// The delivery pass currently running, awaited by [dispose] so a final
  /// save never races a pass that still owns the queue.
  Future<void>? _activeFlush;

  /// Number of reports currently queued.
  int get length => _queue.length;

  /// Whether the queue has been disposed.
  bool get isDisposed => _isDisposed;

  /// Whether persisted reports finished loading (true without a store).
  bool get isInitialized => _isInitialized;

  FailureReportQueue({
    required Iterable<FailureReporter> reporters,
    this.maxQueueSize = 256,
    this.maxBatchSize = 32,
    this.flushInterval = const Duration(seconds: 5),
    this.retryPolicy = const ExponentialBackoffRetryPolicy(),
    this.store,
  }) : _reporters = reporters {
    _startFlushTimer();
    if (store != null) {
      _loadPersisted();
    } else {
      _isInitialized = true;
    }
  }

  /// Load persisted reports from disk and prepend them to the queue.
  Future<void> _loadPersisted() async {
    try {
      final persisted = await store!.load();
      if (persisted.isNotEmpty) {
        // Persisted reports are older, so they flush first.
        _queue.insertAll(0, persisted);
        _logger.info('Restored ${persisted.length} failure reports from disk');
        _flushAsync();
      }
    } on Object catch (error, stackTrace) {
      _logger.warning('Failed to load persisted reports', error, stackTrace);
    } finally {
      _isInitialized = true;
    }
  }

  /// Enqueue a failure report for batch delivery.
  ///
  /// If the queue is full, the oldest report is dropped. Never throws.
  void enqueue(FailureReport report) {
    if (_isDisposed) return;

    // Filter: only enqueue when at least one reporter wants it.
    final hasInterested = _reporters.any((r) => r.shouldReport(report.failure));
    if (!hasInterested) return;

    if (_queue.length >= maxQueueSize) {
      _logger.warning(
        'FailureReportQueue is full ($maxQueueSize). '
        'Dropping oldest report: ${_queue.first}',
      );
      _queue.removeAt(0);
    }

    _queue.add(report);

    // A half-full queue flushes immediately.
    if (_queue.length >= maxQueueSize ~/ 2) {
      _flushAsync();
    }
  }

  /// Flush all queued reports to the reporters.
  ///
  /// Reports are sent in batches of [maxBatchSize]. Failed deliveries are
  /// retried according to [retryPolicy]; a batch whose reporter gives up is
  /// dropped, and an aborted flush (queue shutting down) leaves the batch
  /// queued for persistence.
  Future<void> flush() {
    if (_isDisposed || _isFlushing || _queue.isEmpty) {
      return Future<void>.value();
    }
    return _beginFlush();
  }

  /// Starts one delivery pass and tracks it until it settles.
  Future<void> _beginFlush({bool retry = true, bool keepOnFailure = false}) {
    _isFlushing = true;
    final pass = _drain(retry: retry, keepOnFailure: keepOnFailure);
    _activeFlush = pass;
    return pass.whenComplete(() {
      // Only the newest pass may clear the shared state: a shutdown pass can
      // start right after an earlier one settles, and their completion
      // callbacks must not clobber each other.
      if (identical(_activeFlush, pass)) {
        _isFlushing = false;
        _activeFlush = null;
      }
    });
  }

  Future<void> _drain({bool retry = true, bool keepOnFailure = false}) async {
    var hadFailures = false;

    try {
      while (_queue.isNotEmpty) {
        final batchSize = _queue.length < maxBatchSize
            ? _queue.length
            : maxBatchSize;
        final batch = _queue.sublist(0, batchSize);

        var allSucceeded = true;
        var aborted = false;
        // Snapshot: the registry's live list may change while this batch is
        // awaiting deliveries.
        for (final reporter in _reporters.toList()) {
          final filteredBatch = batch
              .where((r) => reporter.shouldReport(r.failure))
              .toList();
          if (filteredBatch.isEmpty) continue;

          switch (await _sendWithRetry(reporter, filteredBatch, retry: retry)) {
            case _SendOutcome.delivered:
              break;
            case _SendOutcome.gaveUp:
              allSucceeded = false;
            case _SendOutcome.aborted:
              allSucceeded = false;
              aborted = true;
          }
        }

        if (aborted) {
          // The queue is shutting down: keep the batch for persistence.
          hadFailures = true;
          break;
        }

        // Drop the batch even when a reporter gave up: its retry policy
        // said stop, so retrying it forever would only block the head of
        // line (the give-up log already says the reports are dropped). A
        // shutdown pass keeps it instead, so dispose() can persist it.
        if (!allSucceeded && keepOnFailure) {
          hadFailures = true;
          break;
        }
        _queue.removeRange(0, batchSize);
        if (!allSucceeded) {
          hadFailures = true;
          break;
        }
      }

      if (store != null) {
        if (hadFailures && _queue.isNotEmpty) {
          await store!.save(_queue);
        } else if (_queue.isEmpty) {
          await store!.clear();
        }
      }
    } on Object catch (error, stackTrace) {
      _logger.severe('Unexpected error during flush', error, stackTrace);
      if (store != null && _queue.isNotEmpty) {
        await store!.save(_queue);
      }
    }
  }

  /// Send a batch to a reporter, retrying per [retryPolicy].
  ///
  /// With `retry: false` (a shutdown flush) only one attempt is made: a queue
  /// that is closing has no time budget for a retry schedule.
  Future<_SendOutcome> _sendWithRetry(
    FailureReporter reporter,
    List<FailureReport> batch, {
    bool retry = true,
  }) async {
    var attemptNumber = 0;
    var lastDelay = Duration.zero;

    while (true) {
      try {
        await reporter.reportBatch(batch);
        return _SendOutcome.delivered;
      } on Object catch (error, stackTrace) {
        _logger.warning(
          '${reporter.id} failed to report batch '
          '(attempt ${attemptNumber + 1}): $error',
          error,
          stackTrace,
        );

        if (!retry) return _SendOutcome.gaveUp;

        final delay = retryPolicy.nextDelay(attemptNumber, lastDelay);
        if (delay == null) {
          _logger.warning(
            '${reporter.id}: giving up after ${attemptNumber + 1} attempts. '
            'Dropping ${batch.length} reports.',
          );
          return _SendOutcome.gaveUp;
        }

        lastDelay = delay;
        attemptNumber++;

        await Future<void>.delayed(delay);

        if (_isDisposed) return _SendOutcome.aborted;
      }
    }
  }

  /// Non-blocking flush trigger.
  void _flushAsync() {
    if (_isFlushing) return;
    scheduleMicrotask(() => flush());
  }

  void _startFlushTimer() {
    _flushTimer?.cancel();
    _flushTimer = Timer.periodic(flushInterval, (_) => flush());
  }

  /// Flush remaining reports and stop the timer.
  ///
  /// After dispose, no more reports are accepted. The disposed flag is set
  /// FIRST: a pass already in flight is awaited (never restarted beside it),
  /// and only then is one last no-retry delivery attempted.
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;

    _flushTimer?.cancel();
    _flushTimer = null;

    // Wait out a delivery that was already running. Starting a second one
    // beside it (the old `_isFlushing = false; await flush()`) delivered the
    // same batch twice and let both passes write the store.
    final active = _activeFlush;
    if (active != null) {
      await active;
    }

    if (_queue.isNotEmpty) {
      await _beginFlush(retry: false, keepOnFailure: true);
    }

    if (store != null && _queue.isNotEmpty) {
      await store!.save(_queue);
      _logger.info('Persisted ${_queue.length} unflushed reports to disk');
    }

    _queue.clear();
    _logger.info('FailureReportQueue disposed');
  }
}

/// Outcome of one reporter delivery attempt.
enum _SendOutcome {
  /// Every report in the batch was delivered.
  delivered,

  /// The retry policy was exhausted: the batch is dropped for this reporter.
  gaveUp,

  /// The queue was disposed mid-retry: the batch stays queued.
  aborted,
}
