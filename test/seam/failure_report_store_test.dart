import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

/// Paired tests for lib/src/seam/failure_report_store.dart (issue #30).
///
/// The refactor replaced the bare catches in `save`/`load`/`clear` with typed
/// clauses. Each error arm keeps its documented default (empty list / no throw)
/// and logs, instead of swallowing silently.
void main() {
  group('FailureReportStore typed error arms (issue #30)', () {
    late Directory dir;

    setUp(
      () async =>
          dir = await Directory.systemTemp.createTemp('zfa-store-pair-'),
    );
    tearDown(() => dir.delete(recursive: true));

    FailureReport makeReport(String message) => FailureReport(
      failure: AppFailure.unexpected(message: message),
      timestamp: DateTime.utc(2026),
    );

    test(
      'load returns empty for a corrupt payload (FormatException arm)',
      () async {
        final store = FailureReportStore(filePath: '${dir.path}/queue.json');
        await File(store.filePath).writeAsString('not json');

        expect(await store.load(), isEmpty);
      },
    );

    test('save survives an unwritable sidecar and keeps the old file (FileSystemException arm)', () async {
      final path = '${dir.path}/queue.json';
      final store = FailureReportStore(filePath: path);
      await store.save([makeReport('first')]);
      final before = await File(path).readAsString();

      // The sidecar path is now a directory, so the atomic write fails.
      await Directory('$path.tmp').create();
      await store.save([makeReport('second')]); // must not throw

      expect(await File(path).readAsString(), before);
    });

    test('clear tolerates a missing file', () async {
      final store = FailureReportStore(filePath: '${dir.path}/missing.json');
      await store.clear(); // must not throw
    });
  });
}
