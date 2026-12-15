import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _RecordedRequest {
  _RecordedRequest(this.url, this.body);

  final Uri url;
  final String body;
}

/// An HTTP client that records every OTLP request and answers [status].
final class _RecordingClient extends http.BaseClient {
  int status = 200;
  final List<_RecordedRequest> requests = <_RecordedRequest>[];
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().bytesToString();
    requests.add(_RecordedRequest(request.url, body));
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('{}')),
      status,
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
  });
}
