/// Stable failure taxonomy for the v8 scraper (OBS-V8-000).
///
/// A scraper operation fails in a handful of distinct ways, and each must map
/// to a **stable** [kind] + machine [code] so a dashboard can count failures
/// without parsing messages. [ScraperFailure] is the redacted, low-cardinality
/// record a span carries on its error path: the raw error (which may embed a
/// URL, a token or page content) is classified and then dropped in favour of
/// the taxonomy label and a redacted message.
library;

import 'dart:io';

import 'package:zuraffa_core/zuraffa_core.dart';

/// The closed set of scraper failure kinds.
enum ScraperFailureKind {
  cancelled,
  timeout,
  retry,
  parser,
  network,
  offline,
  notFound,
  policy,
  storage,
  unknown;

  /// Stable lowercase wire label.
  String get label => name;

  /// Stable machine code (`scraper.<label>`).
  String get code => 'scraper.$label';
}

/// A redacted, low-cardinality failure record for a span.
class ScraperFailure {
  /// Creates a failure record.
  const ScraperFailure({
    required this.kind,
    required this.message,
    this.retryable = false,
  });

  /// Classify an [AppFailure] into the stable taxonomy.
  factory ScraperFailure.fromAppFailure(
    AppFailure failure, {
    String? redactedMessage,
  }) {
    final (kind, retryable) = switch (failure) {
      CancelledFailure() => (ScraperFailureKind.cancelled, false),
      TimeoutFailure(:final isRetryable) => (
        ScraperFailureKind.timeout,
        isRetryable,
      ),
      InterruptedFailure() => (ScraperFailureKind.retry, true),
      NetworkFailure(:final isRetryable) => (
        ScraperFailureKind.network,
        isRetryable,
      ),
      RateLimitFailure() => (ScraperFailureKind.retry, true),
      NotFoundFailure() => (ScraperFailureKind.notFound, false),
      PolicyDeniedFailure() => (ScraperFailureKind.policy, false),
      UnauthenticatedFailure() => (ScraperFailureKind.policy, false),
      StorageFailure() => (ScraperFailureKind.storage, false),
      // A boundary/validation failure is a parser failure for a scraper: the
      // decoded payload did not satisfy the entity's trust boundary.
      BoundaryViolationFailure() => (ScraperFailureKind.parser, false),
      ConflictFailure() => (ScraperFailureKind.retry, true),
      CompositeAbortFailure() => (ScraperFailureKind.unknown, false),
      SyncCursorRejectedFailure() => (ScraperFailureKind.retry, false),
      UnexpectedFailure() => (ScraperFailureKind.unknown, false),
    };
    return ScraperFailure(
      kind: kind,
      retryable: retryable,
      message: redactedMessage ?? failure.message,
    );
  }

  /// Classify an arbitrary thrown [error] into the stable taxonomy.
  ///
  /// A parse error is a [ScraperFailureKind.parser], a socket/connection error
  /// is [ScraperFailureKind.offline] (the stale-read path), an [AppFailure]
  /// delegates to [ScraperFailure.fromAppFailure], and anything else is
  /// [ScraperFailureKind.unknown].
  factory ScraperFailure.fromObject(Object error, {String? redactedMessage}) {
    if (error is AppFailure) {
      return ScraperFailure.fromAppFailure(
        error,
        redactedMessage: redactedMessage,
      );
    }
    final kind = switch (error) {
      FormatException() => ScraperFailureKind.parser,
      SocketException() => ScraperFailureKind.offline,
      _ => ScraperFailureKind.unknown,
    };
    return ScraperFailure(
      kind: kind,
      retryable: kind == ScraperFailureKind.offline,
      message: redactedMessage ?? _safeMessage(error),
    );
  }

  /// The failure kind.
  final ScraperFailureKind kind;

  /// A redacted, human-readable message (never raw page content or secrets).
  final String message;

  /// Whether the failed operation may be retried unchanged.
  final bool retryable;

  /// Stable lowercase label of [kind].
  String get label => kind.label;

  /// Stable machine code of [kind].
  String get code => kind.code;

  static String _safeMessage(Object error) {
    final text = error.toString();
    // Clip and strip anything that looks like a query token; the raw error is
    // not trusted to be free of secrets.
    final clipped = text.length > 120 ? '${text.substring(0, 120)}…' : text;
    return clipped.replaceAll(RegExp(r'token=[^&\s]+'), 'token=[REDACTED]');
  }

  @override
  String toString() => 'ScraperFailure($code, retryable: $retryable)';
}
