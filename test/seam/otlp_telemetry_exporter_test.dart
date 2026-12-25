import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

/// A client that fails every send with a ClientException (transport error),
/// driving the exporter's typed `on http.ClientException` / `on Object` arms.
final class _UnreachableClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      throw http.ClientException('collector unreachable');

  @override
  void close() {}
}

/// Paired tests for lib/src/seam/otlp_telemetry_exporter.dart (issue #30).
///
/// The refactor replaced the bare catch in `_post` with typed clauses
/// (`TimeoutException`, `http.ClientException`, `on Object`). A failed export
/// must not throw and must keep the batch for the next attempt instead of
/// dropping the evidence.
void main() {
  group('OtlpTelemetryExporter typed transport arm (issue #30)', () {
    test('keeps the batch pending when the collector is unreachable', () async {
      final exporter = OtlpTelemetryExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'test',
        httpClient: _UnreachableClient(),
      );
      addTearDown(exporter.dispose);

      exporter.export(TelemetrySpan(operation: 'op.a')..end());
      await exporter.flush(); // must not throw

      expect(
        exporter.pendingCount,
        1,
        reason: 'evidence kept for the next attempt, not dropped',
      );
    });
  });
}
