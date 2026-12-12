import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('ZikZak-shaped telemetry fixture', () {
    test('builds a realistic session fixture and replays it to spans', () async {
      final fixture = ZikZakTelemetryFixture.build();
      expect(fixture.name, 'zikzak-price-session');
      expect(fixture.steps, isNotEmpty);

      final exporter = InMemoryTelemetrySpanExporter();
      final telemetry = ScraperTelemetry(ZfaContext.root(), exporter: exporter);

      await fixture.replay(telemetry);

      // The fixture exercises the cache-hit, hydration, patch and parser paths,
      // so the captured spans carry the low-cardinality dimensions the v8
      // scraper requires, and never a raw URL or page body.
      final ops = exporter.spans.map((s) => s.operation).toSet();
      expect(ops, contains('price.cache.lookup'));
      expect(ops, contains('price.hydrate'));
      expect(ops, contains('price.patch.commit'));

      for (final span in exporter.spans) {
        for (final value in span.attributes.values) {
          expect(value, isNot(contains('token=')));
          expect(value, isNot(contains('<html')));
        }
      }
      // The seller/channel + page-type dimensions are present and low-cardinality.
      final cache = exporter.firstByOperation('price.cache.lookup')!;
      expect(cache.attributes['seller.channel'], 'zikzak');
      expect(cache.attributes['page.type'], 'listing');
    });
  });
}
