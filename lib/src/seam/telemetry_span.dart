/// A causal telemetry span for the v8 chord runtime.
///
/// A [TelemetrySpan] is one timed operation inside a causal tree: a span may
/// name a [parent], and every child span registers itself on its parent's
/// [children]. That parent/child wiring is the causal chain the runtime
/// exports — a child never starts without a link back to the operation that
/// caused it.
///
/// A span records its [operation] name, free-form string [attributes], its
/// [duration] once ended, and whether it has [isEnded]. [end] is idempotent:
/// the first end fixes the duration.
///
/// ## Chord invariant
///
/// A span carries timing and causal metadata only. Repositories, database
/// handles and HTTP clients never live here or in a `ZfaContext`.
library;

class TelemetrySpan {
  TelemetrySpan({
    required this.operation,
    this.parent,
    Map<String, String> attributes = const {},
    DateTime? startTime,
  }) : attributes = Map<String, String>.of(attributes),
       _startTime = startTime ?? DateTime.now() {
    parent?.children.add(this);
  }

  static int _nextSpanId = 0;

  /// The operation name this span measures.
  final String operation;

  /// The span that caused this one, or `null` for a root span.
  final TelemetrySpan? parent;

  /// Child spans linked to this one, in creation order.
  final List<TelemetrySpan> children = [];

  /// Mutable string attributes describing this span.
  final Map<String, String> attributes;

  /// The span's OTLP identity: 16 lowercase hex characters, unique per span
  /// within the process and stable for the span's lifetime.
  late final String spanId = _mintSpanId();

  /// The [parent]'s [spanId], or `null` for a root span.
  String? get parentSpanId => parent?.spanId;

  /// The OTLP trace id: 32 lowercase hex characters shared by the causal
  /// tree. Derived from the root span so every child agrees with its root.
  String get traceId {
    var root = this;
    while (root.parent != null) {
      root = root.parent!;
    }
    return '${root.spanId}${root.spanId}';
  }

  static String _mintSpanId() {
    _nextSpanId++;
    return _nextSpanId.toRadixString(16).padLeft(16, '0');
  }

  final DateTime _startTime;
  DateTime? _endTime;
  bool _ended = false;

  /// When the span was opened.
  DateTime get startTime => _startTime;

  /// When the span ended, or `null` while it is still open.
  DateTime? get endTime => _endTime;

  /// Whether [end] has been called.
  bool get isEnded => _ended;

  /// The wall-clock duration, or `null` while the span is still open.
  Duration? get duration => _endTime?.difference(_startTime);

  /// Attach or replace an attribute.
  void setAttribute(String key, String value) {
    attributes[key] = value;
  }

  /// Close the span, fixing its [duration]. Idempotent.
  void end() {
    if (_ended) return;
    _ended = true;
    _endTime = DateTime.now();
  }

  @override
  String toString() =>
      'TelemetrySpan($operation, parent: ${parent?.operation}, '
      'ended: $_ended)';
}
