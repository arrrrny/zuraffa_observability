@Tags(['integration', 'slow'])
library;

// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('OtelFailureReporter integration', () {
    late FailureReporterRegistry registry;
    late ZuraffaObservability observability;
    // Nullable, not `late`: if setUp throws after OTel.reset() the teardown
    // must not mask that failure with a LateInitializationError.
    _IsolatedCollector? collector;
    late Uri collectorEndpoint;

    setUp(() async {
      registry = FailureReporterRegistry.instance;
      await registry.reset();
      // dartastic keeps one global SDK: reset between tests so each one boots
      // its own provider against this test's isolated collector.
      await OTel.reset();
      final started = await _IsolatedCollector.start();
      collector = started;
      collectorEndpoint = started.tracesEndpoint;
      observability = ZuraffaObservability(failureRegistry: registry);
    });

    tearDown(() async {
      // Drop the SDK first: the registry's dispose flushes it, and a pending
      // batch from the deliberately-dead-collector tests would otherwise log a
      // connection-refused export during teardown.
      await OTel.reset();
      await registry.reset();
      await collector?.close();
    });

    test(
      'targets an isolated local collector, never the shared host collector',
      () {
        // localhost:4318 is the shared host collector: it relays everything it
        // receives to the production SigNoz instance, where synthetic spans are
        // indistinguishable from real telemetry. tracesEndpoint is built from
        // the collector's own loopback bind, so the port is the only part of
        // the endpoint that can drift.
        expect(
          collectorEndpoint.port,
          isNot(4318),
          reason: 'the shared host collector relays to production SigNoz',
        );
      },
    );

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

      await _forceExport(registry);

      expect(collector!.exports, isNotEmpty);
      expect(collector!.paths, everyElement('/v1/traces'));
      expect(
        collector!.payloadText,
        contains('zuraffa-integration-test'),
        reason: 'the span carries the service.name resource attribute',
      );
      expect(collector!.payloadText, contains('failure.NetworkFailure'));
      expect(
        collector!.payloadText,
        contains('Integration test: server error'),
      );
      print('✅ Single network failure span exported to the isolated collector');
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
          violations: const [],
        ),
        AppFailure.notFound(message: 'User not found'),
        AppFailure.policyDenied(message: 'Token expired', code: 'unauthorized'),
        AppFailure.timeout(message: 'DB query timed out'),
        AppFailure.storage(message: 'Cache read failed'),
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

      await _forceExport(registry);

      expect(collector!.exports, isNotEmpty);
      for (final failure in failures) {
        expect(
          collector!.payloadText,
          contains(failure.message),
          reason: '${failure.runtimeType} was exported',
        );
      }
      print(
        '✅ ${failures.length} failure spans exported to the isolated collector',
      );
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

      // Point to a port nothing listens on.
      final deadEndpoint = Uri.parse(
        'http://127.0.0.1:${await _unusedPort()}/v1/traces',
      );
      await registry.register(
        OtelFailureReporter(
          collectorEndpoint: deadEndpoint,
          serviceName: 'zuraffa-integration-test',
        ),
      );

      registry.reportFailure(
        AppFailure.network(message: 'This should fail to export'),
        attributes: {'test.name': 'collector_down'},
      );

      // Should not throw — fire-and-forget with NoRetryPolicy
      await registry.flush();

      expect(
        collector!.exports,
        isEmpty,
        reason: 'a dead collector endpoint must not fall back to the live one',
      );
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

      // Point to a port nothing listens on.
      final deadEndpoint = Uri.parse(
        'http://127.0.0.1:${await _unusedPort()}/v1/traces',
      );
      await registry.register(
        OtelFailureReporter(
          collectorEndpoint: deadEndpoint,
          serviceName: 'zuraffa-integration-test',
        ),
      );

      registry.reportFailure(
        AppFailure.network(message: 'Retry test'),
        attributes: {'test.name': 'retry_policy'},
      );

      // Should retry then give up — must not throw
      await registry.flush();

      expect(collector!.exports, isEmpty);
      print('✅ Retry policy completed without crashing');
    });

    test('Zuraffa convenience API works end-to-end', () async {
      // Use the observability facade convenience method
      await observability.enableOtelReporting(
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

      await observability.flushFailureReports();
      await observability.disposeFailureReporters();

      expect(collector!.exports, isNotEmpty);
      expect(collector!.payloadText, contains('zuraffa-convenience-test'));
      expect(collector!.payloadText, contains('Via Zuraffa convenience API'));
      print('✅ Zuraffa convenience API exported to the isolated collector');
    });
  });
}

/// Flushes the registry queue and then the SDK's batch span processor, so an
/// assertion never races the batch export.
Future<void> _forceExport(FailureReporterRegistry registry) async {
  await registry.flush();
  await OTel.tracerProvider().forceFlush();
}

/// An ephemeral loopback port with nothing listening on it.
///
/// The bind-close-reuse window is a race this suite accepts: another process
/// can take the port between the close and the reporter's connect. The
/// assertions that use it target the isolated collector (which must receive
/// nothing), not the dead endpoint, so a port that turns out live would only
/// weaken the negative check, never fail a passing test. Holding the socket
/// open instead would make the port accept TCP connections and change the
/// scenario from "collector down" to "collector silent".
Future<int> _unusedPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

/// An isolated, in-process OTLP/HTTP collector.
///
/// It binds an ephemeral loopback port, records every exported request and
/// answers 200. The integration suite talks to THIS collector only, so no
/// synthetic span can reach the shared host collector on `localhost:4318`
/// (which relays everything to the production SigNoz instance).
class _IsolatedCollector {
  _IsolatedCollector._(this._server);

  final HttpServer _server;
  final List<_CapturedExport> exports = <_CapturedExport>[];

  static Future<_IsolatedCollector> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final collector = _IsolatedCollector._(server);
    server.listen(collector._handle, onError: (_) {});
    return collector;
  }

  Uri get tracesEndpoint =>
      Uri.parse('http://127.0.0.1:${_server.port}/v1/traces');

  Iterable<String> get paths => exports.map((export) => export.path);

  /// Every exported payload decoded as text. OTLP protobuf carries span
  /// names, resource attributes and failure messages verbatim, so content
  /// assertions are plain `contains` checks.
  String get payloadText => exports
      .map((export) => utf8.decode(export.body, allowMalformed: true))
      .join('\n');

  Future<void> _handle(HttpRequest request) async {
    try {
      final body = await request.fold<List<int>>(
        <int>[],
        (bytes, chunk) => bytes..addAll(chunk),
      );
      exports.add(_CapturedExport(request.uri.path, body));
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.contentType = ContentType(
        'application',
        'x-protobuf',
      );
    } finally {
      // A client that disconnected mid-body, or a force-closed server during
      // teardown, must not surface as an unhandled async error attributed to
      // an unrelated test.
      try {
        await request.response.close();
      } catch (_) {
        // The response is already gone; nothing left to flush.
      }
    }
  }

  Future<void> close() => _server.close(force: true);
}

class _CapturedExport {
  _CapturedExport(this.path, this.body);

  final String path;
  final List<int> body;
}
