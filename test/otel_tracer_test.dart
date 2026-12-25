import 'package:test/test.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

/// Paired tests for lib/src/otel_tracer.dart (issue #30).
///
/// The refactor replaced each bare catch with a typed clause. The observable
/// contract is unchanged: accessors are null-safe without an active span, and
/// [OtelTracer.trace] / [traceSync] propagate (rethrow) the failure through the
/// typed clause instead of swallowing it.
void main() {
  group('OtelTracer typed error arms (issue #30)', () {
    test(
      'accessors return null without an active span instead of throwing',
      () {
        final tracer = OtelTracer.instance;
        expect(tracer.currentTraceId, isNull);
        expect(tracer.currentSpanId, isNull);
        expect(tracer.currentSpanContext, isNull);
      },
    );

    test('trace() propagates the failure through the typed clause', () async {
      await expectLater(
        OtelTracer.instance.trace<void>(
          'test.throw',
          () async => throw StateError('boom'),
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('traceSync() propagates the failure through the typed clause', () {
      expect(
        () => OtelTracer.instance.traceSync<void>(
          'test.throwSync',
          () => throw StateError('boom'),
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}
