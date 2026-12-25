import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

import '../wait_until.dart';

final class _ThrowingLoadStore extends FailureReportStore {
  _ThrowingLoadStore() : super(filePath: 'unused');

  @override
  Future<List<FailureReport>> load() async => throw StateError('disk on fire');
}

final class _Failing extends FailureReporter {
  @override
  String get id => 'failing';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> reports) async =>
      throw StateError('backend down');
}

FailureReport makeReport() => FailureReport(
  failure: AppFailure.unexpected(message: 'boom'),
  timestamp: DateTime.now(),
);

void main() {
  group('queue error arms (issue #30 typed clauses)', () {
    test(
      'a throwing store load still initializes the queue and yields no reports',
      () async {
        final queue = FailureReportQueue(
          reporters: <FailureReporter>[_Failing()],
          store: _ThrowingLoadStore(),
          flushInterval: const Duration(hours: 1),
        );
        addTearDown(queue.dispose);

        await waitUntil(() => queue.isInitialized);

        expect(queue.isInitialized, isTrue);
        expect(queue.length, 0);
        await queue.flush();
        expect(queue.length, 0);
      },
    );

    test(
      'a reporter that exhausts its policy is dropped, not retried forever',
      () async {
        final queue = FailureReportQueue(
          reporters: <FailureReporter>[_Failing()],
          retryPolicy: const NoRetryPolicy(),
          flushInterval: const Duration(hours: 1),
        );
        addTearDown(queue.dispose);

        queue.enqueue(makeReport());
        await queue.flush();

        expect(queue.length, 0);
      },
    );
  });
}
