import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _ThrowingInitialize extends FailureReporter {
  _ThrowingInitialize(this.error);

  final Object error;

  @override
  String get id => 'throwing-init';

  @override
  Future<void> reportBatch(List<FailureReport> reports) async {}

  @override
  Future<void> initialize() async => throw error;
}

final class _ThrowingDispose extends FailureReporter {
  _ThrowingDispose(this.error);

  final Object error;

  @override
  String get id => 'throwing-dispose';

  @override
  Future<void> reportBatch(List<FailureReport> reports) async {}

  @override
  Future<void> dispose() async => throw error;
}

final class _Recorder extends FailureReporter {
  _Recorder(this.id);

  @override
  final String id;
  bool disposed = false;
  final List<FailureReport> reports = <FailureReport>[];

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> reports) async =>
      this.reports.addAll(reports);

  @override
  Future<void> dispose() async => disposed = true;
}

void main() {
  group('registry error arms (issue #30 typed clauses)', () {
    test('register rethrows when initialize fails', () async {
      final registry = FailureReporterRegistry();
      addTearDown(registry.dispose);

      await expectLater(
        registry.register(_ThrowingInitialize(StateError('init down'))),
        throwsA(isA<StateError>()),
      );
      expect(registry.hasReporters, isFalse);
    });

    test(
      'unregister survives a throwing dispose and still unregisters',
      () async {
        final registry = FailureReporterRegistry();
        addTearDown(registry.dispose);
        await registry.register(_Recorder('good'));
        await registry.register(_ThrowingDispose(StateError('dispose down')));

        await registry.unregister('throwing-dispose');

        expect(registry.reporters.map((reporter) => reporter.id), ['good']);
      },
    );

    test(
      'dispose survives a throwing reporter and still disposes the healthy one',
      () async {
        final registry = FailureReporterRegistry();
        final good = _Recorder('good');
        await registry.register(good);
        await registry.register(_ThrowingDispose(StateError('dispose down')));

        await registry.dispose(); // must not throw

        expect(good.disposed, isTrue);
      },
    );

    test('a good reporter still receives a flushed batch', () async {
      final registry = FailureReporterRegistry();
      addTearDown(registry.dispose);
      final good = _Recorder('good');
      await registry.register(good);

      registry.reportFailure(AppFailure.unexpected(message: 'boom'));
      await registry.flush();

      expect(good.reports, hasLength(1));
    });
  });
}
