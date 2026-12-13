import 'dart:async';

import 'package:zuraffa_core/zuraffa_core.dart';

import '../seam/cost_snapshot.dart';
import '../seam/telemetry_span.dart';
import 'scraper_failure_taxonomy.dart';
import 'span_recorder.dart';
import 'telemetry_dimensions.dart';
import 'telemetry_redaction.dart';

/// Causal scraper telemetry over a v8 [ZfaContext] (OBS-V8-000).
///
/// [ScraperTelemetry] connects the core v8 primitives — [TelemetrySpan] for the
/// causal chain and [ZfaCostLedger] for self-counted cost — to the scraper's
/// onion stages (intent, transport, parser, cache, artifact, UI-patch). Every
/// stage opens a child [TelemetrySpan] linked to [context]'s span, tags it with
/// **redacted, low-cardinality** dimensions, ends it, and hands it to a
/// [TelemetrySpanExporter].
///
/// On the error path the raw error is classified into the stable
/// [ScraperFailure] taxonomy and only the redacted label/code/message reach the
/// span — never a URL with a token, a cookie, or page content.
///
/// Cost is recorded **exactly once** per logical operation through
/// [recordCostOnce]; the running total is read from [costSnapshot].
class ScraperTelemetry {
  /// Creates telemetry bound to [context].
  ///
  /// [exporter] receives every ended span (default: a fresh
  /// [InMemoryTelemetrySpanExporter]); [redactionPolicy] selects how
  /// aggressively attributes are reduced.
  ScraperTelemetry(
    this.context, {
    TelemetrySpanExporter? exporter,
    this.redactionPolicy = RedactionTrustPolicy.strict,
    TelemetrySpan? parent,
  }) : exporter = exporter ?? InMemoryTelemetrySpanExporter(),
       _rootSpan =
           parent ??
           TelemetrySpan(
             operation: 'scraper.session',
             attributes: <String, String>{
               'trace.id': context.traceId,
               'span.id': context.spanId,
             },
           );

  /// The v8 context whose ledger meters cost (its ids seed the session span).
  final ZfaContext context;

  /// The sink every ended span is exported to.
  final TelemetrySpanExporter exporter;

  /// The redaction policy applied to every stage's attributes.
  final RedactionTrustPolicy redactionPolicy;

  final Set<String> _recordedCostIds = <String>{};
  final TelemetrySpan _rootSpan;

  int _inputTokens = 0;
  int _outputTokens = 0;
  double _cost = 0;

  /// A detached view of the running cost total.
  ///
  /// The kernel ledger meters a request budget, not the input/output split,
  /// so the package keeps this richer snapshot itself and mirrors its total
  /// into [ZfaContext.costLedger] when the context carries one.
  ZfaCostSnapshot get costSnapshot => ZfaCostSnapshot(
    inputTokens: _inputTokens,
    outputTokens: _outputTokens,
    cost: _cost,
  );

  /// Runs [body] inside a child [TelemetrySpan] named [operation].
  ///
  /// The span is linked to [context]'s span, tagged with the redacted
  /// [attributes], ended, and exported. On success it carries `status: ok`; on
  /// an error it carries the [ScraperFailure] taxonomy (`failure.kind`,
  /// `failure.code`, `failure.retryable`, `failure.message`) and the error is
  /// rethrown unchanged.
  Future<T> stage<T>({
    required String operation,
    Map<String, String> attributes = const {},
    required Future<T> Function(TelemetrySpan span) body,
  }) async {
    final span = TelemetrySpan(
      operation: operation,
      parent: _rootSpan,
      attributes: TelemetryRedaction.redactAttributes(
        attributes,
        policy: redactionPolicy,
      ),
    );
    try {
      final result = await body(span);
      span.setAttribute('status', 'ok');
      return result;
    } on Object catch (error, stackTrace) {
      final failure = ScraperFailure.fromObject(error);
      span.setAttribute('status', 'error');
      span.setAttribute('failure.kind', failure.kind.label);
      span.setAttribute('failure.code', failure.code);
      span.setAttribute('failure.retryable', '${failure.retryable}');
      span.setAttribute('failure.message', failure.message);
      // ignore: avoid_catches_without_on_clauses
      Error.throwWithStackTrace(error, stackTrace);
    } finally {
      span.end();
      exporter.export(span);
    }
  }

  /// Emits a standalone span (a "receipt") with [operation] and redacted
  /// [attributes] — e.g. a `price.patch.commit` receipt. No body runs.
  TelemetrySpan receipt({
    required String operation,
    Map<String, String> attributes = const {},
  }) {
    final span = TelemetrySpan(
      operation: operation,
      parent: _rootSpan,
      attributes: TelemetryRedaction.redactAttributes(
        attributes,
        policy: redactionPolicy,
      ),
    );
    span.setAttribute('status', 'ok');
    span.end();
    exporter.export(span);
    return span;
  }

  /// Records a usage event into [context]'s cost ledger **at most once** per
  /// [id]. A second call with the same [id] is a no-op, so a retried or
  /// duplicated operation cannot double-count its cost.
  void recordCostOnce(
    String id, {
    int inputTokens = 0,
    int outputTokens = 0,
    double cost = 0,
  }) {
    if (!_recordedCostIds.add(id)) return;
    _inputTokens += inputTokens;
    _outputTokens += outputTokens;
    _cost += cost;
    context.costLedger?.recordCost(
      tokens: inputTokens + outputTokens,
      usd: cost,
    );
  }

  /// Runs [body] as a retry loop, emitting one child stage span per attempt.
  ///
  /// Each attempt span is tagged with `retry.attempt` (1-based) and the
  /// low-cardinality `retry.bucket`. A failure is retried only while it is
  /// retryable (per the [ScraperFailure] taxonomy) and attempts remain; the
  /// last failure is rethrown. [maxRetries] counts retries after the initial
  /// attempt, so `maxRetries: 3` runs up to 4 attempts (1 initial + 3
  /// retries) before rethrowing.
  Future<T> retry<T>({
    required String operation,
    required int maxRetries,
    Map<String, String> attributes = const {},
    required Future<T> Function(int attempt, TelemetrySpan span) body,
  }) async {
    var attempt = 1;
    while (true) {
      try {
        return await stage<T>(
          operation: operation,
          attributes: <String, String>{
            ...attributes,
            'retry.attempt': '$attempt',
            'retry.bucket': RetryAttempt.of(attempt).label,
          },
          body: (span) => body(attempt, span),
        );
      } on Object catch (error) {
        final failure = ScraperFailure.fromObject(error);
        if (!failure.retryable || attempt > maxRetries) rethrow;
        attempt++;
      }
    }
  }
}
