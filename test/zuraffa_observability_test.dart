import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  test('the barrel exposes the OTel telemetry middleware', () {
    final middleware = OtelTelemetryMiddleware<String, int>(
      exporter: InMemoryTelemetrySpanExporter(),
    );

    expect(middleware, isA<ZfaMiddleware<String, int>>());
  });
}
