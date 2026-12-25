import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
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

/// Paired tests for lib/src/seam/otlp_incident_bundle_exporter.dart (issue #30).
///
/// The refactor replaced the bare catch in `upload` with typed clauses
/// (`TimeoutException`, `http.ClientException`, `on Object`). An unreachable
/// collector must answer `false` and not throw (best-effort delivery on the
/// crash path).
void main() {
  group('OtlpIncidentBundleExporter typed transport arm (issue #30)', () {
    test(
      'returns false and does not throw when the collector is unreachable',
      () async {
        final exporter = OtlpIncidentBundleExporter(
          collectorBaseEndpoint: Uri.parse('http://collector:4318'),
          serviceName: 'test',
          httpClient: _UnreachableClient(),
        );
        addTearDown(exporter.dispose);

        final bundle = ZfaIncidentBundleMockData.single();
        final delivered = await exporter.upload(bundle); // must not throw

        expect(delivered, isFalse);
      },
    );
  });
}
