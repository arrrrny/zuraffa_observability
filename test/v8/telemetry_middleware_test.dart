import 'dart:async';

import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

/// One captured [FailureReportingPort] call.
typedef _ReportedFailure = ({
  AppFailure failure,
  StackTrace? stackTrace,
  Map<String, String>? attributes,
  ZfaContext context,
});

final class _RecordingFailurePort implements FailureReportingPort {
  final List<_ReportedFailure> reports = <_ReportedFailure>[];

  /// When set, [reportFailure] throws it instead of answering [Ok].
  Object? throwOnReport;

  @override
  String get id => 'recording-failure';

  @override
  Future<Result<void, AppFailure>> reportFailure(
    AppFailure failure, {
    StackTrace? stackTrace,
    Map<String, String>? attributes,
    required ZfaContext context,
  }) async {
    reports.add((
      failure: failure,
      stackTrace: stackTrace,
      attributes: attributes,
      context: context,
    ));
    final thrown = throwOnReport;
    if (thrown != null) throw thrown;
    return const Ok<void, AppFailure>(null);
  }
}

void main() {
  late InMemoryTelemetrySpanExporter exporter;
  late ZfaContext context;

  setUp(() {
    exporter = InMemoryTelemetrySpanExporter();
    context = ZfaContext.root();
  });

  OtelTelemetryMiddleware<String, int> middleware({
    FailureReportingPort? failurePort,
    FailureClassifier? classifier,
    TelemetrySpan? parent,
    String? operation,
    Map<String, String> attributes = const <String, String>{},
    TelemetrySpanExporter? spanExporter,
  }) => OtelTelemetryMiddleware<String, int>(
    exporter: spanExporter ?? exporter,
    failurePort: failurePort,
    classifier: classifier ?? AppFailure.from,
    parent: parent,
    operation: operation,
    attributes: attributes,
  );

  Future<Result<int, AppFailure>> run(
    ZfaMiddleware<String, int> telemetry, {
    required ZfaHandler<String, int> handler,
  }) => ZfaPipeline<String, int>(
    middlewares: <ZfaMiddleware<String, int>>[telemetry],
  ).run('intent', context, handler: handler);

  test('a successful use case exports one ended ok span', () async {
    final result = await run(
      middleware(),
      handler: (_, _) async => const Ok<int, AppFailure>(7),
    );

    expect(result, const Ok<int, AppFailure>(7));
    expect(exporter.spans, hasLength(1));
    final span = exporter.spans.single;
    expect(span.operation, 'usecase.int');
    expect(span.isEnded, isTrue);
    expect(span.attributes['status'], 'ok');
    expect(span.attributes['trace.id'], context.traceId);
    expect(span.attributes['span.id'], context.spanId);
    expect(span.attributes['usecase.intent'], 'String');
    expect(span.attributes['usecase.result'], 'int');
  });

  test('an explicit operation overrides the default span name', () async {
    await run(
      middleware(operation: 'price.hydrate'),
      handler: (_, _) async => const Ok<int, AppFailure>(1),
    );

    expect(exporter.spans.single.operation, 'price.hydrate');
  });

  test('an Err result attributes the typed failure on the span', () async {
    await run(
      middleware(),
      handler: (_, _) async =>
          Result.err(AppFailure.network(message: 'down', code: 'net.down')),
    );

    final attributes = exporter.spans.single.attributes;
    expect(attributes['status'], 'error');
    expect(attributes['failure.kind'], 'network');
    expect(attributes['failure.retryable'], 'true');
    expect(attributes['failure.code'], 'net.down');
    expect(attributes['failure.type'], contains('NetworkFailure'));
  });

  test('an Err without a code omits failure.code', () async {
    await run(
      middleware(),
      handler: (_, _) async =>
          Result.err(AppFailure.unexpected(message: 'boom')),
    );

    final attributes = exporter.spans.single.attributes;
    expect(attributes['failure.kind'], 'unexpected');
    expect(attributes['failure.retryable'], 'false');
    expect(attributes.containsKey('failure.code'), isFalse);
  });

  test('the failure port receives the exact failure and the context', () async {
    final port = _RecordingFailurePort();
    final failure = AppFailure.rateLimit(message: 'slow down', scope: 'api');

    await run(
      middleware(failurePort: port, operation: 'order.submit'),
      handler: (_, _) async => Result.err(failure),
    );

    final report = port.reports.single;
    expect(report.failure, same(failure));
    expect(report.context, same(context));
    expect(report.stackTrace, isNull);
    expect(report.attributes, <String, String>{
      'usecase.operation': 'order.submit',
    });
  });

  test('an Ok result reports nothing to the failure port', () async {
    final port = _RecordingFailurePort();

    await run(
      middleware(failurePort: port),
      handler: (_, _) async => const Ok<int, AppFailure>(3),
    );

    expect(port.reports, isEmpty);
  });

  test('a raw Exception is classified, reported, and returned as Err by ZfaPipeline', () async {
    final port = _RecordingFailurePort();
    final timeout = TimeoutException('too slow');
    final classified = AppFailure.timeout(message: 'too slow');

    final result = await run(
      middleware(
        failurePort: port,
        classifier: (error, stackTrace) =>
            error is TimeoutException ? classified : null,
      ),
      handler: (_, _) async => throw timeout,
    );

    expect(result.errorOrNull, isA<TimeoutFailure>());
    final attributes = exporter.spans.single.attributes;
    expect(attributes['status'], 'error');
    expect(attributes['failure.kind'], 'timeout');
    expect(port.reports.single.failure, same(classified));
    expect(port.reports.single.stackTrace, isNotNull);
  });

  test('a declining classifier falls back to AppFailure.from', () async {
    final port = _RecordingFailurePort();

    await expectLater(
      run(
        middleware(failurePort: port, classifier: (_, _) => null),
        handler: (_, _) async => throw StateError('broken'),
      ),
      throwsA(isA<StateError>()),
    );

    expect(port.reports.single.failure, isA<UnexpectedFailure>());
    expect(exporter.spans.single.attributes['failure.kind'], 'unexpected');
  });

  test('a classifier is never consulted for an already-typed Err', () async {
    var consulted = 0;
    final failure = AppFailure.cancelled(message: 'stop');

    await run(
      middleware(
        classifier: (_, _) {
          consulted++;
          return null;
        },
      ),
      handler: (_, _) async => Result.err(failure),
    );

    expect(consulted, 0);
    expect(exporter.spans.single.attributes['failure.kind'], 'cancelled');
  });

  test(
    'a cooperative abort is attributed as its wrapped typed failure',
    () async {
      final port = _RecordingFailurePort();
      final abort = ZfaContextAbortedException(
        AppFailure.timeout(message: 'deadline'),
      );

      final result = await run(
        middleware(failurePort: port),
        handler: (_, _) async => throw abort,
      );

      expect(result.errorOrNull, isA<TimeoutFailure>());
      expect(exporter.spans.single.attributes['failure.kind'], 'timeout');
      expect(port.reports.single.failure, isA<TimeoutFailure>());
    },
  );

  test('a throwing exporter never changes the use case result', () async {
    final ok = await run(
      middleware(spanExporter: _ThrowingExporter()),
      handler: (_, _) async => const Ok<int, AppFailure>(7),
    );

    expect(ok, const Ok<int, AppFailure>(7));
  });

  test('a throwing exporter never masks the original error', () async {
    await expectLater(
      run(
        middleware(spanExporter: _ThrowingExporter()),
        handler: (_, _) async => throw StateError('original'),
      ),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'original'),
      ),
    );
  });

  test('a throwing failure port never changes the use case result', () async {
    final port = _RecordingFailurePort()..throwOnReport = StateError('port');

    final ok = await run(
      middleware(failurePort: port),
      handler: (_, _) async => const Ok<int, AppFailure>(11),
    );
    expect(ok, const Ok<int, AppFailure>(11));

    final failure = AppFailure.network(message: 'down');
    final err = await run(
      middleware(failurePort: port),
      handler: (_, _) async => Result.err(failure),
    );
    expect(err.errorOrNull, same(failure));
    expect(exporter.spans, hasLength(2));
    expect(exporter.spans.last.attributes['status'], 'error');
  });

  test('the span wraps inner onion layers', () async {
    final inner = _ThrowingMiddleware();
    final port = _RecordingFailurePort();
    final pipeline = ZfaPipeline<String, int>(
      middlewares: <ZfaMiddleware<String, int>>[
        middleware(failurePort: port),
        inner,
      ],
    );

    final result = await pipeline.run(
      'intent',
      context,
      handler: (_, _) async => const Ok<int, AppFailure>(0),
    );

    expect(result.errorOrNull, isA<NetworkFailure>());
    expect(inner.log, contains('entered'));
    expect(exporter.spans.single.attributes['failure.kind'], 'network');
    expect(port.reports.single.failure, isA<NetworkFailure>());
  });

  test('supplied attributes are redacted before reaching the span', () async {
    await run(
      middleware(
        attributes: <String, String>{
          'url': 'https://shop.example.com/p/1?token=secret',
          'cookie': 'session=abc',
          'page.type': 'listing',
        },
      ),
      handler: (_, _) async => const Ok<int, AppFailure>(1),
    );

    final attributes = exporter.spans.single.attributes;
    expect(attributes['url'], 'https://shop.example.com/p/1');
    expect(attributes['cookie'], TelemetryRedaction.redacted);
    expect(attributes['page.type'], 'listing');
  });

  test('a parent span makes the use-case span its causal child', () async {
    final parent = TelemetrySpan(operation: 'request');

    await run(
      middleware(parent: parent),
      handler: (_, _) async => const Ok<int, AppFailure>(1),
    );

    final span = exporter.spans.single;
    expect(span.parent, same(parent));
    expect(parent.children, contains(span));
    expect(span.traceId, parent.traceId);
    expect(span.parentSpanId, parent.spanId);
  });
}

/// An inner middleware that throws a typed failure without calling `next`.
final class _ThrowingMiddleware implements ZfaMiddleware<String, int> {
  final List<String> log = <String>[];

  @override
  Future<Result<int, AppFailure>> intercept(
    String input,
    ZfaContext context,
    ZfaNext<String, int> next,
  ) async {
    log.add('entered');
    throw AppFailure.network(message: 'inner');
  }
}

/// An exporter whose sink is broken: every export throws.
final class _ThrowingExporter implements TelemetrySpanExporter {
  @override
  void export(TelemetrySpan span) => throw StateError('exporter boom');
}
