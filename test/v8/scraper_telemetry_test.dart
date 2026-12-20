import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

void main() {
  late InMemoryTelemetrySpanExporter exporter;
  late ZfaContext ctx;
  late ScraperTelemetry telemetry;

  setUp(() {
    exporter = InMemoryTelemetrySpanExporter();
    ctx = ZfaContext.root();
    telemetry = ScraperTelemetry(ctx, exporter: exporter);
  });

  TelemetrySpan? only(String op) => exporter.firstByOperation(op);

  group('scraper stage tracing', () {
    test(
      'a successful stage emits one ok span carrying redacted dims',
      () async {
        final price = await telemetry.stage<String>(
          operation: 'price.hydrate',
          attributes: <String, String>{
            'seller.channel': 'zikzak',
            'page.type': 'listing',
            'url': 'https://shop.example.com/p/1?token=secret',
          },
          body: (_) async => 'fresh-price',
        );

        expect(price, 'fresh-price');
        final span = only('price.hydrate');
        expect(span, isNotNull);
        expect(span!.isEnded, isTrue);
        expect(span.attributes['seller.channel'], 'zikzak');
        expect(span.attributes['page.type'], 'listing');
        // URL is redacted (no query token).
        expect(span.attributes['url'], 'https://shop.example.com/p/1');
        expect(span.attributes['status'], 'ok');
      },
    );

    test(
      'cancellation is recorded with the cancelled taxonomy and rethrown',
      () async {
        await expectLater(
          telemetry.stage<int>(
            operation: 'price.hydrate',
            body: (_) async => throw AppFailure.cancelled(message: 'stop'),
          ),
          throwsA(isA<AppFailure>()),
        );
        final span = only('price.hydrate')!;
        expect(span.attributes['failure.kind'], 'cancelled');
        expect(span.attributes['failure.code'], 'scraper.cancelled');
      },
    );

    test('timeout is recorded with the timeout taxonomy', () async {
      await expectLater(
        telemetry.stage<int>(
          operation: 'transport.fetch',
          body: (_) async => throw AppFailure.timeout(message: 'slow'),
        ),
        throwsA(isA<AppFailure>()),
      );
      final span = only('transport.fetch')!;
      expect(span.attributes['failure.kind'], 'timeout');
      expect(span.attributes['failure.retryable'], 'true');
    });

    test('a parser failure is recorded with the parser taxonomy', () async {
      await expectLater(
        telemetry.stage<int>(
          operation: 'parser.decode',
          body: (_) async => throw const FormatException('bad json'),
        ),
        throwsA(isA<FormatException>()),
      );
      expect(only('parser.decode')!.attributes['failure.kind'], 'parser');
    });

    test('a failing stage rethrows the original error and stack', () async {
      final error = StateError('boom');
      final stackTrace = StackTrace.current;

      try {
        await telemetry.stage<int>(
          operation: 'parser.decode',
          body: (_) async => Error.throwWithStackTrace(error, stackTrace),
        );
        fail('stage must rethrow');
      } on StateError catch (caught, caughtStack) {
        expect(caught, same(error));
        expect(caughtStack, same(stackTrace));
      }

      // The span ended and was exported on the way out.
      final span = only('parser.decode')!;
      expect(span.isEnded, isTrue);
      expect(span.attributes['failure.kind'], 'unknown');
    });
  });

  group('retry', () {
    test('retries a retryable failure and tags each attempt', () async {
      var attempts = 0;
      final value = await telemetry.retry<int>(
        operation: 'transport.fetch',
        maxRetries: 3,
        body: (attempt, _) async {
          attempts = attempt;
          if (attempt < 3) {
            throw AppFailure.network(message: 'flaky');
          }
          return 42;
        },
      );

      expect(value, 42);
      expect(attempts, 3);
      final spans = exporter.byOperation('transport.fetch').toList();
      expect(spans.length, 3);
      expect(spans.map((s) => s.attributes['retry.attempt']).toList(), [
        '1',
        '2',
        '3',
      ]);
      // The first two attempts failed, the last succeeded.
      expect(spans[0].attributes['failure.kind'], 'network');
      expect(spans[2].attributes['status'], 'ok');
    });

    test('a non-retryable failure is not retried', () async {
      var calls = 0;
      await expectLater(
        telemetry.retry<int>(
          operation: 'parser.decode',
          maxRetries: 3,
          body: (_, _) async {
            calls++;
            throw const FormatException('bad');
          },
        ),
        throwsA(isA<FormatException>()),
      );
      expect(calls, 1);
    });
  });

  group('exactly-once cost accounting', () {
    test('the same cost id is recorded once; a new id adds', () {
      telemetry.recordCostOnce(
        'hydrate:sku-1',
        inputTokens: 100,
        outputTokens: 50,
        cost: 0.25,
      );
      telemetry.recordCostOnce(
        'hydrate:sku-1',
        inputTokens: 100,
        outputTokens: 50,
        cost: 0.25,
      );

      final snap = telemetry.costSnapshot;
      expect(snap.inputTokens, 100);
      expect(snap.outputTokens, 50);
      expect(snap.cost, 0.25);

      telemetry.recordCostOnce(
        'hydrate:sku-2',
        inputTokens: 10,
        outputTokens: 5,
        cost: 0.01,
      );
      final after = telemetry.costSnapshot;
      expect(after.inputTokens, 110);
      expect(after.totalTokens, 165);
      expect(after.cost, closeTo(0.26, 1e-9));
    });
  });

  group('ZikZak price-hydration flow (acceptance)', () {
    test('a listing-cache hit emits no fetch/hydration span', () async {
      final cached = ZikZakCacheEntry(
        price: const ZikZakPrice(sku: 'sku-1', amount: 19.99, currency: 'TRY'),
        freshness: Freshness.fresh,
      );

      final result = await runZikZakPriceHydration(
        telemetry,
        listingKey: 'listing-1',
        channel: SellerChannel.zikzak,
        readCache: (_) async => cached,
        fetchFresh: (_) async => throw StateError('must not fetch'),
      );

      expect(result.amount, 19.99);
      expect(exporter.byOperation('price.hydrate'), isEmpty);
      final cache = only('price.cache.lookup')!;
      expect(cache.attributes['cache.result'], 'hit');
      expect(cache.attributes['cache.freshness'], 'fresh');
    });

    test(
      'an expired price emits one hydration span and one patch receipt',
      () async {
        final stale = ZikZakCacheEntry(
          price: const ZikZakPrice(
            sku: 'sku-1',
            amount: 19.99,
            currency: 'TRY',
          ),
          freshness: Freshness.expired,
        );
        var committed = 0;

        final result = await runZikZakPriceHydration(
          telemetry,
          listingKey: 'listing-1',
          channel: SellerChannel.zikzak,
          readCache: (_) async => stale,
          fetchFresh: (_) async =>
              const ZikZakPrice(sku: 'sku-1', amount: 24.99, currency: 'TRY'),
          commitPatch: (_, _) async => committed++,
        );

        expect(result.amount, 24.99);
        expect(exporter.byOperation('price.hydrate').length, 1);
        expect(exporter.byOperation('price.patch.commit').length, 1);
        expect(committed, 1);
        // Exactly-once cost on the hydration.
        expect(telemetry.costSnapshot.totalTokens, greaterThan(0));
      },
    );

    test(
      'an offline stale read serves the stale price and records the failure',
      () async {
        final stale = ZikZakCacheEntry(
          price: const ZikZakPrice(
            sku: 'sku-1',
            amount: 19.99,
            currency: 'TRY',
          ),
          freshness: Freshness.stale,
        );

        final result = await runZikZakPriceHydration(
          telemetry,
          listingKey: 'listing-1',
          channel: SellerChannel.zikzak,
          readCache: (_) async => stale,
          fetchFresh: (_) async => throw const SocketException('offline'),
          serveStaleOnFetchFailure: true,
        );

        // The stale price is served rather than an error.
        expect(result.amount, 19.99);
        final cache = only('price.cache.lookup')!;
        expect(cache.attributes['cache.freshness'], 'stale');
        // The failed fetch is recorded with the offline taxonomy.
        final hydrate = only('price.hydrate')!;
        expect(hydrate.attributes['failure.kind'], 'offline');
      },
    );
  });
}
