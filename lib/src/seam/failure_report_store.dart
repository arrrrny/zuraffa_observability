import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:zuraffa_core/zuraffa_core.dart';

import 'failure_report.dart';

/// Persists failure reports to a JSON file on disk.
///
/// Used by the failure report queue to survive app restarts:
/// - On flush failure → save un-exported reports to disk
/// - On next startup → load persisted reports and re-attempt the flush
/// - On successful flush → clear the file
///
/// ## Fidelity
///
/// `AppFailure` is a closed union with per-variant fields; the v8 kernel ships
/// no wire codec for it. Persistence therefore round-trips what is safe to
/// reconstruct without one: the timestamp, the stack trace, the report
/// attributes and the failure's [AppFailure.message]/[AppFailure.code]. A
/// restored failure is an [AppFailure.unexpected] carrying the original
/// message and code, which keeps the failure visible in telemetry after a
/// restart without pretending to rebuild a variant it cannot.
class FailureReportStore {
  static final _logger = Logger('FailureReportStore');

  /// Path to the persistence file.
  final String filePath;

  FailureReportStore({required this.filePath});

  /// Save reports to disk, overwriting any existing file.
  ///
  /// The payload is written to a sidecar (`<filePath>.tmp`) and renamed into
  /// place, so a crash mid-write leaves the previous file intact instead of a
  /// truncated JSON document. Saves are serialized by the owning queue, so the
  /// fixed sidecar name has a single writer.
  Future<void> save(List<FailureReport> reports) async {
    if (reports.isEmpty) {
      await clear();
      return;
    }

    final temp = File('$filePath.tmp');
    try {
      final file = File(filePath);
      await file.parent.create(recursive: true);
      final encoded = <Map<String, Object?>>[
        for (final report in reports)
          <String, Object?>{
            'failureType': report.failure.runtimeType.toString(),
            'message': report.failure.message,
            'code': report.failure.code,
            'timestamp': report.timestamp.toIso8601String(),
            'stackTrace': report.stackTrace?.toString(),
            'attributes': report.attributes,
          },
      ];
      await temp.writeAsString(jsonEncode(encoded), flush: true);
      await temp.rename(filePath);
    } on FileSystemException catch (error, stackTrace) {
      await _deleteSafely(temp);
      _logger.warning('Failed to persist failure reports', error, stackTrace);
    } on Object catch (error, stackTrace) {
      await _deleteSafely(temp);
      _logger.warning('Failed to persist failure reports', error, stackTrace);
    }
  }

  /// Best-effort removal of a sidecar; a cleanup failure must not mask the
  /// original error, so it is logged and swallowed.
  Future<void> _deleteSafely(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on Object catch (error, stackTrace) {
      _logger.warning('Failed to remove temporary sidecar', error, stackTrace);
    }
  }

  /// Load persisted reports, or an empty list when nothing is stored.
  Future<List<FailureReport>> load() async {
    try {
      final file = File(filePath);
      if (!await file.exists()) return const <FailureReport>[];
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const <FailureReport>[];
      final reports = <FailureReport>[];
      for (final entry in decoded) {
        if (entry is! Map) continue;
        final message = entry['message'] as String? ?? 'persisted failure';
        final code = entry['code'] as String?;
        reports.add(
          FailureReport(
            failure: AppFailure.unexpected(message: message, code: code),
            timestamp:
                DateTime.tryParse(entry['timestamp'] as String? ?? '') ??
                DateTime.now(),
            stackTrace: entry['stackTrace'] == null
                ? null
                : StackTrace.fromString(entry['stackTrace'] as String),
            attributes: (entry['attributes'] as Map?)?.map(
              (key, value) => MapEntry('$key', '$value'),
            ),
          ),
        );
      }
      return reports;
    } on FileSystemException catch (error, stackTrace) {
      _logger.warning(
        'Failed to load persisted failure reports (io)',
        error,
        stackTrace,
      );
      return const <FailureReport>[];
    } on FormatException catch (error, stackTrace) {
      _logger.warning(
        'Failed to parse persisted failure reports',
        error,
        stackTrace,
      );
      return const <FailureReport>[];
    } on Object catch (error, stackTrace) {
      _logger.warning(
        'Failed to load persisted failure reports',
        error,
        stackTrace,
      );
      return const <FailureReport>[];
    }
  }

  /// Delete the persistence file.
  Future<void> clear() async {
    try {
      final file = File(filePath);
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (error, stackTrace) {
      _logger.warning(
        'Failed to clear the failure report store',
        error,
        stackTrace,
      );
    } on Object catch (error, stackTrace) {
      _logger.warning(
        'Failed to clear the failure report store',
        error,
        stackTrace,
      );
    }
  }
}
