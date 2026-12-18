import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

import 'wait_until.dart';

final class _RecordedRequest {
  _RecordedRequest(this.url, this.body, this.headers);

  final Uri url;
  final String body;
  final Map<String, String> headers;
}

/// An HTTP client that records every OTLP request and answers [status].
final class _RecordingClient extends http.BaseClient {
  int status = 200;

  /// Status answering the metrics signal only; falls back to [status].
  int? metricsStatus;
  String responseBody = '{}';
  bool throwOnSend = false;
  final List<_RecordedRequest> requests = <_RecordedRequest>[];
  bool closed = false;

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
    final answer = request.url.path == '/v1/metrics'
        ? metricsStatus ?? status
        : status;
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(responseBody)),
      answer,
    );
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

/// An HTTP client whose requests stay pending until [gate] completes.
final class _GatedClient extends http.BaseClient {
  final Completer<void> gate = Completer<void>();
  final List<Uri> requests = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request.url);
    await gate.future;
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('{}')),
      200,
    );
  }
}

/// An HTTP client that accepts a request and never answers it.
final class _HangingClient extends http.BaseClient {
  int calls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    calls++;
    return Completer<http.StreamedResponse>().future;
  }
}

Map<String, Object?> _firstSpan(String body) {
  final decoded = jsonDecode(body) as Map<String, Object?>;
  final resourceSpans = decoded['resourceSpans'] as List<Object?>;
  final scopeSpans =
      (resourceSpans.single as Map<String, Object?>)['scopeSpans']
          as List<Object?>;
  final spans =
      (scopeSpans.single as Map<String, Object?>)['spans'] as List<Object?>;
  return spans.first as Map<String, Object?>;
}

List<Map<String, Object?>> _spans(String body) {
  final decoded = jsonDecode(body) as Map<String, Object?>;
  final resourceSpans = decoded['resourceSpans'] as List<Object?>;
  final scopeSpans =
      (resourceSpans.single as Map<String, Object?>)['scopeSpans']
          as List<Object?>;
  return ((scopeSpans.single as Map<String, Object?>)['spans'] as List<Object?>)
      .cast<Map<String, Object?>>();
}

TelemetrySpan _span(
  String operation, {
  Duration age = Duration.zero,
  TelemetrySpan? parent,
  bool ended = true,
  Map<String, String> attributes = const <String, String>{},
}) {
  final span = TelemetrySpan(
    operation: operation,
    parent: parent,
    attributes: attributes,
    startTime: DateTime.now().subtract(age),
  );
  if (ended) span.end();
  return span;
}

List<Map<String, Object?>> _metricList(String body) {
  final decoded = jsonDecode(body) as Map<String, Object?>;
  final resourceMetrics =
      (decoded['resourceMetrics'] as List<Object?>).single
          as Map<String, Object?>;
  final scopeMetrics =
      (resourceMetrics['scopeMetrics'] as List<Object?>).single
          as Map<String, Object?>;
  return (scopeMetrics['metrics'] as List<Object?>)
      .cast<Map<String, Object?>>();
}

Map<String, Object?> _dataPoint(Map<String, Object?> metric) =>
    ((metric['sum'] as Map<String, Object?>)['dataPoints'] as List<Object?>)
            .single
        as Map<String, Object?>;

void main() {
  group('OtlpTelemetryExporter', () {
    late _RecordingClient client;
    late OtlpTelemetryExporter exporter;

    setUp(() {
      client = _RecordingClient();
      exporter = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        httpClient: client,
      );
    });

    test('exports spans with causal ids and a duration metric', () async {
      final root = TelemetrySpan(operation: 'price.hydrate');
      final child = TelemetrySpan(operation: 'transport.fetch', parent: root);
      root.end();
      child.end();

      exporter.export(root);
      exporter.export(child);
      await exporter.flush();

      expect(client.requests, hasLength(2));
      expect(client.requests[0].url.path, '/v1/traces');
      expect(client.requests[1].url.path, '/v1/metrics');

      final spans = _spans(client.requests[0].body);
      expect(spans, hasLength(2));
      expect(spans[0]['traceId'], spans[1]['traceId']);
      expect(spans[0]['traceId'] as String, hasLength(32));
      expect(spans[1]['parentSpanId'], spans[0]['spanId']);
      expect(spans[0]['parentSpanId'], isNull);
      final attributes = (spans[0]['attributes'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(attributes.map((a) => a['key']), contains('span.duration_ms'));

      final metrics =
          (jsonDecode(client.requests[1].body)
                  as Map<String, Object?>)['resourceMetrics']
              as List<Object?>;
      final scopeMetrics =
          ((metrics.single as Map<String, Object?>)['scopeMetrics']
                      as List<Object?>)
                  .single
              as Map<String, Object?>;
      final metricList = (scopeMetrics['metrics'] as List<Object?>)
          .cast<Map<String, Object?>>();
      // One delta sum per operation in the batch.
      expect(metricList, hasLength(2));
      expect(metricList.map((m) => m['name']).toSet(), <String>{
        'telemetry.span.duration',
      });
      for (final metric in metricList) {
        final dataPoints =
            ((metric['sum'] as Map<String, Object?>)['dataPoints']
                as List<Object?>);
        expect(dataPoints, hasLength(1));
      }
    });

    test('a failed export keeps the batch for the next flush', () async {
      client.status = 500;
      final span = TelemetrySpan(operation: 'price.hydrate')..end();
      exporter.export(span);

      await exporter.flush();
      expect(exporter.pendingCount, 1);

      client.status = 200;
      await exporter.flush();
      expect(exporter.pendingCount, 0);
      expect(
        client.requests.where((r) => r.url.path == '/v1/traces'),
        hasLength(2),
      );
    });

    test('bounds the pending queue, dropping the oldest spans', () async {
      final bounded = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        maxPendingSpans: 1,
        httpClient: client,
      );
      bounded.export(TelemetrySpan(operation: 'first')..end());
      bounded.export(TelemetrySpan(operation: 'second')..end());

      expect(bounded.pendingCount, 1);
      expect(bounded.droppedCount, 1);
      await bounded.flush();
      final spans = _spans(client.requests.first.body);
      expect(spans.single['name'], 'second');
    });

    test('an empty flush does not wedge the next flush', () async {
      // The pass completes synchronously here; storing its finished future
      // made every later flush a no-op.
      await exporter.flush();
      exporter.export(TelemetrySpan(operation: 'late')..end());
      await exporter.flush();

      expect(client.requests, isNotEmpty);
      expect(_firstSpan(client.requests.first.body)['name'], 'late');
    });

    test('an export during the final flush is refused, not lost', () async {
      final gated = _GatedClient();
      final gatedExporter = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        httpClient: gated,
      );
      gatedExporter.export(TelemetrySpan(operation: 'first')..end());

      final disposing = gatedExporter.dispose();
      gatedExporter.export(TelemetrySpan(operation: 'second')..end());
      expect(gatedExporter.pendingCount, 0);

      gated.gate.complete();
      await disposing;
      expect(gated.requests.map((url) => url.path), <String>[
        '/v1/traces',
        '/v1/metrics',
      ]);
    });

    test('a silent collector times out and keeps the batch', () async {
      final hanging = _HangingClient();
      final timed = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        requestTimeout: const Duration(milliseconds: 20),
        httpClient: hanging,
      );
      timed.export(TelemetrySpan(operation: 'slow')..end());

      await timed.flush();

      expect(hanging.calls, 2, reason: 'traces and metrics both timed out');
      expect(timed.pendingCount, 1, reason: 'the batch is retried, not lost');
    });

    test('span identity is random, non-zero and shared by its tree', () {
      final first = TelemetrySpan(operation: 'first');
      final second = TelemetrySpan(operation: 'second');
      final child = TelemetrySpan(operation: 'child', parent: first);
      final hex = RegExp('^[0-9a-f]+\$');
      final zero = matches(RegExp('^0+\$'));

      expect(first.spanId, hasLength(16));
      expect(first.spanId, matches(hex));
      expect(first.spanId, isNot(zero));
      expect(first.spanId, isNot(second.spanId));

      expect(first.traceId, hasLength(32));
      expect(first.traceId, matches(hex));
      expect(first.traceId, isNot(zero));
      expect(first.traceId, isNot(second.traceId));

      expect(child.traceId, first.traceId);
      expect(child.spanId, isNot(first.spanId));
      expect(child.parentSpanId, first.spanId);
    });

    test('dispose leaves a caller-injected client open', () async {
      await exporter.dispose();

      expect(exporter.isDisposed, isTrue);
      expect(client.closed, isFalse);
    });

    test('a base endpoint already carrying a signal is re-rooted', () async {
      final rooted = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318/v1/traces'),
        serviceName: 'zik_zak',
        httpClient: client,
      );
      final span = TelemetrySpan(operation: 'price.hydrate')..end();
      rooted.export(span);
      await rooted.flush();

      expect(client.requests.map((r) => r.url.path), <String>[
        '/v1/traces',
        '/v1/metrics',
      ]);
      expect(_firstSpan(client.requests.first.body)['name'], 'price.hydrate');
    });

    test('exports span identity, timing, attributes and status', () async {
      final start = DateTime.utc(2026, 1, 2, 3, 4, 5);
      final parent = TelemetrySpan(operation: 'parent', startTime: start);
      final child = TelemetrySpan(
        operation: 'child',
        parent: parent,
        startTime: start,
        attributes: <String, String>{'a': 'b'},
      );
      parent.end();
      child.end();

      exporter.export(parent);
      exporter.export(child);
      await exporter.flush();

      final traceRequest = client.requests.firstWhere(
        (request) => request.url.path == '/v1/traces',
      );
      expect(traceRequest.headers['Content-Type'], 'application/json');
      expect(traceRequest.headers.containsKey('Authorization'), isFalse);
      final spans = _spans(traceRequest.body);
      expect(spans, hasLength(2));
      expect(spans[0].containsKey('parentSpanId'), isFalse);

      final record = spans[1];
      expect(record['traceId'], child.traceId);
      expect(record['spanId'], child.spanId);
      expect(record['parentSpanId'], parent.spanId);
      expect(record['name'], 'child');
      expect(record['kind'], 1);
      expect(
        record['startTimeUnixNano'],
        '${start.microsecondsSinceEpoch * 1000}',
      );
      expect(
        record['endTimeUnixNano'],
        '${child.endTime!.microsecondsSinceEpoch * 1000}',
      );
      expect(record['status'], <String, Object?>{'code': 0});

      final attributes = (record['attributes'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(attributes.first, <String, Object?>{
        'key': 'a',
        'value': <String, Object?>{'stringValue': 'b'},
      });
      final duration = attributes.firstWhere(
        (attribute) => attribute['key'] == 'span.duration_ms',
      );
      expect(
        (duration['value'] as Map<String, Object?>)['doubleValue'],
        closeTo(child.duration!.inMicroseconds / 1000, 1),
      );
    });

    test('an open span exports its start as end and a zero duration', () async {
      final start = DateTime.utc(2026, 1, 2, 3, 4, 5);
      final open = TelemetrySpan(operation: 'open', startTime: start);

      exporter.export(open);
      await exporter.flush();

      expect(client.requests.map((request) => request.url.path), [
        '/v1/traces',
      ]);
      final record = _spans(client.requests.single.body).single;
      expect(
        record['endTimeUnixNano'],
        '${start.microsecondsSinceEpoch * 1000}',
      );
      final attributes = (record['attributes'] as List<Object?>)
          .cast<Map<String, Object?>>();
      final duration = attributes.firstWhere(
        (attribute) => attribute['key'] == 'span.duration_ms',
      );
      expect((duration['value'] as Map<String, Object?>)['doubleValue'], 0);
    });

    test('aggregates one delta sum per operation', () async {
      exporter.export(_span('op', age: const Duration(milliseconds: 100)));
      exporter.export(_span('op', age: const Duration(milliseconds: 200)));
      exporter.export(_span('other', age: const Duration(milliseconds: 50)));
      await exporter.flush();

      final metricsRequest = client.requests.firstWhere(
        (request) => request.url.path == '/v1/metrics',
      );
      final metrics = _metricList(metricsRequest.body);
      expect(metrics, hasLength(2));
      for (final metric in metrics) {
        expect(metric['name'], 'telemetry.span.duration');
        expect(metric['unit'], 'ms');
        final sum = metric['sum'] as Map<String, Object?>;
        expect(sum['aggregationTemporality'], 1);
        expect(sum['isMonotonic'], isFalse);
      }

      Map<String, Object?> pointFor(String operation) => _dataPoint(
        metrics.firstWhere((metric) {
          final attributes = (_dataPoint(metric)['attributes'] as List<Object?>)
              .cast<Map<String, Object?>>();
          return (attributes.single['value']
                  as Map<String, Object?>)['stringValue'] ==
              operation;
        }),
      );

      final point = pointFor('op');
      // The batch's two `op` spans sum to 300 ms; the tight tolerance fails
      // when aggregation keeps only one of them (100 or 200 ms).
      expect(point['asDouble'], closeTo(300, 5));
      expect(pointFor('other')['asDouble'], closeTo(50, 5));
      expect(
        int.parse(point['timeUnixNano'] as String),
        closeTo(
          DateTime.now().microsecondsSinceEpoch * 1000,
          const Duration(minutes: 1).inMicroseconds * 1000,
        ),
      );
    });

    test('only 2xx statuses count as delivered', () async {
      for (final (status, delivered) in <(int, bool)>[
        (199, false),
        (200, true),
        (201, true),
        (250, true),
        (299, true),
        (300, false),
      ]) {
        client.status = status;
        exporter.export(_span('op'));
        await exporter.flush();
        expect(
          exporter.pendingCount,
          delivered ? 0 : 1,
          reason: 'status $status',
        );
        if (!delivered) {
          client.status = 200;
          await exporter.flush();
          expect(exporter.pendingCount, 0, reason: 'drained after $status');
        }
      }
    });

    test('a metrics failure keeps the batch', () async {
      client.metricsStatus = 500;
      exporter.export(_span('op'));

      await exporter.flush();

      expect(exporter.pendingCount, 1);
    });

    test('logs a rejected status and body', () async {
      final records = <LogRecord>[];
      final subscription = Logger.root.onRecord.listen(records.add);
      addTearDown(subscription.cancel);
      client.status = 500;
      client.responseBody = 'boom';

      exporter.export(_span('op'));
      await exporter.flush();
      await Future<void>.delayed(Duration.zero);

      final warnings = records
          .where((record) => record.loggerName == 'OtlpTelemetryExporter')
          .toList();
      expect(warnings, hasLength(2));
      expect(warnings.first.message, contains('500 - boom'));
      expect(warnings.first.message, contains('/v1/traces'));
    });

    test('logs a transport exception and keeps the batch', () async {
      final records = <LogRecord>[];
      final subscription = Logger.root.onRecord.listen(records.add);
      addTearDown(subscription.cancel);
      client.throwOnSend = true;

      exporter.export(_span('op'));
      await exporter.flush();
      await Future<void>.delayed(Duration.zero);

      final warning = records.firstWhere(
        (record) => record.loggerName == 'OtlpTelemetryExporter',
      );
      expect(warning.message, contains('collector unreachable'));
      expect(exporter.pendingCount, 1);
    });

    test('sends an api key as a bearer authorization header', () async {
      final keyed = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        apiKey: 'secret-token',
        httpClient: client,
      );
      addTearDown(keyed.dispose);
      keyed.export(_span('op'));

      await keyed.flush();

      expect(client.requests, hasLength(2));
      for (final request in client.requests) {
        expect(request.headers['Authorization'], 'Bearer secret-token');
        expect(request.headers['Content-Type'], 'application/json');
      }
    });

    test('flushes when the batch reaches maxBatchSize', () async {
      final batched = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        maxBatchSize: 2,
        httpClient: client,
      );
      addTearDown(batched.dispose);

      batched.export(_span('one'));
      expect(client.requests, isEmpty);

      batched.export(_span('two'));
      await waitUntil(() => client.requests.isNotEmpty);

      expect(client.requests.map((request) => request.url.path), [
        '/v1/traces',
        '/v1/metrics',
      ]);
    });

    test('dispose is idempotent', () async {
      // A failed delivery keeps the batch pending, so a second dispose that
      // skipped the disposed guard would flush it again: this pins ONE flush.
      client.status = 500;
      exporter.export(_span('op'));

      await exporter.dispose();
      await exporter.dispose();

      expect(exporter.isDisposed, isTrue);
      expect(client.requests.map((request) => request.url.path), [
        '/v1/traces',
        '/v1/metrics',
      ]);
      expect(client.closed, isFalse);
    });
  });
}
