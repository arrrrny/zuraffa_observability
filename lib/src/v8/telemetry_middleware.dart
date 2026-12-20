import 'package:zuraffa_core/zuraffa_core.dart';

import '../module/observability_ports.dart';
import '../seam/telemetry_span.dart';
import 'span_recorder.dart';
import 'telemetry_redaction.dart';

/// Typed onion middleware that turns one use-case pass into a causal span.
///
/// [ZfaMiddleware] is the v8 seam: a layer wraps the [ZfaNext] continuation and
/// is composed by [ZfaPipeline] (outermost first). This layer is the OTel-backed
/// counterpart of the kernel's generic outcome tap: it opens one
/// [TelemetrySpan] per pass, linked to the context's trace/span identity (and
/// to [parent] when given), and exports it to [exporter] when the pass ends.
///
/// On the error path the raw error is classified into the v8 [AppFailure]
/// vocabulary through [classifier] (falling back to [AppFailure.from] when it
/// declines) — except a cooperative [ZfaContextAbortedException], which is
/// unwrapped to the typed failure it already carries. The failure's stable
/// `kind`/`code`/`retryable` are attributed to the span, and the failure is
/// handed to [failurePort] when one is injected. The layer is a pure observer:
/// it returns the inner [Result] unchanged, it rethrows a caught error with
/// its original stack trace, and a failing [failurePort] or [exporter] can
/// never change the observed use case's outcome.
///
/// Named `OtelTelemetryMiddleware` because `zuraffa_core` already exports a
/// generic `TelemetryMiddleware`; two same-named exports would make every
/// consumer importing both packages' barrels ambiguous.
final class OtelTelemetryMiddleware<I, O> implements ZfaMiddleware<I, O> {
  /// Creates the layer.
  ///
  /// [exporter] receives every ended span; [failurePort] (optional) receives
  /// every classified failure; [classifier] maps a raw error to a failure
  /// (default: [AppFailure.from]); [attributes] are extra span dimensions,
  /// passed through [TelemetryRedaction] with [redactionPolicy].
  const OtelTelemetryMiddleware({
    required this.exporter,
    this.failurePort,
    this.classifier = AppFailure.from,
    this.parent,
    this.operation,
    this.attributes = const <String, String>{},
    this.redactionPolicy = RedactionTrustPolicy.strict,
  });

  /// The sink every ended span is handed to.
  final TelemetrySpanExporter exporter;

  /// The failure-reporting capability, or `null` to only record on the span.
  final FailureReportingPort? failurePort;

  /// Maps a raw thrown error onto the typed failure vocabulary.
  final FailureClassifier classifier;

  /// The span that caused this pass, when the caller has one.
  final TelemetrySpan? parent;

  /// The span operation name; defaults to `usecase.<output type>`.
  final String? operation;

  /// Extra span dimensions, redacted before they are recorded.
  final Map<String, String> attributes;

  /// How aggressively [attributes] are reduced.
  final RedactionTrustPolicy redactionPolicy;

  @override
  Future<Result<O, AppFailure>> intercept(
    I input,
    ZfaContext context,
    ZfaNext<I, O> next,
  ) async {
    final operationName = operation ?? 'usecase.${O.toString()}';
    final span = TelemetrySpan(
      operation: operationName,
      parent: parent,
      attributes: TelemetryRedaction.redactAttributes(<String, String>{
        ...attributes,
        'trace.id': context.traceId,
        'span.id': context.spanId,
        'usecase.intent': input.runtimeType.toString(),
        'usecase.result': O.toString(),
      }, policy: redactionPolicy),
    );
    try {
      final result = await next(input, context);
      switch (result) {
        case Ok<O, AppFailure>():
          span.setAttribute('status', 'ok');
        case Err<O, AppFailure>(:final failure):
          _attributeFailure(span, failure);
          await _report(failure, operationName, null, context);
      }
      return result;
    } on Object catch (error, stackTrace) {
      // A cooperative abort already carries its typed failure (cancelled,
      // timeout, policy-denied); classifying it would fabricate an
      // UnexpectedFailure.
      final failure = error is ZfaContextAbortedException
          ? error.failure
          : classifier(error, stackTrace) ?? AppFailure.from(error, stackTrace);
      _attributeFailure(span, failure);
      await _report(failure, operationName, stackTrace, context);
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      span.end();
      try {
        exporter.export(span);
      } on Object {
        // Observability is a pure observer: a broken sink must never
        // change the outcome the use case produced.
      }
    }
  }

  /// Records the stable failure dimensions on [span].
  ///
  /// The message is deliberately not recorded: it can embed a URL, a token or
  /// page content, while the taxonomy fields are low-cardinality and safe.
  void _attributeFailure(TelemetrySpan span, AppFailure failure) {
    span.setAttribute('status', 'error');
    span.setAttribute('failure.type', failure.runtimeType.toString());
    span.setAttribute('failure.kind', failure.kind);
    span.setAttribute('failure.retryable', '${failure.isRetryable}');
    final code = failure.code;
    if (code != null) {
      span.setAttribute('failure.code', code);
    }
  }

  /// Hands [failure] to the injected port, swallowing a broken port.
  Future<void> _report(
    AppFailure failure,
    String operationName,
    StackTrace? stackTrace,
    ZfaContext context,
  ) async {
    final port = failurePort;
    if (port == null) return;
    try {
      await port.reportFailure(
        failure,
        stackTrace: stackTrace,
        attributes: <String, String>{'usecase.operation': operationName},
        context: context,
      );
    } on Object {
      // Observability is a pure observer: a port that throws must never
      // change the outcome the use case produced.
    }
  }
}
