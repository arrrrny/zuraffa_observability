/// Retry strategy for failure report delivery.
///
/// Determines the delay between retry attempts when a failure reporter fails
/// to deliver a batch. Three implementations ship with the package:
///
/// - [ExponentialBackoffRetryPolicy] — OTel standard (default)
/// - [FixedIntervalRetryPolicy] — constant delay between retries
/// - [NoRetryPolicy] — fire once, drop on failure
library;

abstract class ReportRetryPolicy {
  const ReportRetryPolicy();

  /// Calculate the delay before the next retry attempt.
  ///
  /// Returns `null` to indicate that retries should stop (give up).
  ///
  /// - [attemptNumber]: 0-indexed retry attempt (0 = first retry)
  /// - [lastDelay]: the delay used for the previous attempt
  ///   (for the first retry, this is [Duration.zero])
  Duration? nextDelay(int attemptNumber, Duration lastDelay);
}

/// Exponential backoff retry policy — the OpenTelemetry standard convention.
///
/// Each retry waits progressively longer, with the delay multiplied by
/// [multiplier] after each attempt. The delay is capped at [maxInterval] and
/// retries stop after [maxRetries] attempts.
class ExponentialBackoffRetryPolicy extends ReportRetryPolicy {
  /// Multiplier applied to the delay after each retry.
  final double multiplier;

  /// Maximum delay between retries.
  final Duration maxInterval;

  /// Maximum number of retry attempts.
  final int maxRetries;

  /// Maximum total elapsed time for all retries.
  ///
  /// Enforced against the accumulated retry delays: once the backoff
  /// scheduled so far reaches it, [nextDelay] stops retrying.
  final Duration maxElapsed;

  /// Initial delay for the first retry.
  final Duration initialDelay;

  const ExponentialBackoffRetryPolicy({
    this.multiplier = 1.5,
    this.maxInterval = const Duration(seconds: 30),
    this.maxRetries = 5,
    this.maxElapsed = const Duration(seconds: 300),
    this.initialDelay = const Duration(seconds: 1),
  });

  @override
  Duration? nextDelay(int attemptNumber, Duration lastDelay) {
    if (attemptNumber >= maxRetries) return null;
    if (_scheduledDelay(attemptNumber) >= maxElapsed) return null;

    // First retry uses the initial delay.
    if (attemptNumber == 0) return initialDelay;

    // Subsequent retries use exponential backoff.
    final nextMs = (lastDelay.inMilliseconds * multiplier).round();
    final next = Duration(milliseconds: nextMs);

    // Cap at the max interval.
    return next > maxInterval ? maxInterval : next;
  }

  /// The total delay this policy has scheduled before [attemptNumber]
  /// (attempt 0 is the first retry, so nothing is scheduled yet).
  ///
  /// The policy is stateless, so elapsed retry time is reconstructed from
  /// the same backoff sequence [nextDelay] produces.
  Duration _scheduledDelay(int attemptNumber) {
    var elapsed = Duration.zero;
    var delay = initialDelay;
    for (var attempt = 0; attempt < attemptNumber; attempt++) {
      elapsed += delay;
      final nextMs = (delay.inMilliseconds * multiplier).round();
      delay = Duration(milliseconds: nextMs);
      if (delay > maxInterval) delay = maxInterval;
    }
    return elapsed;
  }
}

/// Fixed interval retry policy: a constant delay between attempts.
class FixedIntervalRetryPolicy extends ReportRetryPolicy {
  /// Constant delay between retries.
  final Duration interval;

  /// Maximum number of retry attempts.
  final int maxRetries;

  const FixedIntervalRetryPolicy({
    this.interval = const Duration(seconds: 5),
    this.maxRetries = 3,
  });

  @override
  Duration? nextDelay(int attemptNumber, Duration lastDelay) {
    if (attemptNumber >= maxRetries) return null;
    return interval;
  }
}

/// No retry policy — fire once, drop on failure.
class NoRetryPolicy extends ReportRetryPolicy {
  const NoRetryPolicy();

  @override
  Duration? nextDelay(int attemptNumber, Duration lastDelay) => null;
}
