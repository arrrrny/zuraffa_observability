import 'package:test/test.dart';
import 'package:zuraffa/zuraffa.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('InMemoryTelemetrySpanExporter', () {
    test('captures ended spans and filters by operation', () {
      final exporter = InMemoryTelemetrySpanExporter();
      final root = TelemetrySpan(operation: 'root');

      final a = TelemetrySpan(operation: 'price.hydrate', parent: root);
      final b = TelemetrySpan(operation: 'price.patch.commit', parent: root);
      final c = TelemetrySpan(operation: 'price.hydrate', parent: root);
      for (final s in [a, b, c]) {
        s.end();
        exporter.export(s);
      }

      expect(exporter.spans.length, 3);
      expect(exporter.byOperation('price.hydrate').length, 2);
      expect(exporter.firstByOperation('price.patch.commit'), same(b));
      expect(exporter.firstByOperation('missing'), isNull);
      expect(exporter.countWhere((s) => s.isEnded), 3);
    });

    test('reset forgets everything captured', () {
      final exporter = InMemoryTelemetrySpanExporter();
      exporter.export(TelemetrySpan(operation: 'x')..end());
      expect(exporter.spans, isNotEmpty);
      exporter.reset();
      expect(exporter.spans, isEmpty);
    });

    test('spans list is an unmodifiable view', () {
      final exporter = InMemoryTelemetrySpanExporter();
      exporter.export(TelemetrySpan(operation: 'x')..end());
      expect(
        () => exporter.spans.add(TelemetrySpan(operation: 'y')),
        throwsUnsupportedError,
      );
    });
  });
}
