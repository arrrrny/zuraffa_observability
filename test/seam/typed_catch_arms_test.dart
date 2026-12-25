import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

import '../wait_until.dart';

/// A reporter whose `initialize` throws — drives the registry register path.
final class _ThrowingInitializeReporter extends FailureReporter {
  _ThrowingInitializeReporter(this.error);

  final Object error;

  @override
  String get id => 'throwing-init';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> reports) async {}

  @override
  Future<void> initialize() async => throw error;
}

/// A reporter whose `dispose` throws — drives the registry unregister/dispose
/// paths and the queue's load path.
final class _ThrowingDisposeReporter extends FailureReporter {
  _ThrowingDisposeReporter(this.error);

  final Object error;

  @override
  String get id => 'throwing-dispose';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> reports) async {}

  @override
  Future<void> dispose() async => throw error;
}

/// A reporter that records that it was disposed.
final class _DisposingRecorderReporter extends FailureReporter {
  _DisposingRecorderReporter(this._id);

  final String _id;
  bool disposed = false;

  @override
  String get id => _id;

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> reports) async {}

  @override
  Future<void> dispose() async => disposed = true;
}

/// A store whose `load` throws — drives the queue's `_loadPersisted` arm.
final class _ThrowingLoadStore extends FailureReportStore {
  _ThrowingLoadStore() : super(filePath: 'unused');

  @override
  Future<List<FailureReport>> load() async => throw StateError('disk on fire');
}

void main() {
  group('registry error arms (issue #30 typed clauses)', () {
    test('register rethrows when initialize fails', () async {
      final registry = FailureReporterRegistry();
      addTearDown(registry.dispose);
      final reporter = _ThrowingInitializeReporter(StateError('init down'));

      await expectLater(
        registry.register(reporter),
        throwsA(isA<StateError>()),
      );
      expect(registry.hasReporters, isFalse);
    });

    test(
      'unregister swallows a dispose failure and still unregisters',
      () async {
        final registry = FailureReporterRegistry();
        addTearDown(registry.dispose);
        await registry.register(_DisposingRecorderReporter('good'));
        await registry.register(
          _ThrowingDisposeReporter(StateError('dispose down')),
        );

        await registry.unregister('throwing-dispose');

        expect(registry.hasReporters, isTrue);
        expect(registry.reporters.map((reporter) => reporter.id), ['good']);
      },
    );

    test('dispose survives a reporter whose dispose throws', () async {
      final registry = FailureReporterRegistry();
      final good = _DisposingRecorderReporter('good');
      await registry.register(good);
      await registry.register(
        _ThrowingDisposeReporter(StateError('dispose down')),
      );

      await registry.dispose(); // must not throw

      expect(
        good.disposed,
        isTrue,
        reason: 'the healthy reporter is still disposed',
      );
    });
  });

  group('queue _loadPersisted error arm (issue #30 typed clause)', () {
    test(
      'a throwing store load still initializes the queue and yields no reports',
      () async {
        final queue = FailureReportQueue(
          reporters: <FailureReporter>[_DisposingRecorderReporter('capturing')],
          store: _ThrowingLoadStore(),
          flushInterval: const Duration(hours: 1),
        );
        addTearDown(queue.dispose);

        await waitUntil(() => queue.isInitialized);

        expect(queue.isInitialized, isTrue);
        expect(queue.length, 0);
        await queue.flush(); // must not throw
        expect(queue.length, 0);
      },
    );
  });
}
