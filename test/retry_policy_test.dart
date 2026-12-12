import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('ExponentialBackoffRetryPolicy', () {
    test('stops retrying once maxElapsed of scheduled backoff is reached', () {
      const policy = ExponentialBackoffRetryPolicy(
        initialDelay: Duration(seconds: 1),
        multiplier: 2,
        maxRetries: 10,
        maxElapsed: Duration(seconds: 3),
      );

      expect(policy.nextDelay(0, Duration.zero), const Duration(seconds: 1));
      expect(
        policy.nextDelay(1, const Duration(seconds: 1)),
        const Duration(seconds: 2),
      );
      // 1s + 2s already scheduled: the 3s budget is spent.
      expect(policy.nextDelay(2, const Duration(seconds: 2)), isNull);
    });

    test('maxRetries still caps a generous maxElapsed', () {
      const policy = ExponentialBackoffRetryPolicy(
        initialDelay: Duration(seconds: 1),
        maxRetries: 2,
        maxElapsed: Duration(minutes: 10),
      );

      expect(policy.nextDelay(0, Duration.zero), const Duration(seconds: 1));
      expect(policy.nextDelay(1, const Duration(seconds: 1)), isNotNull);
      expect(policy.nextDelay(2, const Duration(seconds: 2)), isNull);
    });
  });
}
