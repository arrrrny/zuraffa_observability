import 'package:zuraffa/zuraffa.dart';

/// A sink for ended v8 [TelemetrySpan]s (OBS-V8-000).
///
/// The scraper telemetry opens causal [TelemetrySpan]s; when a span ends it is
/// handed to a [TelemetrySpanExporter]. Production wires an exporter that
/// forwards to the OTel pipeline; tests wire [InMemoryTelemetrySpanExporter] to
/// assert on the captured spans without a network hop.
abstract interface class TelemetrySpanExporter {
  /// Receives one ended span.
  void export(TelemetrySpan span);
}

/// In-memory mock [TelemetrySpanExporter] for tests.
///
/// Records every ended span in export order and offers operation/predicate
/// queries over the capture — the "in-memory mock exporter" the issue's
/// architectural contract requires. The capture is a read-only view; use
/// [reset] between scenarios.
class InMemoryTelemetrySpanExporter implements TelemetrySpanExporter {
  final List<TelemetrySpan> _spans = <TelemetrySpan>[];

  /// All captured spans, in export order (read-only view).
  List<TelemetrySpan> get spans => List<TelemetrySpan>.unmodifiable(_spans);

  /// Names of every captured span, in export order.
  List<String> get operations =>
      List<String>.unmodifiable(_spans.map((s) => s.operation));

  @override
  void export(TelemetrySpan span) => _spans.add(span);

  /// Every captured span whose [operation] equals [operation].
  Iterable<TelemetrySpan> byOperation(String operation) =>
      _spans.where((s) => s.operation == operation);

  /// The first captured span named [operation], or `null`.
  TelemetrySpan? firstByOperation(String operation) {
    for (final span in _spans) {
      if (span.operation == operation) return span;
    }
    return null;
  }

  /// How many captured spans satisfy [test].
  int countWhere(bool Function(TelemetrySpan) test) =>
      _spans.where(test).length;

  /// Forget everything captured so far (between scenarios).
  void reset() => _spans.clear();
}
