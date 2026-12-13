import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  group('ScraperFailure taxonomy (stable failure dimensions)', () {
    test('maps each AppFailure variant to a stable kind + code', () {
      expect(
        ScraperFailure.fromAppFailure(AppFailure.cancelled(message: 'x')).kind,
        ScraperFailureKind.cancelled,
      );
      expect(
        ScraperFailure.fromAppFailure(AppFailure.timeout(message: 'x')).kind,
        ScraperFailureKind.timeout,
      );
      expect(
        ScraperFailure.fromAppFailure(
          AppFailure.interrupted(message: 'x'),
        ).kind,
        ScraperFailureKind.retry,
      );
      expect(
        ScraperFailure.fromAppFailure(AppFailure.network(message: 'x')).kind,
        ScraperFailureKind.network,
      );
      expect(
        ScraperFailure.fromAppFailure(AppFailure.notFound(message: 'x')).kind,
        ScraperFailureKind.notFound,
      );
      expect(
        ScraperFailure.fromAppFailure(
          AppFailure.policyDenied(message: 'x'),
        ).kind,
        ScraperFailureKind.policy,
      );
      expect(
        ScraperFailure.fromAppFailure(AppFailure.storage(message: 'x')).kind,
        ScraperFailureKind.storage,
      );
      // A validation/boundary failure is a parser failure for a scraper.
      expect(
        ScraperFailure.fromAppFailure(
          AppFailure.boundaryViolation(message: 'x', violations: const []),
        ).kind,
        ScraperFailureKind.parser,
      );
      expect(
        ScraperFailure.fromAppFailure(AppFailure.unexpected(message: 'x')).kind,
        ScraperFailureKind.unknown,
      );
    });

    test('codes are stable, low-cardinality strings', () {
      final f = ScraperFailure.fromAppFailure(
        AppFailure.timeout(message: 'boom'),
      );
      expect(f.code, 'scraper.timeout');
      expect(f.label, 'timeout');
      expect(f.retryable, isTrue);
    });

    test('classifies thrown objects: parse errors, offline, cancellation', () {
      expect(
        ScraperFailure.fromObject(const FormatException('bad json')).kind,
        ScraperFailureKind.parser,
      );
      expect(
        ScraperFailure.fromObject(
          const SocketException('Connection refused'),
        ).kind,
        ScraperFailureKind.offline,
      );
      expect(
        ScraperFailure.fromObject(AppFailure.cancelled(message: 'stop')).kind,
        ScraperFailureKind.cancelled,
      );
    });

    test('redacted message never carries raw content', () {
      final f = ScraperFailure.fromObject(
        Exception('secret-token-in-message'),
        redactedMessage: '[REDACTED]',
      );
      expect(f.message, '[REDACTED]');
    });
  });
}
