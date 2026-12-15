import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _CapturingReporter extends FailureReporter {
  _CapturingReporter(this.id);

  @override
  final String id;

  final List<FailureReport> reports = <FailureReport>[];

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    reports.addAll(batch);
  }
}

final class _FailingReporter extends FailureReporter {
  @override
  String get id => 'failing';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    throw StateError('backend down');
  }
}

/// A reporter whose first delivery blocks until [gate] completes, so a second
/// delivery started concurrently is observable ([overlapped]).
final class _GateReporter extends FailureReporter {
  final Completer<void> entered = Completer<void>();
  final Completer<void> gate = Completer<void>();

  int calls = 0;
  int _inFlight = 0;
  bool overlapped = false;

  @override
  String get id => 'gate';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    calls++;
    _inFlight++;
    if (_inFlight > 1) overlapped = true;
    if (!entered.isCompleted) entered.complete();
    await gate.future;
    _inFlight--;
  }
}

AppFailure _failure() => AppFailure.unexpected(message: 'boom');

FailureReport _report() =>
    FailureReport(failure: _failure(), timestamp: DateTime.now());

void main() {
  group('FailureReporterRegistry', () {
    test(
      'a reporter registered after the first still receives a batch',
      () async {
        final registry = FailureReporterRegistry();
        addTearDown(registry.dispose);
        final first = _CapturingReporter('first');
        final second = _CapturingReporter('second');

        await registry.register(first);
        await registry.register(second);

        registry.reportFailure(_failure());
        await registry.flush();

        expect(first.reports, hasLength(1));
        expect(second.reports, hasLength(1));
      },
    );

    test('an unregistered reporter stops receiving batches', () async {
      final registry = FailureReporterRegistry();
      addTearDown(registry.dispose);
      final first = _CapturingReporter('first');
      final second = _CapturingReporter('second');

      await registry.register(first);
      await registry.register(second);
      await registry.unregister('second');

      registry.reportFailure(_failure());
      await registry.flush();

      expect(first.reports, hasLength(1));
      expect(second.reports, isEmpty);
    });

    test('the queue getter names a type the package exports', () async {
      final registry = FailureReporterRegistry();
      addTearDown(registry.dispose);
      await registry.register(_CapturingReporter('first'));

      final FailureReportQueue? queue = registry.queue;
      expect(queue, isNotNull);
    });
  });

  group('FailureReportQueue', () {
    test('drops a batch once the retry policy gives up', () async {
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[_FailingReporter()],
        retryPolicy: const NoRetryPolicy(),
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      expect(queue.length, 1);

      await queue.flush();

      // The give-up log says the reports are dropped; the queue must agree.
      expect(queue.length, 0);
    });

    test(
      'dispose waits for an in-flight flush instead of re-entering it',
      () async {
        final reporter = _GateReporter();
        final queue = FailureReportQueue(
          reporters: <FailureReporter>[reporter],
          flushInterval: const Duration(hours: 1),
        );

        queue.enqueue(_report());
        final first = queue.flush();
        await reporter.entered.future;

        // dispose() while the delivery is still awaiting the reporter.
        final disposing = queue.dispose();
        reporter.gate.complete();
        await first;
        await disposing;

        expect(
          reporter.overlapped,
          isFalse,
          reason: 'dispose must not start a second flush beside the active one',
        );
        expect(reporter.calls, 1);
      },
    );
  });

  group('FailureReportStore', () {
    Future<String> tempDir() async {
      final dir = await Directory.systemTemp.createTemp('zfa-store-');
      addTearDown(() => dir.delete(recursive: true));
      return dir.path;
    }

    test('load keeps the persisted code out of the message', () async {
      final path = '${await tempDir()}/queue.json';
      final store = FailureReportStore(filePath: path);

      await store.save([
        FailureReport(
          failure: AppFailure.unexpected(message: 'boom', code: 'E42'),
          timestamp: DateTime.utc(2026),
        ),
      ]);

      final loaded = await store.load();
      expect(loaded, hasLength(1));
      expect(loaded.single.failure.message, 'boom');
      expect(loaded.single.failure.code, 'E42');
    });

    test(
      'a save that cannot finish leaves the previous file untouched',
      () async {
        final path = '${await tempDir()}/queue.json';
        final store = FailureReportStore(filePath: path);
        await store.save([
          FailureReport(
            failure: AppFailure.unexpected(message: 'first'),
            timestamp: DateTime.utc(2026),
          ),
        ]);
        final before = await File(path).readAsString();

        // The sidecar the atomic write goes through cannot be created, so the
        // new payload never becomes complete.
        await Directory('$path.tmp').create();
        await store.save([
          FailureReport(
            failure: AppFailure.unexpected(message: 'second'),
            timestamp: DateTime.utc(2026),
          ),
        ]);

        expect(await File(path).readAsString(), before);
      },
    );
  });
}
