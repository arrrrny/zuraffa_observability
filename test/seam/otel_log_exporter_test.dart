import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

import '../wait_until.dart';

/// An [http.Client] that records every request and answers [status].
final class _RecordingClient extends http.BaseClient {
  int status = 200;
  String responseBody = '{}';
  bool throwOnSend = false;
  bool closed = false;
  final List<_RecordedRequest> requests = <_RecordedRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().bytesToString();
    if (throwOnSend) throw http.ClientException('collector unreachable');
    requests.add(
      _RecordedRequest(
        request.url,
        body,
        Map<String, String>.of(request.headers),
      ),
    );
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(responseBody)),
      status,
    );
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

final class _RecordedRequest {
  _RecordedRequest(this.url, this.body, this.headers);

  final Uri url;
  final String body;
  final Map<String, String> headers;
}

/// A client whose responses the test releases one at a time, so overlapping
/// flush passes would be visible in [events].
final class _ControlledClient extends http.BaseClient {
  final List<String> events = <String>[];
  final List<_RecordedRequest> requests = <_RecordedRequest>[];
  final List<Completer<void>> _gates = <Completer<void>>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().bytesToString();
    final index = requests.length + 1;
    events.add('start:$index');
    requests.add(
      _RecordedRequest(
        request.url,
        body,
        Map<String, String>.of(request.headers),
      ),
    );
    final gate = Completer<void>();
    _gates.add(gate);
    await gate.future;
    events.add('complete:$index');
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('{}')),
      200,
    );
  }

  void release(int index) => _gates[index].complete();
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

Map<String, Object?> _decode(String body) =>
    jsonDecode(body) as Map<String, Object?>;

Map<String, Object?> _resourceLog(Map<String, Object?> payload) =>
    (payload['resourceLogs'] as List<Object?>).single as Map<String, Object?>;

Map<String, Object?> _scopeLog(Map<String, Object?> payload) =>
    (_resourceLog(payload)['scopeLogs'] as List<Object?>).single
        as Map<String, Object?>;

List<Map<String, Object?>> _logRecords(Map<String, Object?> payload) =>
    (_scopeLog(payload)['logRecords'] as List<Object?>)
        .cast<Map<String, Object?>>();

Map<String, Object?>? _attribute(Map<String, Object?> record, String key) {
  for (final attribute in record['attributes'] as List<Object?>) {
    final entry = attribute as Map<String, Object?>;
    if (entry['key'] == key) return entry['value'] as Map<String, Object?>;
  }
  return null;
}

OtelLogExporter _exporterFor(
  http.Client client, {
  Uri? endpoint,
  String? apiKey,
  String? instrumentationName,
  ZuraffaLogLevel remoteLogLevel = ZuraffaLogLevel.all,
  Duration flushInterval = const Duration(hours: 1),
  int maxBatchSize = 100,
  int maxPendingRecords = 5000,
  Duration maxBackoffInterval = const Duration(seconds: 60),
}) => OtelLogExporter(
  collectorBaseEndpoint: endpoint ?? Uri.parse('http://collector:4318'),
  serviceName: 'test-service',
  apiKey: apiKey,
  instrumentationName: instrumentationName ?? 'zuraffa-log-exporter',
  remoteLogLevel: remoteLogLevel,
  flushInterval: flushInterval,
  maxBatchSize: maxBatchSize,
  maxPendingRecords: maxPendingRecords,
  maxBackoffInterval: maxBackoffInterval,
  httpClient: client,
);

void main() {
  group('OtelLogExporter', () {
    late _RecordingClient client;
    late OtelLogExporter exporter;
    late Level previousRootLevel;

    setUp(() {
      previousRootLevel = Logger.root.level;
      Logger.root.level = Level.ALL;
      client = _RecordingClient();
      exporter = _exporterFor(client);
    });

    tearDown(() async {
      await exporter.dispose();
      Logger.root.level = previousRootLevel;
    });

    Future<void> emit(
      String message, {
      Level level = Level.WARNING,
      Object? error,
      StackTrace? stackTrace,
      String loggerName = 'test.source',
    }) async {
      Logger(loggerName).log(level, message, error, stackTrace);
      await _settle();
    }

    group('endpoint resolution', () {
      for (final (base, expected) in <(String, String)>[
        ('http://collector:4318', '/v1/logs'),
        ('http://collector:4318/', '/v1/logs'),
        ('http://collector:4318/v1/traces', '/v1/logs'),
        ('http://collector:4318/otlp', '/otlp/v1/logs'),
        ('http://collector:4318/otlp/', '/otlp/v1/logs'),
        ('http://collector:4318/otlp/v1/traces', '/otlp/v1/logs'),
      ]) {
        test('$base posts to $expected', () async {
          final own = _RecordingClient();
          final ownExporter = _exporterFor(own, endpoint: Uri.parse(base));
          addTearDown(ownExporter.dispose);

          ownExporter.start();
          await emit('hello');
          await ownExporter.flush();

          expect(own.requests.single.url.path, expected);
        });
      }
    });

    group('start', () {
      test('subscribes once even when called twice', () async {
        exporter.start();
        exporter.start();

        await emit('one');

        expect(exporter.pendingCount, 1);
      });

      test('is a no-op after dispose', () async {
        exporter.start();
        await exporter.dispose();

        exporter.start();
        await emit('after');

        expect(exporter.pendingCount, 0);
      });

      test('drops records below the configured remote level', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(
          own,
          remoteLogLevel: ZuraffaLogLevel.warning,
        );
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('info', level: Level.INFO);
        expect(ownExporter.pendingCount, 0);

        await emit('warning', level: Level.WARNING);
        expect(ownExporter.pendingCount, 1);

        await emit('severe', level: Level.SEVERE);
        expect(ownExporter.pendingCount, 2);
      });

      test('does not re-export its own warning records', () async {
        exporter.start();
        await emit('boom');
        client.status = 500;

        await exporter.flush();
        await _settle();

        // The failed batch is requeued once; the exporter's own warning must
        // not be queued on top of it.
        expect(exporter.pendingCount, 1);
      });
    });

    group('payload', () {
      test('posts one OTLP log record carrying the record', () async {
        final before = DateTime.now();
        final error = StateError('bad');
        final stackTrace = StackTrace.current;

        exporter.start();
        await emit('boom', error: error, stackTrace: stackTrace);
        await exporter.flush();

        final request = client.requests.single;
        expect(request.url.path, '/v1/logs');
        expect(request.headers['Content-Type'], 'application/json');
        expect(request.headers.containsKey('Authorization'), isFalse);

        final payload = _decode(request.body);
        final resource =
            _resourceLog(payload)['resource'] as Map<String, Object?>;
        final resourceAttributes = resource['attributes'] as List<Object?>;
        expect(
          (resourceAttributes.single as Map<String, Object?>)['key'],
          'service.name',
        );
        expect(
          ((resourceAttributes.single as Map<String, Object?>)['value']
              as Map<String, Object?>)['stringValue'],
          'test-service',
        );
        expect(_scopeLog(payload)['scope'], {'name': 'zuraffa-log-exporter'});

        final record = _logRecords(payload).single;
        final micros = int.parse(record['timeUnixNano'] as String) ~/ 1000;
        expect(micros, greaterThanOrEqualTo(before.microsecondsSinceEpoch));
        expect(
          micros,
          lessThanOrEqualTo(DateTime.now().microsecondsSinceEpoch),
        );
        expect(record['severityNumber'], 13);
        expect(record['severityText'], 'WARNING');
        expect(record['body'], {'stringValue': 'boom'});
        expect(_attribute(record, 'logger.name'), {
          'stringValue': 'test.source',
        });
        expect(_attribute(record, 'exception.message'), {
          'stringValue': error.toString(),
        });
        expect(_attribute(record, 'exception.type'), {
          'stringValue': 'StateError',
        });
        expect(_attribute(record, 'exception.stacktrace'), {
          'stringValue': stackTrace.toString(),
        });
      });

      test('omits exception attributes when the record has none', () async {
        exporter.start();
        await emit('plain');
        await exporter.flush();

        final record = _logRecords(_decode(client.requests.single.body)).single;

        expect(record['attributes'] as List<Object?>, hasLength(1));
        expect(_attribute(record, 'exception.message'), isNull);
        expect(_attribute(record, 'exception.type'), isNull);
        expect(_attribute(record, 'exception.stacktrace'), isNull);
      });

      test('uses the configured instrumentation scope name', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(own, instrumentationName: 'custom');
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('x');
        await ownExporter.flush();

        expect(_scopeLog(_decode(own.requests.single.body))['scope'], {
          'name': 'custom',
        });
      });

      test('preserves the batch order', () async {
        exporter.start();
        await emit('one');
        await emit('two');
        await emit('three');
        await exporter.flush();

        final messages = _logRecords(_decode(client.requests.single.body)).map(
          (record) => (record['body'] as Map<String, Object?>)['stringValue'],
        );

        expect(messages, ['one', 'two', 'three']);
      });
    });

    group('status handling', () {
      for (final status in <int>[200, 202]) {
        test('treats $status as a successful delivery', () async {
          client.status = status;
          exporter.start();
          await emit('ok');

          await exporter.flush();

          expect(exporter.pendingCount, 0);
          expect(exporter.consecutiveFailures, 0);
        });
      }

      test('requeues the batch on any other status', () async {
        for (final status in <int>[101, 201, 302, 500]) {
          client.status = status;
          exporter.start();
          await emit('nope');

          await exporter.flush();

          expect(exporter.pendingCount, 1, reason: 'status $status');
          expect(exporter.consecutiveFailures, 1, reason: 'status $status');

          client.status = 200;
          await exporter.flush();
          expect(exporter.pendingCount, 0, reason: 'drained after $status');
          expect(exporter.consecutiveFailures, 0, reason: 'after $status');
        }
      });

      test('logs the rejected status and body', () async {
        final records = <LogRecord>[];
        final subscription = Logger.root.onRecord.listen(records.add);
        addTearDown(subscription.cancel);
        client.status = 500;
        client.responseBody = 'boom';
        exporter.start();
        await emit('x');

        await exporter.flush();
        await _settle();

        final warning = records.firstWhere(
          (record) => record.loggerName == 'OtelLogExporter',
        );
        expect(warning.message, contains('500 - boom'));
      });

      test('logs a transport exception and requeues', () async {
        final records = <LogRecord>[];
        final subscription = Logger.root.onRecord.listen(records.add);
        addTearDown(subscription.cancel);
        client.throwOnSend = true;
        exporter.start();
        await emit('x');

        await exporter.flush();
        await _settle();

        final warning = records.firstWhere(
          (record) => record.loggerName == 'OtelLogExporter',
        );
        expect(warning.message, contains('collector unreachable'));
        expect(exporter.pendingCount, 1);
      });
    });

    group('authorization', () {
      test('sends an api key as a bearer authorization header', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(own, apiKey: 'secret-token');
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('x');
        await ownExporter.flush();

        expect(
          own.requests.single.headers['Authorization'],
          'Bearer secret-token',
        );
        expect(own.requests.single.headers['Content-Type'], 'application/json');
      });
    });

    group('severity', () {
      test('maps every level to its OTel severity number', () async {
        final levels = <Level>[
          Level.ALL,
          Level.FINEST,
          Level('BETWEEN_FINEST_FINE', 350),
          Level.FINE,
          Level('BETWEEN_FINE_INFO', 600),
          Level.INFO,
          Level('BETWEEN_INFO_WARNING', 850),
          Level.WARNING,
          Level('BETWEEN_WARNING_SEVERE', 950),
          Level.SEVERE,
          Level('BETWEEN_SEVERE_SHOUT', 1100),
          Level.SHOUT,
          Level('ABOVE_SHOUT', 1300),
        ];
        const expected = <int>[9, 1, 1, 5, 5, 9, 9, 13, 13, 17, 17, 21, 21];

        exporter.start();
        for (final level in levels) {
          await emit(level.name, level: level);
        }
        await exporter.flush();

        final byName = <String, Object?>{};
        for (final record in _logRecords(
          _decode(client.requests.single.body),
        )) {
          byName[record['severityText'] as String] = record['severityNumber'];
        }
        for (var index = 0; index < levels.length; index++) {
          expect(
            byName[levels[index].name],
            expected[index],
            reason: levels[index].name,
          );
        }
      });
    });

    group('queue cap', () {
      test('keeps exactly maxPendingRecords without dropping', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(own, maxPendingRecords: 2);
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('one');
        await emit('two');

        expect(ownExporter.pendingCount, 2);
        expect(ownExporter.droppedCount, 0);
      });

      test('drops the oldest records past the cap and counts them', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(own, maxPendingRecords: 2);
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        for (final message in ['one', 'two', 'three', 'four', 'five']) {
          await emit(message);
        }

        expect(ownExporter.pendingCount, 2);
        expect(ownExporter.droppedCount, 3);

        await ownExporter.flush();
        final messages = _logRecords(_decode(own.requests.single.body)).map(
          (record) => (record['body'] as Map<String, Object?>)['stringValue'],
        );

        expect(messages, ['four', 'five']);
      });
    });

    group('batching and backoff', () {
      test('flushes as soon as maxBatchSize records are queued', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(own, maxBatchSize: 2);
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('one');
        await emit('two');
        await waitUntil(() => own.requests.isNotEmpty);

        expect(own.requests, hasLength(1));
        expect(_logRecords(_decode(own.requests.single.body)), hasLength(2));

        await ownExporter.flush();
        expect(own.requests, hasLength(1));
      });

      test('does not flush per batch while backing off', () async {
        final own = _RecordingClient()..status = 500;
        final ownExporter = _exporterFor(own, maxBatchSize: 2);
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('one');
        await emit('two');
        await waitUntil(() => own.requests.isNotEmpty);
        await ownExporter.flush();
        final count = own.requests.length;

        await emit('three');
        await _settle();
        expect(own.requests, hasLength(count));

        await ownExporter.flush();
        expect(own.requests, hasLength(count + 1));
      });

      test('doubles the interval on each failure', () async {
        final own = _RecordingClient()..status = 500;
        final ownExporter = _exporterFor(
          own,
          maxBackoffInterval: const Duration(hours: 8),
        );
        addTearDown(ownExporter.dispose);
        ownExporter.start();
        await emit('x');

        await ownExporter.flush();
        expect(ownExporter.currentFlushInterval, const Duration(hours: 2));

        await ownExporter.flush();
        expect(ownExporter.currentFlushInterval, const Duration(hours: 4));
      });

      test('clamps the default backoff at one minute', () async {
        client.status = 500;
        exporter.start();
        await emit('x');

        await exporter.flush();

        expect(exporter.currentFlushInterval, const Duration(minutes: 1));
      });

      test('counts the records dropped inside the outage window', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(own, maxPendingRecords: 2);
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        own.status = 500;
        for (final message in ['r1', 'r2', 'r3']) {
          await emit(message);
        }
        await ownExporter.flush();
        await emit('r4');
        await ownExporter.flush();

        own.status = 200;
        await ownExporter.flush();

        final recovery = own.requests
            .expand((request) => _logRecords(_decode(request.body)))
            .firstWhere(
              (record) =>
                  _attribute(record, 'logger.name')?['stringValue'] ==
                  OtelLogExporter.healthLoggerName,
            );
        expect(
          (recovery['body'] as Map<String, Object?>)['stringValue'],
          contains(', 1 records dropped,'),
        );
      });

      test('clamps the backoff at maxBackoffInterval', () async {
        final own = _RecordingClient()..status = 500;
        final ownExporter = _exporterFor(
          own,
          flushInterval: const Duration(hours: 1),
          maxBackoffInterval: const Duration(minutes: 90),
        );
        addTearDown(ownExporter.dispose);
        ownExporter.start();
        await emit('x');

        await ownExporter.flush();
        expect(ownExporter.currentFlushInterval, const Duration(minutes: 90));

        await ownExporter.flush();
        expect(ownExporter.currentFlushInterval, const Duration(minutes: 90));
      });

      test('resets the interval after a successful flush', () async {
        final own = _RecordingClient()..status = 500;
        final ownExporter = _exporterFor(
          own,
          maxBackoffInterval: const Duration(hours: 8),
        );
        addTearDown(ownExporter.dispose);
        ownExporter.start();
        await emit('x');
        await ownExporter.flush();
        expect(ownExporter.currentFlushInterval, const Duration(hours: 2));

        own.status = 200;
        await ownExporter.flush();
        expect(ownExporter.currentFlushInterval, const Duration(hours: 1));
      });

      test('does not retry a failed pass in the same flush', () async {
        client.status = 500;
        exporter.start();
        await emit('x');

        await exporter.flush();

        expect(client.requests, hasLength(1));
      });

      test('adds no recovery record when there was no outage', () async {
        exporter.start();
        await emit('x');

        await exporter.flush();

        expect(client.requests, hasLength(1));
        expect(_logRecords(_decode(client.requests.single.body)), hasLength(1));
      });

      test('ships exactly one recovery record after an outage', () async {
        exporter.start();
        client.status = 500;
        await emit('lost');
        await exporter.flush();

        client.status = 200;
        await exporter.flush();

        expect(exporter.pendingCount, 0);
        expect(exporter.consecutiveFailures, 0);
        final records = client.requests
            .expand((request) => _logRecords(_decode(request.body)))
            .toList();
        final recovery = records
            .where(
              (record) =>
                  _attribute(record, 'logger.name')?['stringValue'] ==
                  OtelLogExporter.healthLoggerName,
            )
            .toList();
        expect(recovery, hasLength(1));
        expect(recovery.single['severityText'], 'WARNING');
        expect(recovery.single['severityNumber'], 13);
        final body =
            (recovery.single['body'] as Map<String, Object?>)['stringValue']
                as String;
        expect(
          body,
          matches(
            RegExp(
              r'^Log export recovered after 1 failed flush\(es\), '
              r'0 records dropped, window .+→.+$',
            ),
          ),
        );

        final count = client.requests.length;
        await exporter.flush();
        expect(client.requests.length, count);
      });
    });

    group('flush serialization', () {
      test('chains a second flush behind the active pass', () async {
        final controlled = _ControlledClient();
        final ownExporter = _exporterFor(controlled);
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('first');
        final first = ownExporter.flush();
        await _settle();

        await emit('second');
        final second = ownExporter.flush();
        await _settle();

        expect(controlled.requests, hasLength(1));
        controlled.release(0);
        await waitUntil(() => controlled.events.length >= 3);

        expect(controlled.events.take(3), ['start:1', 'complete:1', 'start:2']);

        controlled.release(1);
        await first;
        await second;
      });
    });

    group('flush timer', () {
      test('exports on the timer and reschedules itself', () async {
        final own = _RecordingClient();
        final ownExporter = _exporterFor(
          own,
          flushInterval: const Duration(milliseconds: 10),
        );
        addTearDown(ownExporter.dispose);
        ownExporter.start();

        await emit('one');
        await waitUntil(() => own.requests.isNotEmpty);
        expect(own.requests, hasLength(1));

        await emit('two');
        await waitUntil(() => own.requests.length == 2);
        expect(own.requests, hasLength(2));
      });
    });

    group('state', () {
      test('starts empty with the configured interval', () {
        expect(exporter.pendingCount, 0);
        expect(exporter.droppedCount, 0);
        expect(exporter.consecutiveFailures, 0);
        expect(exporter.currentFlushInterval, const Duration(hours: 1));
      });

      test('dispose ships the remaining queue', () async {
        exporter.start();
        await emit('last');

        await exporter.dispose();

        expect(client.requests, hasLength(1));
        expect(_logRecords(_decode(client.requests.single.body)), hasLength(1));
      });

      test('dispose leaves a caller-injected http client open', () async {
        await exporter.dispose();

        expect(
          client.closed,
          isFalse,
          reason: 'the exporter does not own an injected client',
        );
      });
    });

    group('typed transport arms (issue #30)', () {
      test(
        'requeues the batch and doubles the backoff on a transport exception',
        () async {
          final own = _RecordingClient()..throwOnSend = true;
          final ownExporter = _exporterFor(
            own,
            maxBackoffInterval: const Duration(hours: 8),
          );
          addTearDown(ownExporter.dispose);
          ownExporter.start();
          await emit('x');

          final before = ownExporter.currentFlushInterval;
          await ownExporter.flush();

          expect(ownExporter.pendingCount, 1, reason: 'batch kept for retry');
          expect(ownExporter.consecutiveFailures, 1);
          expect(ownExporter.currentFlushInterval, before * 2);
        },
      );
    });
  });
}
