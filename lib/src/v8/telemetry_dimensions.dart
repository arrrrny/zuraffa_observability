/// Low-cardinality telemetry dimensions for the v8 scraper (OBS-V8-000).
///
/// Every dimension here is a **closed** enum whose [label] is a stable,
/// lowercase wire string. A span records the [label], never the raw value, so
/// the cardinality of a dimension is bounded by the enum — a seller, page
/// type, cache result, freshness or retry bucket is one of a handful of values
/// no matter how many listings flow through. High-cardinality or sensitive
/// data (URLs, ids, page bodies) is never a dimension; it is redacted by
/// `TelemetryRedaction` before it reaches a span.
library;

/// The seller / marketplace channel a scrape ran against.
///
/// Closed set: a new channel is added here, not invented at a call site, so
/// the dimension stays low-cardinality.
enum SellerChannel {
  zikzak,
  trendyol,
  amazon,
  hepsiburada,
  n11,
  ptt,
  generic;

  /// Stable lowercase wire label.
  String get label => name;
}

/// The kind of page a scrape operation touched.
enum PageType {
  listing,
  product,
  search,
  cart,
  checkout,
  home,
  unknown;

  /// Stable lowercase wire label.
  String get label => name;
}

/// The outcome of a cache lookup.
enum CacheResult {
  /// Served a fresh cached value; no network.
  hit,

  /// No cached value; the network answered.
  miss,

  /// Served a stale cached value (e.g. offline or revalidation pending).
  stale,

  /// Served stale immediately and refreshed in the background.
  revalidated,

  /// Cache was bypassed by policy.
  bypass;

  /// Stable lowercase wire label.
  String get label => name;
}

/// How fresh a served value is.
enum Freshness {
  /// Within its validity horizon.
  fresh,

  /// Past the soft horizon but still usable.
  stale,

  /// Past its hard horizon; must be re-hydrated.
  expired;

  /// Stable lowercase wire label.
  String get label => name;
}

/// A retry attempt reduced to a low-cardinality bucket.
///
/// The exact attempt count is unbounded; the dimension is not. Use [of] to
/// bucket a 1-based attempt number.
class RetryAttempt {
  const RetryAttempt._(this._label);

  /// Not a retry (the first/only attempt).
  static const RetryAttempt none = RetryAttempt._('none');

  final String _label;

  /// Buckets a 1-based [attempt] into `1`, `2`, or `3+`.
  factory RetryAttempt.of(int attempt) {
    if (attempt <= 1) return none;
    if (attempt == 2) return const RetryAttempt._('2');
    return const RetryAttempt._('3+');
  }

  /// Stable lowercase wire label (`none`, `1`, `2`, `3+`).
  String get label => _label;

  @override
  String toString() => 'RetryAttempt($_label)';
}
