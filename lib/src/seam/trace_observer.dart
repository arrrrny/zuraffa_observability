/// The light trace seam (spec 1653-trim-heavy-deps, issue #1661).
///
/// The v7 kernel read `traceId`/`spanId` through THIS interface — never
/// through an observability-vendor type. The default instance yields nulls
/// (the same values a context produces when no span is active); the
/// observability companion replaces [instance] with its vendor-backed
/// observer at startup.
///
/// v8 (`zuraffa_core` 8.0.0-dev.34) no longer ships this seam: the
/// observability package owns it now, and `ObservabilityModule` injects the
/// observer it is constructed with. [instance] stays as the ambient default so
/// v7-shaped consumers keep working without a service locator.
library;

abstract class TraceObserver {
  /// The process-wide observer. Defaults to the no-op observer; the
  /// observability companion assigns a vendor-backed one during init.
  static TraceObserver instance = const NoOpTraceObserver();

  /// Restores the no-op observer (test seam and teardown safety).
  static void resetToDefault() {
    instance = const NoOpTraceObserver();
  }

  String? get currentTraceId;

  String? get currentSpanId;
}

/// The inert observer: no span is active, so both ids are null.
class NoOpTraceObserver implements TraceObserver {
  const NoOpTraceObserver();

  @override
  String? get currentTraceId => null;

  @override
  String? get currentSpanId => null;
}
