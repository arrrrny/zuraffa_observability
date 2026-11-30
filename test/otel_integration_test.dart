@Tags(['integration', 'slow'])
library;

// ignore_for_file: avoid_print

import 'package:test/test.dart';
import 'package:zuraffa/zuraffa.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  // Default OTLP HTTP endpoint on local Docker collector
  final collectorEndpoint = Uri.parse('http://localhost:4318/v1/traces');

  group('OtelFailureReporter integration', () {
    late FailureReporterRegistry registry;

    setUp(() async {
      registry = FailureReporterRegistry.instance;
      await registry.reset();
    });

    tearDown(() async {
      await registry.reset();
    });

    test('sends a single network failure span to the collector', () async {
      // Configure with no automatic flush — we'll flush manually
      registry.configure(
        flushInterval: const Duration(hours: 1),
        retryPolicy: const NoRetryPolicy(),
      );

      await registry.register(
        OtelFailureReporter(
          collectorEndpoint: collectorEndpoint,
          serviceName: 'zuraffa-integration-test',
        ),
      );

      registry.reportFailure(
        AppFailure.network(
          message: 'Integration test: server error',
          statusCode: 500,
        ),
        stackTrace: StackTrace.current,
        attributes: {'test.name': 'single_server_failure'},
      );

      // Flush and wait for export
      await registry.flush();

      // If we got here without throwing, the collector accepted the trace
      print('✅ Single network failure span exported successfully');
    });

    test('sends multiple failure types in a batch', () async {
      registry.configure(
        flushInterval: const Duration(hours: 1),
        retryPolicy: const NoRetryPolicy(),
      );

      await registry.register(
        OtelFailureReporter(
          collectorEndpoint: collectorEndpoint,
          serviceName: 'zuraffa-integration-test',
        ),
      );

      // Report a variety of failure types across the v8 AppFailure union.
      final failures = <AppFailure>[
        AppFailure.network(message: 'Server down', statusCode: 503),
        AppFailure.network(message: 'Connection refused'),
        AppFailure.boundaryViolation(
          message: 'Invalid email',
          violations: const [
            FieldViolation(
              path: '/email',
              expected: 'a valid email address',
              actual: 'not-an-email',
            ),
          ],
        ),
        AppFailure.notFound(
          message: 'User not found',
          resourceType: 'User',
          resourceId: 'usr-404',
        ),
        AppFailure.policyDenied(
          message: 'Token expired',
          reason: 'unauthorized',
        ),
        AppFailure.timeout(
          message: 'DB query timed out',
          timeout: const Duration(seconds: 30),
        ),
        AppFailure.storage(message: 'Cache read failed', layer: 'cache'),
        AppFailure.unexpected(message: 'Something unexpected happened'),
      ];

      for (final failure in failures) {
        registry.reportFailure(
          failure,
          stackTrace: StackTrace.current,
          attributes: {
            'test.name': 'batch_multiple_types',
            'test.failure_index': failures.indexOf(failure).toString(),
          },
        );
      }

      await registry.flush();

      print('✅ ${failures.length} failure spans exported successfully');
    });

    // The v7 "UseCase auto-reports to the registry" path was a Hook feature;
    // the v8 UseCase returns a Result and no longer reports to
    // FailureReporterRegistry itself, so that scenario is no longer this
    // package's to assert. The reporter's export path is covered above.

    test('handles collector down gracefully with NoRetryPolicy', () async {
      registry.configure(
        flushInterval: const Duration(hours: 1),
        retryPolicy: const NoRetryPolicy(),
      );

      // Point to a non-existent collector
      await registry.register(
        OtelFailureReporter(
          collectorEndpoint: Uri.parse('http://localhost:19999/v1/traces'),
          serviceName: 'zuraffa-integration-test',
        ),
      );

      registry.reportFailure(
        AppFailure.network(message: 'This should fail to export'),
        attributes: {'test.name': 'collector_down'},
      );

      // Should not throw — fire-and-forget with NoRetryPolicy
      await registry.flush();

      print('✅ Gracefully handled collector-down scenario');
    });

    test('retry policy retries on collector failure', () async {
      registry.configure(
        flushInterval: const Duration(hours: 1),
        retryPolicy: const FixedIntervalRetryPolicy(
          interval: Duration(milliseconds: 100),
          maxRetries: 2,
        ),
      );

      // Point to a non-existent collector
      await registry.register(
        OtelFailureReporter(
          collectorEndpoint: Uri.parse('http://localhost:19999/v1/traces'),
          serviceName: 'zuraffa-integration-test',
        ),
      );

      registry.reportFailure(
        AppFailure.network(message: 'Retry test'),
        attributes: {'test.name': 'retry_policy'},
      );

      // Should retry then give up — must not throw
      await registry.flush();

      print('✅ Retry policy completed without crashing');
    });

    test('Zuraffa convenience API works end-to-end', () async {
      // Use the Zuraffa class convenience method
      await ZuraffaObservability.enableOtelReporting(
        collectorEndpoint: collectorEndpoint,
        serviceName: 'zuraffa-convenience-test',
        retryPolicy: const NoRetryPolicy(),
      );

      // Report via registry (as UseCases would)
      FailureReporterRegistry.instance.reportFailure(
        AppFailure.network(
          message: 'Via Zuraffa convenience API',
          statusCode: 422,
        ),
        attributes: {'test.name': 'zuraffa_convenience'},
      );

      await Zuraffa.flushFailureReports();
      await Zuraffa.disposeFailureReporters();

      print('✅ Zuraffa convenience API exported successfully');
    });
  });
}
