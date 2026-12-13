/// An immutable point-in-time view of observability spend.
///
/// `zuraffa_core`'s [ZfaCostLedger] meters a request budget (tokens/usd/
/// requests) and exposes a `CostBudget`, which is the kernel's concern. The
/// observability package reports a richer split for its own telemetry
/// (input vs output tokens and a monetary cost), so it keeps this snapshot
/// type and mirrors the total into the kernel ledger when one is present.
library;

class ZfaCostSnapshot {
  const ZfaCostSnapshot({
    required this.inputTokens,
    required this.outputTokens,
    required this.cost,
  });

  /// Prompt/input tokens recorded so far.
  final int inputTokens;

  /// Completion/output tokens recorded so far.
  final int outputTokens;

  /// Accumulated monetary cost.
  final double cost;

  /// Total tokens (input + output) in this snapshot.
  int get totalTokens => inputTokens + outputTokens;

  @override
  String toString() =>
      'ZfaCostSnapshot(input: $inputTokens, output: $outputTokens, '
      'cost: $cost)';
}
