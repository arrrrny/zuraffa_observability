import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('TelemetrySpan', () {
    test('mints OTLP-shaped, non-zero ids', () {
      final span = TelemetrySpan(operation: 'op');

      expect(span.spanId, matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(span.traceId, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(span.spanId, isNot(List.filled(16, '0').join()));
      expect(span.traceId, isNot(List.filled(32, '0').join()));
    });

    test('mints unique ids', () {
      final spanIds = <String>{
        for (var index = 0; index < 50; index++)
          TelemetrySpan(operation: 'op').spanId,
      };
      final traceIds = <String>{
        for (var index = 0; index < 50; index++)
          TelemetrySpan(operation: 'op').traceId,
      };

      expect(spanIds, hasLength(50));
      expect(traceIds, hasLength(50));
    });

    test('a child inherits the trace id and links to the parent', () {
      final parent = TelemetrySpan(operation: 'parent');
      final child = TelemetrySpan(operation: 'child', parent: parent);

      expect(child.traceId, parent.traceId);
      expect(child.parentSpanId, parent.spanId);
      expect(parent.parentSpanId, isNull);
      expect(parent.children, [child]);
    });

    test('registers children in creation order', () {
      final parent = TelemetrySpan(operation: 'parent');
      final first = TelemetrySpan(operation: 'first', parent: parent);
      final second = TelemetrySpan(operation: 'second', parent: parent);

      expect(parent.children, [first, second]);
    });

    test('copies the attributes it is given', () {
      final attributes = <String, String>{'a': '1'};
      final span = TelemetrySpan(operation: 'op', attributes: attributes);

      attributes['a'] = 'changed';
      attributes['b'] = 'new';

      expect(span.attributes, {'a': '1'});
    });

    test('setAttribute adds and replaces', () {
      final span = TelemetrySpan(operation: 'op');

      span.setAttribute('a', '1');
      span.setAttribute('b', '2');
      span.setAttribute('a', '3');

      expect(span.attributes, {'a': '3', 'b': '2'});
    });

    test('honors an explicit start time', () {
      final start = DateTime.utc(2026, 1, 2, 3, 4, 5);

      final span = TelemetrySpan(operation: 'op', startTime: start);

      expect(span.startTime, start);
    });

    test('is open until ended, and end fixes the duration once', () async {
      final span = TelemetrySpan(operation: 'op');
      expect(span.isEnded, isFalse);
      expect(span.endTime, isNull);
      expect(span.duration, isNull);

      span.end();
      final endTime = span.endTime;
      expect(span.isEnded, isTrue);
      expect(endTime, isNotNull);
      expect(span.duration, endTime!.difference(span.startTime));

      await Future<void>.delayed(const Duration(milliseconds: 2));
      span.end();

      expect(span.endTime, endTime);
    });

    test('describes the span, its parent and its ended state', () {
      final parent = TelemetrySpan(operation: 'parent');
      final child = TelemetrySpan(operation: 'child', parent: parent);

      expect(child.toString(), contains('child'));
      expect(child.toString(), contains('parent'));
      expect(child.toString(), contains('ended: false'));

      child.end();

      expect(child.toString(), contains('ended: true'));
    });
  });
}
