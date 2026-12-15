import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:zuraffa_core/zuraffa_core.dart';

import '../seam/failure_reporter_registry.dart';
import '../seam/telemetry_span.dart';
import '../seam/trace_observer.dart';
import 'observability_ports.dart';

/// Maps a raw error onto the v8 [AppFailure] vocabulary.
///
/// Registered as a host-level [FailureClassifier] by
/// [ObservabilityModule.configure]: it answers only for the errors it owns
/// (transport, timeout, parsing) and `null` for the rest, so the kernel's
/// default classification still applies to everything else. It never throws.
AppFailure? classifyObservabilityFailure(Object error, StackTrace? stackTrace) {
  if (error is AppFailure) return error;
  return switch (error) {
    TimeoutException() => AppFailure.timeout(message: '$error'),
    SocketException() => AppFailure.network(
      message: '$error',
      vendorCode: 'socket',
    ),
    HttpException() => AppFailure.network(
      message: '$error',
      vendorCode: 'http',
    ),
    FormatException() => AppFailure.boundaryViolation(
      message: '$error',
      violations: const <FieldViolation>[],
    ),
    _ => null,
  };
}

/// The observability module: the v8 composition unit of this capability.
///
/// It is a DESCRIPTOR, not a service locator (zuraffa_core#291): it exposes no
/// `get<T>()` / `register<T>(Object)` and keys nothing by [Type]. Every
/// capability it drives arrives through the constructor as a typed port, and
/// the kernel's three-phase lifecycle drives it:
///
/// 1. [registerDescriptors] — this module owns no durable entity.
/// 2. [configure] — contributes the observability failure classifier and the
///    reaction observer to the bootstrap builder.
/// 3. [start] / [stop] — installs the trace observer, starts the log export
///    pipeline and tears it down in reverse order, idempotently.
final class ObservabilityModule extends ZfaModule {
  static final _logger = Logger('ObservabilityModule');

  /// Creates the module from its injected ports.
  ///
  /// An injected [failureRegistry] stays caller-owned: [stop] disposes only
  /// the process-wide [FailureReporterRegistry.instance] the module falls
  /// back to, so an injected registry's queue is never cleared under another
  /// consumer.
  ObservabilityModule({
    FailureReporterRegistry? failureRegistry,
    TraceObserver? traceObserver,
    LogExportPort? logPort,
    SpanExportPort? spanPort,
    FailureReportingPort? failurePort,
    Set<String> dependencies = const <String>{},
  }) : _ownsFailureRegistry = failureRegistry == null,
       _failureRegistry = failureRegistry ?? FailureReporterRegistry.instance,
       _traceObserver = traceObserver ?? const NoOpTraceObserver(),
       _logPort = logPort,
       _spanPort = spanPort,
       _failurePort =
           failurePort ??
           RegistryFailureReportingPort(
             failureRegistry ?? FailureReporterRegistry.instance,
           ),
       dependsOn = Set<String>.unmodifiable(dependencies);

  final bool _ownsFailureRegistry;
  final FailureReporterRegistry _failureRegistry;
  final TraceObserver _traceObserver;
  final LogExportPort? _logPort;
  final SpanExportPort? _spanPort;
  final FailureReportingPort _failurePort;

  @override
  final Set<String> dependsOn;

  @override
  String get id => 'zuraffa_observability';

  /// The failure-reporting capability this module composes.
  FailureReportingPort get failurePort => _failurePort;

  /// The span-export capability, when one was injected.
  SpanExportPort? get spanPort => _spanPort;

  /// The log-export capability, when one was injected.
  LogExportPort? get logPort => _logPort;

  /// The trace observer installed on [start].
  TraceObserver get traceObserver => _traceObserver;

  bool _started = false;

  /// Whether [stop] ran. The reaction bus keeps a registered reaction forever
  /// (it has no removal API), so teardown is a guard in the observer: a
  /// stopped module records and exports nothing.
  bool _stopped = false;

  /// The observer [start] replaced, restored by [stop].
  TraceObserver? _previousObserver;

  @override
  void registerDescriptors(ZfaTypeRegistry registry) {
    // This capability stores nothing durable, so it registers no descriptor.
  }

  @override
  void configure(ZfaBootstrapBuilder builder) {
    builder.registerFailureClassifier(classifyObservabilityFailure);
    builder.registerReaction(_observeReactions);
  }

  /// Registers a passive telemetry reaction: every successful hop is recorded
  /// as an ended span and mapped to `null`, so observing never extends the
  /// chain.
  void _observeReactions(ZfaReactionBus bus) {
    bus.onSuccess<Object, Object>((intent, output) {
      if (_stopped) return null;
      final span = TelemetrySpan(
        operation: 'reaction.${intent.runtimeType}',
        attributes: <String, String>{
          'reaction.intent': intent.runtimeType.toString(),
          'reaction.output': output.runtimeType.toString(),
        },
      )..end();
      final port = _spanPort;
      if (port != null) {
        // Fire-and-forget: a reaction observer must not fail the hop it
        // observes. The port answers a typed Result instead of throwing.
        unawaited(port.exportSpan(span, context: _rootContext));
      }
      return null;
    }, reactionId: 'observability.telemetry');
  }

  @override
  Future<Result<void, AppFailure>> start(ZfaContext context) async {
    if (_started) return const Ok<void, AppFailure>(null);

    final span = TelemetrySpan(
      operation: 'observability.start',
      attributes: <String, String>{
        'trace.id': context.traceId,
        'span.id': context.spanId,
      },
    );
    try {
      final logPort = _logPort;
      if (logPort != null) {
        final started = await logPort.startLogExport(context: context);
        if (started case Err(:final failure)) {
          return Result.err(failure);
        }
      }

      // Install the observer only after every start step succeeded: a module
      // that failed to start must not leave global state behind.
      _previousObserver = TraceObserver.instance;
      TraceObserver.instance = _traceObserver;
      _started = true;
      _stopped = false;
      return const Ok<void, AppFailure>(null);
    } on Object catch (error, stackTrace) {
      return Result.err(AppFailure.from(error, stackTrace));
    } finally {
      span.end();
    }
  }

  @override
  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    _stopped = true;

    // Teardown never throws: a failing stop is logged here, and the reverse
    // driver must be able to stop every module.
    final logPort = _logPort;
    if (logPort != null) {
      final stopped = await logPort.stopLogExport(context: _rootContext);
      if (stopped case Err(:final failure)) {
        _logger.warning('Log export failed to stop: ${failure.message}');
      }
    }

    final previous = _previousObserver;
    if (previous != null) {
      TraceObserver.instance = previous;
      _previousObserver = null;
    }

    // dispose(), not flush(): the registry owns the queue's periodic flush
    // timer, and a flush leaves it running for the life of the process.
    // Only the registry this module fell back to is the module's to dispose;
    // an injected one belongs to its caller.
    if (_ownsFailureRegistry) {
      await _failureRegistry.dispose();
    }
  }

  /// A stable root context for the module's own observer bookkeeping.
  static final ZfaContext _rootContext = ZfaContext.root();
}
