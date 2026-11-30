import 'scraper_failure_taxonomy.dart';
import 'scraper_telemetry.dart';
import 'telemetry_dimensions.dart';

/// A ZikZak-shaped price (OBS-V8-000 fixture model).
///
/// A minimal value type the fixture hydrates; equality is by value so the flow
/// can tell a changed price (→ patch receipt) from an unchanged one.
class ZikZakPrice {
  /// Creates a price.
  const ZikZakPrice({
    required this.sku,
    required this.amount,
    required this.currency,
  });

  /// The stock-keeping unit.
  final String sku;

  /// The amount.
  final double amount;

  /// The ISO currency code.
  final String currency;

  @override
  bool operator ==(Object other) =>
      other is ZikZakPrice &&
      other.sku == sku &&
      other.amount == amount &&
      other.currency == currency;

  @override
  int get hashCode => Object.hash(sku, amount, currency);

  @override
  String toString() => 'ZikZakPrice($sku, $amount $currency)';
}

/// A cached price with its [freshness].
class ZikZakCacheEntry {
  /// Creates a cache entry.
  const ZikZakCacheEntry({required this.price, required this.freshness});

  /// The cached price.
  final ZikZakPrice price;

  /// How fresh the cached price is.
  final Freshness freshness;
}

/// The canonical v8 price-hydration flow (OBS-V8-000 acceptance).
///
/// Models the two acceptance cases directly:
///
///  - **a listing-cache hit emits no fetch span** — a cached entry whose
///    freshness is not [Freshness.expired] is served from cache; only a
///    `price.cache.lookup` span is emitted and `fetchFresh` is never called;
///  - **an expired price emits one hydration span and one patch commit
///    receipt** — an expired (or absent) entry triggers exactly one
///    `price.hydrate` span (which runs `fetchFresh` and records cost exactly
///    once) and, when the fresh value differs from the previous one, exactly
///    one `price.patch.commit` receipt.
///
/// With [serveStaleOnFetchFailure] a failed fetch serves the previous price
/// (an offline stale read) instead of throwing; the hydration span still
/// carries the offline failure taxonomy.
Future<ZikZakPrice> runZikZakPriceHydration(
  ScraperTelemetry telemetry, {
  required String listingKey,
  required SellerChannel channel,
  required Future<ZikZakCacheEntry?> Function(ScraperTelemetry telemetry)
  readCache,
  required Future<ZikZakPrice> Function(ScraperTelemetry telemetry) fetchFresh,
  Future<void> Function(ZikZakPrice fresh, ZikZakPrice? previous)? commitPatch,
  bool serveStaleOnFetchFailure = false,
}) async {
  final base = <String, String>{
    'seller.channel': channel.label,
    'page.type': PageType.listing.label,
    'listing.key': listingKey,
  };

  final entry = await readCache(telemetry);
  final freshness = entry?.freshness ?? Freshness.expired;
  final cacheResult = entry == null
      ? CacheResult.miss
      : switch (freshness) {
          Freshness.fresh => CacheResult.hit,
          Freshness.stale => CacheResult.stale,
          Freshness.expired => CacheResult.miss,
        };

  telemetry.receipt(
    operation: 'price.cache.lookup',
    attributes: <String, String>{
      ...base,
      'cache.result': cacheResult.label,
      'cache.freshness': freshness.label,
    },
  );

  // A fresh cached entry is served as-is — no hydration, no fetch. A stale or
  // expired entry is re-hydrated (staleWhileRevalidate semantics); with
  // serveStaleOnFetchFailure a failed revalidation serves the stale value.
  if (entry != null && freshness == Freshness.fresh) {
    return entry.price;
  }

  final previous = entry?.price;

  final price = await telemetry.stage<ZikZakPrice>(
    operation: 'price.hydrate',
    attributes: base,
    body: (span) async {
      try {
        final fresh = await fetchFresh(telemetry);
        telemetry.recordCostOnce(
          'hydrate:$listingKey',
          inputTokens: 100,
          outputTokens: 50,
          cost: 0.01,
        );
        return fresh;
      } on Object catch (error) {
        final failure = ScraperFailure.fromObject(error);
        span.setAttribute('failure.kind', failure.kind.label);
        span.setAttribute('failure.code', failure.code);
        span.setAttribute('failure.retryable', '${failure.retryable}');
        span.setAttribute('cache.result', CacheResult.stale.label);
        if (serveStaleOnFetchFailure && previous != null) {
          return previous;
        }
        rethrow;
      }
    },
  );

  if (commitPatch != null && previous != null && previous != price) {
    await commitPatch(price, previous);
    telemetry.receipt(
      operation: 'price.patch.commit',
      attributes: <String, String>{...base, 'patch.changed': 'true'},
    );
  }

  return price;
}

/// One step of a [ZikZakTelemetryFixture].
class ZikZakTelemetryStep {
  /// Creates a step.
  const ZikZakTelemetryStep(this.name, this.run);

  /// A human name for the step.
  final String name;

  /// Runs the step against [telemetry].
  final Future<void> Function(ScraperTelemetry telemetry) run;
}

/// A real ZikZak-shaped telemetry fixture (OBS-V8-000).
///
/// [build] assembles a short, deterministic session — a cache hit followed by
/// an expired-price hydration with a patch commit — and [replay] drives it
/// through a [ScraperTelemetry], producing the span set a ZikZak scrape emits.
/// It is the "real ZikZak-shaped telemetry fixture" the acceptance criteria ask
/// for, and doubles as documentation of the canonical flow.
class ZikZakTelemetryFixture {
  /// Creates a fixture.
  const ZikZakTelemetryFixture(this.name, this.steps);

  /// The fixture name.
  final String name;

  /// The ordered steps.
  final List<ZikZakTelemetryStep> steps;

  /// Replays every step against [telemetry].
  Future<void> replay(ScraperTelemetry telemetry) async {
    for (final step in steps) {
      await step.run(telemetry);
    }
  }

  /// Builds the canonical ZikZak price-session fixture.
  factory ZikZakTelemetryFixture.build() {
    final fresh = ZikZakCacheEntry(
      price: const ZikZakPrice(sku: 'sku-1', amount: 19.99, currency: 'TRY'),
      freshness: Freshness.fresh,
    );
    final expired = ZikZakCacheEntry(
      price: const ZikZakPrice(sku: 'sku-1', amount: 19.99, currency: 'TRY'),
      freshness: Freshness.expired,
    );

    return ZikZakTelemetryFixture('zikzak-price-session', <ZikZakTelemetryStep>[
      ZikZakTelemetryStep('cache-hit', (t) async {
        await runZikZakPriceHydration(
          t,
          listingKey: 'listing-1',
          channel: SellerChannel.zikzak,
          readCache: (_) async => fresh,
          fetchFresh: (_) async => throw StateError('cache hit must not fetch'),
        );
      }),
      ZikZakTelemetryStep('expired-hydration', (t) async {
        await runZikZakPriceHydration(
          t,
          listingKey: 'listing-1',
          channel: SellerChannel.zikzak,
          readCache: (_) async => expired,
          fetchFresh: (_) async =>
              const ZikZakPrice(sku: 'sku-1', amount: 24.99, currency: 'TRY'),
          commitPatch: (_, __) async {},
        );
      }),
    ]);
  }
}
