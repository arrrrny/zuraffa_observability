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

/// A reporter that fails [failures] times before accepting a batch.
final class _FlakyReporter extends FailureReporter {
  _FlakyReporter({this.failures = 0});

  int failures;
  final List<List<FailureReport>> batches = <List<FailureReport>>[];

  @override
  String get id => 'flaky';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    if (failures > 0) {
      failures--;
      throw StateError('temporary outage');
    }
    batches.add(List<FailureReport>.of(batch));
  }
}

/// A reporter that accepts only the failures [accept] approves.
final class _SelectiveReporter extends FailureReporter {
  _SelectiveReporter(this.accept);

  final bool Function(AppFailure failure) accept;
  final List<FailureReport> reports = <FailureReport>[];

  @override
  String get id => 'selective';

  @override
  bool shouldReport(AppFailure failure) => accept(failure);

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    reports.addAll(batch);
  }
}

/// Records every batch it receives.
final class _BatchReporter extends FailureReporter {
  final List<List<FailureReport>> batches = <List<FailureReport>>[];

  @override
  String get id => 'batch';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    batches.add(List<FailureReport>.of(batch));
  }
}

/// A retry policy that records every request it answers.
final class _RecordingRetryPolicy extends ReportRetryPolicy {
  _RecordingRetryPolicy(this.delay, {this.maxAttempts = 99});

  final Duration? delay;
  final int maxAttempts;
  final List<(int, Duration)> calls = <(int, Duration)>[];

  @override
  Duration? nextDelay(int attemptNumber, Duration lastDelay) {
    calls.add((attemptNumber, lastDelay));
    if (attemptNumber >= maxAttempts) return null;
    return delay;
  }
}

/// A store that records every call instead of touching the disk.
final class _SpyStore extends FailureReportStore {
  _SpyStore() : super(filePath: 'unused');

  List<FailureReport> loaded = <FailureReport>[];
  final List<List<FailureReport>> saved = <List<FailureReport>>[];
  int clears = 0;

  @override
  Future<List<FailureReport>> load() async => loaded;

  @override
  Future<void> save(List<FailureReport> reports) async {
    saved.add(List<FailureReport>.of(reports));
  }

  @override
  Future<void> clear() async {
    clears++;
  }
}

Future<void> _waitUntil(bool Function() condition) async {
  for (var turn = 0; turn < 200 && !condition(); turn++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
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

    test('delivers enqueued reports on flush', () async {
      final reporter = _CapturingReporter('capturing');
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      expect(queue.length, 1);

      await queue.flush();

      expect(queue.length, 0);
      expect(reporter.reports, hasLength(1));
    });

    test('skips a report no reporter wants', () async {
      final selective = _SelectiveReporter(
        (failure) => failure.message == 'wanted',
      );
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[selective],
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(
        FailureReport(
          failure: AppFailure.unexpected(message: 'other'),
          timestamp: DateTime.now(),
        ),
      );
      expect(queue.length, 0);

      queue.enqueue(
        FailureReport(
          failure: AppFailure.unexpected(message: 'wanted'),
          timestamp: DateTime.now(),
        ),
      );
      expect(queue.length, 1);
    });

    test('ignores enqueues after dispose', () async {
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[_CapturingReporter('capturing')],
        flushInterval: const Duration(hours: 1),
      );
      await queue.dispose();

      queue.enqueue(_report());

      expect(queue.length, 0);
      expect(queue.isDisposed, isTrue);
    });

    test('drops the oldest report when the queue is full', () async {
      final reporter = _CapturingReporter('capturing');
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        maxQueueSize: 2,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      for (final message in ['one', 'two', 'three']) {
        queue.enqueue(
          FailureReport(
            failure: AppFailure.unexpected(message: message),
            timestamp: DateTime.now(),
          ),
        );
      }

      expect(queue.length, 2);
      await queue.flush();
      expect(reporter.reports.map((report) => report.failure.message), [
        'two',
        'three',
      ]);
    });

    test('flushes asynchronously once half the queue is full', () async {
      final reporter = _CapturingReporter('capturing');
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        maxQueueSize: 4,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      expect(reporter.reports, isEmpty);

      queue.enqueue(_report());
      await _waitUntil(() => reporter.reports.length == 2);

      expect(reporter.reports, hasLength(2));
    });

    test('sends reports in maxBatchSize batches', () async {
      final reporter = _BatchReporter();
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        maxBatchSize: 2,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      for (var index = 0; index < 5; index++) {
        queue.enqueue(_report());
      }
      await queue.flush();

      expect(reporter.batches.map((batch) => batch.length), [2, 2, 1]);
    });

    test('does not start a second pass while one is running', () async {
      final gate = _GateReporter();
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[gate],
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      final first = queue.flush();
      await gate.entered.future;

      final second = queue.flush();
      gate.gate.complete();
      await first;
      await second;

      expect(gate.overlapped, isFalse);
      expect(gate.calls, 1);
    });

    test('retries a failed batch according to the policy', () async {
      final reporter = _FlakyReporter(failures: 2);
      final policy = _RecordingRetryPolicy(const Duration(milliseconds: 1));
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        retryPolicy: policy,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      await queue.flush();

      expect(reporter.batches, hasLength(1));
      expect(policy.calls, [
        (0, Duration.zero),
        (1, const Duration(milliseconds: 1)),
      ]);
      expect(queue.length, 0);
    });

    test('gives up when the policy stops retrying', () async {
      final policy = _RecordingRetryPolicy(Duration.zero, maxAttempts: 1);
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[_FailingReporter()],
        retryPolicy: policy,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      await queue.flush();

      expect(policy.calls, hasLength(2));
      expect(queue.length, 0);
    });

    test('dispose persists a batch the shutdown pass cannot deliver', () async {
      final reporter = _FlakyReporter(failures: 1);
      final policy = _RecordingRetryPolicy(Duration.zero);
      final store = _SpyStore();
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        retryPolicy: policy,
        store: store,
        flushInterval: const Duration(hours: 1),
      );

      queue.enqueue(_report());
      await queue.dispose();

      expect(policy.calls, isEmpty, reason: 'a shutdown pass never retries');
      expect(reporter.batches, isEmpty);
      expect(store.saved, isNotEmpty);
      expect(store.saved.last, hasLength(1));
    });

    test('loads persisted reports on creation and flushes them', () async {
      final reporter = _CapturingReporter('capturing');
      final store = _SpyStore()..loaded = [_report()];
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        store: store,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);

      expect(queue.isInitialized, isFalse);
      await _waitUntil(() => reporter.reports.isNotEmpty);

      expect(queue.isInitialized, isTrue);
      expect(reporter.reports, hasLength(1));
    });

    test('clears the store after a successful flush', () async {
      final store = _SpyStore();
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[_CapturingReporter('capturing')],
        store: store,
        flushInterval: const Duration(hours: 1),
      );
      addTearDown(queue.dispose);
      await _waitUntil(() => queue.isInitialized);

      queue.enqueue(_report());
      await queue.flush();

      expect(store.clears, 1);
      expect(store.saved, isEmpty);
    });

    test('flushes on the periodic timer', () async {
      final reporter = _CapturingReporter('capturing');
      final queue = FailureReportQueue(
        reporters: <FailureReporter>[reporter],
        flushInterval: const Duration(milliseconds: 10),
      );
      addTearDown(queue.dispose);

      queue.enqueue(_report());
      await _waitUntil(() => reporter.reports.isNotEmpty);

      expect(reporter.reports, hasLength(1));
    });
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

    test('load answers empty when nothing is stored', () async {
      final store = FailureReportStore(
        filePath: '${await tempDir()}/queue.json',
      );

      expect(await store.load(), isEmpty);
    });

    test('load answers empty for an unreadable payload', () async {
      final path = '${await tempDir()}/queue.json';
      await File(path).writeAsString('not json');
      final store = FailureReportStore(filePath: path);

      expect(await store.load(), isEmpty);
    });

    test('load answers empty when the payload is not a list', () async {
      final path = '${await tempDir()}/queue.json';
      await File(path).writeAsString('{"message": "boom"}');
      final store = FailureReportStore(filePath: path);

      expect(await store.load(), isEmpty);
    });

    test('load skips non-object entries and fills defaults', () async {
      final path = '${await tempDir()}/queue.json';
      await File(path).writeAsString('[42, {"timestamp": "not a date"}]');
      final store = FailureReportStore(filePath: path);
      final before = DateTime.now().subtract(const Duration(minutes: 1));

      final loaded = await store.load();

      expect(loaded, hasLength(1));
      expect(loaded.single.failure.message, 'persisted failure');
      expect(loaded.single.failure.code, isNull);
      expect(loaded.single.timestamp.isAfter(before), isTrue);
    });

    test('round-trips the stack trace and attributes', () async {
      final path = '${await tempDir()}/queue.json';
      final store = FailureReportStore(filePath: path);
      final stackTrace = StackTrace.current;
      final timestamp = DateTime.utc(2026, 2, 3, 4, 5, 6);

      await store.save([
        FailureReport(
          failure: AppFailure.unexpected(message: 'boom', code: 'E42'),
          timestamp: timestamp,
          stackTrace: stackTrace,
          attributes: const <String, String>{
            'operation': 'flush',
            'attempt': '2',
          },
        ),
      ]);

      final loaded = await store.load();
      expect(loaded, hasLength(1));
      expect(loaded.single.timestamp, timestamp);
      expect(loaded.single.stackTrace.toString(), stackTrace.toString());
      expect(loaded.single.attributes, {'operation': 'flush', 'attempt': '2'});
    });

    test('save creates the parent directory', () async {
      final path = '${await tempDir()}/nested/dir/queue.json';
      final store = FailureReportStore(filePath: path);

      await store.save([_report()]);

      expect(await File(path).exists(), isTrue);
    });

    test('saving an empty list clears the stored file', () async {
      final path = '${await tempDir()}/queue.json';
      final store = FailureReportStore(filePath: path);
      await store.save([_report()]);

      await store.save(const <FailureReport>[]);

      expect(await File(path).exists(), isFalse);
    });

    test('clear removes the file and tolerates a missing one', () async {
      final path = '${await tempDir()}/queue.json';
      final store = FailureReportStore(filePath: path);
      await store.save([_report()]);

      await store.clear();
      expect(await File(path).exists(), isFalse);

      await store.clear();
    });
  });
}
