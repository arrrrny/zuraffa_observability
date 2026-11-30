import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('TelemetryRedaction (trust policy)', () {
    test('url strips userinfo, query and fragment', () {
      final redacted = TelemetryRedaction.url(
        'https://user:pass@shop.example.com/p/123?token=abc&q=shoe#frag',
      );
      expect(redacted, 'https://shop.example.com/p/123');
      expect(redacted, isNot(contains('pass')));
      expect(redacted, isNot(contains('token')));
      expect(redacted, isNot(contains('frag')));
    });

    test('uri overload redacts the same way', () {
      final redacted = TelemetryRedaction.uri(
        Uri.parse('https://shop.example.com/cart?session=xyz'),
      );
      expect(redacted, 'https://shop.example.com/cart');
    });

    test('credentials, cookies and order PII are fully redacted', () {
      expect(
        TelemetryRedaction.credential('Bearer gho_secret'),
        TelemetryRedaction.redacted,
      );
      expect(
        TelemetryRedaction.cookie('sessionid=deadbeef'),
        TelemetryRedaction.redacted,
      );
      expect(
        TelemetryRedaction.pii('ahmet@example.com'),
        TelemetryRedaction.redacted,
      );
      expect(
        TelemetryRedaction.pii('4111-1111-1111-1111'),
        TelemetryRedaction.redacted,
      );
    });

    test('raw page content never leaves the process', () {
      expect(
        TelemetryRedaction.rawContent('<html>…full page…</html>'),
        TelemetryRedaction.redacted,
      );
    });

    test('redactAttributes redacts sensitive keys and urls', () {
      final out = TelemetryRedaction.redactAttributes(<String, String>{
        'seller.channel': 'zikzak',
        'page.type': 'listing',
        'url': 'https://shop.example.com/p/1?token=abc',
        'cookie': 'sessionid=deadbeef',
        'authorization': 'Bearer xyz',
        'order.email': 'buyer@example.com',
      });

      // Low-cardinality dimensions survive untouched.
      expect(out['seller.channel'], 'zikzak');
      expect(out['page.type'], 'listing');
      // Sensitive values are redacted.
      expect(out['url'], 'https://shop.example.com/p/1');
      expect(out['cookie'], TelemetryRedaction.redacted);
      expect(out['authorization'], TelemetryRedaction.redacted);
      expect(out['order.email'], TelemetryRedaction.redacted);
    });

    test('null sensitive inputs redact to the marker', () {
      expect(TelemetryRedaction.credential(null), TelemetryRedaction.redacted);
      expect(TelemetryRedaction.rawContent(null), TelemetryRedaction.redacted);
    });
  });
}
