import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

/// An [http.Client] that records whether it was closed.
final class _RecordingClient extends http.BaseClient {
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 200);

  @override
  void close() {
    closed = true;
    super.close();
  }
}

void main() {
  group('OtelLogExporter', () {
    test('dispose leaves a caller-injected http client open', () async {
      final client = _RecordingClient();
      final exporter = OtelLogExporter(
        collectorBaseEndpoint: Uri.parse('http://127.0.0.1:4318'),
        serviceName: 'test-service',
        httpClient: client,
      );

      await exporter.dispose();

      expect(
        client.closed,
        isFalse,
        reason: 'the exporter does not own an injected client',
      );
    });
  });
}
