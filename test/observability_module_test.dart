import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _RecordingTraceObserver implements TraceObserver {
  @override
  String? get currentTraceId => 'trace-1';

  @override
  String? get currentSpanId => 'span-1';
}

final class _FakeLogPort implements LogExportPort {
  _FakeLogPort({this.failStart = false, this.failStop = false});

  final bool failStart;
  final bool failStop;
  int starts = 0;
  int flushes = 0;
  int stops = 0;

  @override
  String get id => 'fake-log';

  @override
  Future<Result<void, AppFailure>> startLogExport({
    required ZfaContext context,
  }) async {
    starts++;
    if (failStart) {
      return Result.err(AppFailure.unexpected(message: 'log export down'));
    }
    return const Ok<void, AppFailure>(null);
  }

  @override
  Future<Result<void, AppFailure>> flushLogs({
    required ZfaContext context,
  }) async {
    flushes++;
    return const Ok<void, AppFailure>(null);
  }

  @override
  Future<Result<void, AppFailure>> stopLogExport({
    required ZfaContext context,
  }) async {
    stops++;
    if (failStop) {
      return Result.err(AppFailure.unexpected(message: 'log export stuck'));
    }
    return const Ok<void, AppFailure>(null);
  }
}

final class _RecordingSpanPort implements SpanExportPort {
  final List<TelemetrySpan> spans = <TelemetrySpan>[];

  @override
  String get id => 'recording-span';

  @override
  Future<Result<void, AppFailure>> exportSpan(
    TelemetrySpan span, {
    required ZfaContext context,
  }) async {
    spans.add(span);
    return const Ok<void, AppFailure>(null);
  }
}

final class _CapturingReporter extends FailureReporter {
  final List<FailureReport> reports = <FailureReport>[];

  @override
  String get id => 'capturing';

  @override
  bool shouldReport(AppFailure failure) => true;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    reports.addAll(batch);
  }
}

void main() {
  late TraceObserver savedObserver;

  setUp(() {
    savedObserver = TraceObserver.instance;
  });

  tearDown(() {
    TraceObserver.instance = savedObserver;
  });

  group('ObservabilityModule', () {
    test('declares its identity, dependencies and no descriptors', () {
      final module = ObservabilityModule(dependencies: {'zuraffa_session'});

      expect(module.id, 'zuraffa_observability');
      expect(module.dependsOn, {'zuraffa_session'});

      final registry = ZfaTypeRegistry();
      module.registerDescriptors(registry);
      expect(registry.typeNames, isEmpty);
    });

    test('configure contributes one classifier and one reaction observer', () {
      final module = ObservabilityModule();
      final builder = ZfaBootstrapBuilder();

      module.configure(builder);

      expect(builder.failureClassifiers, hasLength(1));
      expect(builder.reactionRegistrars, hasLength(1));
    });

    test(
      'the reaction observer exports one span per hop and extends nothing',
      () async {
        final spanPort = _RecordingSpanPort();
        final module = ObservabilityModule(spanPort: spanPort);
        final builder = ZfaBootstrapBuilder();
        module.configure(builder);

        final bus = ZfaReactionBus();
        builder.reactionRegistrars.single(bus);

        final run = await bus.run(
          41,
          ZfaContext.root(),
          handler: (intent, context) async => const Ok<Object?, AppFailure>(42),
        );
        expect(run.isOk, isTrue);

        // The export is fire-and-forget; let its microtask drain.
        await Future<void>.delayed(Duration.zero);

        expect(spanPort.spans, hasLength(1));
        expect(spanPort.spans.single.operation, 'reaction.int');
        expect(spanPort.spans.single.isEnded, isTrue);
      },
    );

    test('start is idempotent and stop is idempotent', () async {
      final logPort = _FakeLogPort();
      final observer = _RecordingTraceObserver();
      final module = ObservabilityModule(
        logPort: logPort,
        traceObserver: observer,
      );
      final context = ZfaContext.root();
      final before = TraceObserver.instance;

      final first = await module.start(context);
      expect(first.isOk, isTrue);
      expect(TraceObserver.instance, same(observer));

      final second = await module.start(context);
      expect(second.isOk, isTrue);
      expect(logPort.starts, 1);

      await module.stop();
      await module.stop();
      expect(logPort.stops, 1);
      // stop restores the observer start replaced.
      expect(TraceObserver.instance, same(before));
    });

    test('a failed start leaves the trace observer untouched', () async {
      final observer = _RecordingTraceObserver();
      final module = ObservabilityModule(
        logPort: _FakeLogPort(failStart: true),
        traceObserver: observer,
      );
      final before = TraceObserver.instance;

      final result = await module.start(ZfaContext.root());

      expect(result.isErr, isTrue);
      expect(TraceObserver.instance, same(before));

      await module.stop();
      expect(TraceObserver.instance, same(before));
    });

    test('stop leaves an injected failure registry caller-owned', () async {
      final registry = FailureReporterRegistry();
      addTearDown(registry.dispose);
      await registry.register(_CapturingReporter());
      final queue = registry.queue!;
      final module = ObservabilityModule(
        failureRegistry: registry,
        traceObserver: _RecordingTraceObserver(),
      );

      await module.start(ZfaContext.root());
      await module.stop();

      expect(
        queue.isDisposed,
        isFalse,
        reason: 'an injected registry belongs to its caller',
      );
    });

    test('stop disposes the process-wide registry it composed', () async {
      final registry = FailureReporterRegistry.instance;
      await registry.reset();
      await registry.register(_CapturingReporter());
      final queue = registry.queue!;
      final module = ObservabilityModule(
        traceObserver: _RecordingTraceObserver(),
      );

      await module.start(ZfaContext.root());
      await module.stop();

      expect(
        queue.isDisposed,
        isTrue,
        reason: 'the periodic flush timer must not outlive stop()',
      );
    });

    test('a failing stop is logged, not thrown', () async {
      final records = <LogRecord>[];
      final subscription = Logger.root.onRecord.listen(records.add);
      addTearDown(subscription.cancel);
      final module = ObservabilityModule(
        failureRegistry: FailureReporterRegistry(),
        logPort: _FakeLogPort(failStop: true),
        traceObserver: _RecordingTraceObserver(),
      );

      await module.start(ZfaContext.root());
      await module.stop();
      await Future<void>.delayed(Duration.zero);

      expect(
        records
            .map((record) => record.message)
            .any((message) => message.contains('Log export failed to stop')),
        isTrue,
      );
    });

    test('the reaction observer exports nothing after stop', () async {
      final spanPort = _RecordingSpanPort();
      final module = ObservabilityModule(
        failureRegistry: FailureReporterRegistry(),
        spanPort: spanPort,
      );
      final builder = ZfaBootstrapBuilder();
      module.configure(builder);
      final bus = ZfaReactionBus();
      builder.reactionRegistrars.single(bus);

      await module.start(ZfaContext.root());
      await module.stop();

      final run = await bus.run(
        41,
        ZfaContext.root(),
        handler: (intent, context) async => const Ok<Object?, AppFailure>(42),
      );
      expect(run.isOk, isTrue);
      await Future<void>.delayed(Duration.zero);

      expect(spanPort.spans, isEmpty);
    });
  });

  group('classifyObservabilityFailure', () {
    test('maps transport, timeout and parse errors onto the v8 union', () {
      expect(
        classifyObservabilityFailure(
          TimeoutException('slow'),
          StackTrace.current,
        ),
        isA<TimeoutFailure>(),
      );
      expect(
        classifyObservabilityFailure(
          const SocketException('offline'),
          StackTrace.current,
        ),
        isA<NetworkFailure>(),
      );
      expect(
        classifyObservabilityFailure(
          const FormatException('bad json'),
          StackTrace.current,
        ),
        isA<BoundaryViolationFailure>(),
      );
      expect(
        classifyObservabilityFailure(StateError('other'), StackTrace.current),
        isNull,
      );
    });
  });

  group('RegistryFailureReportingPort', () {
    test(
      'answers Err without a reporter and Ok once one is registered',
      () async {
        final registry = FailureReporterRegistry();
        addTearDown(registry.dispose);
        final port = RegistryFailureReportingPort(registry);
        final context = ZfaContext.root();

        final missing = await port.reportFailure(
          AppFailure.unexpected(message: 'x'),
          context: context,
        );
        expect(missing.isErr, isTrue);

        final reporter = _CapturingReporter();
        await registry.register(reporter);

        final accepted = await port.reportFailure(
          AppFailure.unexpected(message: 'boom'),
          context: context,
        );
        expect(accepted.isOk, isTrue);

        await registry.flush();
        expect(reporter.reports, hasLength(1));
        expect(reporter.reports.single.failure.message, 'boom');
      },
    );
  });
}
