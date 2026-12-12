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
  });
}
