/// The light capture seam the `otel` simulation family consumes.
///
/// Core never names an observability vendor: the companion package ships the
/// vendor-backed capture (an `otel.SpanExporter` implementation) and injects
/// it. These value types used to live in the v7 kernel; the observability
/// package owns them now.
library;

/// One captured span, reduced to the shape a simulation asserts on.
final class SpanSnapshot {
  const SpanSnapshot({
    required this.name,
    required this.status,
    required this.attributes,
  });

  /// The span name.
  final String name;

  /// The span status (the vendor's status value).
  final Object? status;

  /// The span attributes.
  final Map<String, Object> attributes;
}

/// The light capture seam a simulation world consumes.
abstract class SimulationSpanCapture {
  /// All captured snapshots, in export order.
  List<SpanSnapshot> get captured;

  /// Names of every captured span, in export order.
  List<String> get spanNames;

  /// The first captured snapshot named [name], or `null`.
  SpanSnapshot? byName(String name);

  /// Whether the capture was shut down (no further spans accepted).
  bool get isShutdown;

  /// Forget everything captured so far (between scenarios).
  void reset();
}
