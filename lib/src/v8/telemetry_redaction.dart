/// Strict redaction for scraper telemetry (OBS-V8-000).
///
/// A span must never carry a URL with a query token, a cookie, a credential,
/// order PII or raw page content. [TelemetryRedaction] is the single choke
/// point every attribute passes through: it keeps the low-cardinality
/// dimensions untouched and replaces anything sensitive with
/// [redacted] (`[REDACTED]`), or strips a URL down to `scheme://host/path`.
///
/// The [RedactionTrustPolicy] selects how aggressively a value is reduced;
/// [RedactionTrustPolicy.strict] (the default) redacts the most.
library;

/// How aggressively a value is reduced before it reaches a span.
enum RedactionTrustPolicy {
  /// Redact everything sensitive; strip URLs to scheme/host/path.
  strict,

  /// Keep a URL's path but still strip query, userinfo and fragment.
  standard,
}

/// The single redaction choke point for scraper span attributes.
class TelemetryRedaction {
  TelemetryRedaction._();

  /// The marker a redacted value becomes.
  static const String redacted = '[REDACTED]';

  static final RegExp _sensitiveKey = RegExp(
    r'(cookie|authorization|auth|token|password|secret|credential|'
    r'email|phone|card|address|pii|session)',
    caseSensitive: false,
  );

  /// Redacts a URL to `scheme://host/path`, dropping userinfo, query and
  /// fragment. A string that does not parse as a URL is fully redacted.
  static String url(
    String raw, {
    RedactionTrustPolicy policy = RedactionTrustPolicy.strict,
  }) {
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return redacted;
    final path = uri.path.isEmpty ? '/' : uri.path;
    return '${uri.scheme.isEmpty ? 'https' : uri.scheme}://${uri.host}$path';
  }

  /// [Uri] overload of [url].
  static String uri(
    Uri value, {
    RedactionTrustPolicy policy = RedactionTrustPolicy.strict,
  }) => url(value.toString(), policy: policy);

  /// A credential (bearer token, api key, password) is always fully redacted.
  static String credential(String? raw) => redacted;

  /// A cookie header/value is always fully redacted.
  static String cookie(String? raw) => redacted;

  /// Order / buyer PII (email, card, address, phone) is always fully redacted.
  static String pii(String? raw) => redacted;

  /// Raw page content never leaves the process; always fully redacted.
  static String rawContent(String? raw) => redacted;

  /// Redacts a whole attribute map: sensitive keys become [redacted], a `url`
  /// key is stripped to scheme/host/path, and low-cardinality dimensions pass
  /// through untouched.
  static Map<String, String> redactAttributes(
    Map<String, String> attributes, {
    RedactionTrustPolicy policy = RedactionTrustPolicy.strict,
  }) {
    final out = <String, String>{};
    for (final entry in attributes.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key == 'url' || key.endsWith('.url')) {
        out[key] = url(value, policy: policy);
      } else if (_sensitiveKey.hasMatch(key)) {
        out[key] = redacted;
      } else {
        out[key] = value;
      }
    }
    return out;
  }
}
