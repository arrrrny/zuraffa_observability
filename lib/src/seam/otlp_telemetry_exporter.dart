import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../v8/span_recorder.dart';
import 'otlp_endpoint.dart';
import 'telemetry_span.dart';

/// Exports ended [TelemetrySpan]s to an OpenTelemetry collector over
/// OTLP/HTTP JSON (issue #17, `zuraffa_core#346`).
///
/// Two signals leave here, from the same batch:
///
/// - `/v1/traces` - one OTLP span per [TelemetrySpan], carrying its
///   [TelemetrySpan.spanId], [TelemetrySpan.parentSpanId],
///   [TelemetrySpan.traceId] and measured duration;
/// - `/v1/metrics` - one delta `sum` data point per operation, aggregating
///   the batch's durations, so a collector can chart where time went
///   without parsing spans.
///
/// Delivery is fire-and-forget from [export] (a full batch flushes on its
/// own), and a failed flush keeps its batch for the next attempt instead of
/// dropping the evidence. [dispose] flushes what remains and closes the HTTP
/// client only when this exporter created it.
final class OtlpTelemetryExporter implements TelemetrySpanExporter {
  static final Logger _logger = Logger('OtlpTelemetryExporter');

  /// The collector base endpoint.
  final Uri collectorBaseEndpoint;

  /// The `service.name` resource attribute every signal carries.
  final String serviceName;

  /// Optional bearer token sent as the `Authorization` header.
  final String? apiKey;

  /// Instrumentation scope name.
  final String instrumentationName;

  /// How many ended spans trigger an automatic flush.
  final int maxBatchSize;

  /// Hard cap on the spans held while the collector is unreachable. Past it,
  /// the OLDEST spans are dropped (counted by [droppedCount]).
  final int maxPendingSpans;

  /// How long one OTLP request may take before it counts as a failed
  /// delivery: the batch is kept for the next attempt instead of leaving
  /// [flush] (and app shutdown) pending forever on a silent collector.
  final Duration requestTimeout;

  final List<TelemetrySpan> _pending = [];
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  late final Uri _tracesEndpoint;
  late final Uri _metricsEndpoint;
  Future<void>? _activeFlush;
  int _droppedCount = 0;
  bool _isDisposed = false;

  OtlpTelemetryExporter({
    required this.collectorBaseEndpoint,
    required this.serviceName,
    this.apiKey,
    this.instrumentationName = 'zuraffa_observability',
    this.maxBatchSize = 64,
    this.maxPendingSpans = 2048,
    this.requestTimeout = const Duration(seconds: 10),
    http.Client? httpClient,
  }) : assert(maxBatchSize > 0, 'maxBatchSize must be positive'),
       assert(maxPendingSpans > 0, 'maxPendingSpans must be positive'),
       _ownsHttpClient = httpClient == null,
       _httpClient = httpClient ?? http.Client() {
    _tracesEndpoint = otlpEndpointFor(collectorBaseEndpoint, '/v1/traces');
    _metricsEndpoint = otlpEndpointFor(collectorBaseEndpoint, '/v1/metrics');
  }

  /// Spans waiting for the next flush.
  int get pendingCount => _pending.length;

  /// Total spans dropped because the pending queue exceeded
  /// [maxPendingSpans].
  int get droppedCount => _droppedCount;

  /// Whether [dispose] has been called.
  bool get isDisposed => _isDisposed;

  @override
  void export(TelemetrySpan span) {
    if (_isDisposed) return;
    _pending.add(span);
    _enforceCap();
    if (_pending.length >= maxBatchSize) {
      unawaited(flush());
    }
  }

  int _enforceCap() {
    if (_pending.length <= maxPendingSpans) return 0;
    final overflow = _pending.length - maxPendingSpans;
    _pending.removeRange(0, overflow);
    _droppedCount += overflow;
    return overflow;
  }

  /// Ship the pending batch. A flush already running is joined, never
  /// duplicated.
  Future<void> flush() {
    final active = _activeFlush;
    if (active != null) return active;
    // Assign BEFORE the pass can clear it: an empty queue completes
    // synchronously, and the old `_activeFlush ??= _flushBody()` stored that
    // completed future forever, wedging every later flush.
    final pass = _flushBody();
    _activeFlush = pass;
    return pass.whenComplete(() {
      if (identical(_activeFlush, pass)) _activeFlush = null;
    });
  }

  Future<void> _flushBody() async {
    if (_pending.isEmpty) return;
    final batch = List<TelemetrySpan>.of(_pending);
    _pending.clear();

    var delivered = await _post(_tracesEndpoint, _buildSpansPayload(batch));
    final metrics = _buildMetricsPayload(batch);
    if (metrics != null) {
      delivered = await _post(_metricsEndpoint, metrics) && delivered;
    }

    if (!delivered) {
      // Keep the evidence for the next attempt, bounded like the live queue.
      _pending.insertAll(0, batch);
      _enforceCap();
    }
  }

  Future<bool> _post(Uri endpoint, Map<String, Object?> payload) async {
    try {
      final response = await _httpClient
          .post(
            endpoint,
            headers: <String, String>{
              'Content-Type': 'application/json',
              if (apiKey != null) 'Authorization': 'Bearer $apiKey',
            },
            body: jsonEncode(payload),
          )
          .timeout(requestTimeout);
      if (response.statusCode >= 200 && response.statusCode < 300) return true;
      _logger.warning(
        'OTLP export to $endpoint failed: '
        '${response.statusCode} - ${response.body}',
      );
    } on TimeoutException catch (error, stackTrace) {
      _logger.warning(
        'OTLP export to $endpoint timed out after $requestTimeout: $error',
        error,
        stackTrace,
      );
    } on http.ClientException catch (error, stackTrace) {
      _logger.warning(
        'OTLP export to $endpoint failed: $error',
        error,
        stackTrace,
      );
    } on Object catch (error, stackTrace) {
      _logger.warning(
        'OTLP export to $endpoint failed: $error',
        error,
        stackTrace,
      );
    }
    return false;
  }

  /// Flush the remainder and release the HTTP client when it is owned here.
  ///
  /// The disposed flag is set FIRST: a span exported while the final flush is
  /// awaiting the collector is refused instead of queued and lost when the
  /// client closes.
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    await flush();
    if (_ownsHttpClient) _httpClient.close();
  }

  Map<String, Object?> _resource() => <String, Object?>{
    'attributes': <Object?>[
      <String, Object?>{
        'key': 'service.name',
        'value': <String, Object?>{'stringValue': serviceName},
      },
    ],
  };

  Map<String, Object?> _buildSpansPayload(List<TelemetrySpan> batch) =>
      <String, Object?>{
        'resourceSpans': <Object?>[
          <String, Object?>{
            'resource': _resource(),
            'scopeSpans': <Object?>[
              <String, Object?>{
                'scope': <String, Object?>{'name': instrumentationName},
                'spans': <Object?>[for (final span in batch) _spanJson(span)],
              },
            ],
          },
        ],
      };

  Map<String, Object?> _spanJson(TelemetrySpan span) {
    final end = span.endTime ?? span.startTime;
    final duration = span.duration ?? Duration.zero;
    return <String, Object?>{
      'traceId': span.traceId,
      'spanId': span.spanId,
      if (span.parentSpanId != null) 'parentSpanId': span.parentSpanId,
      'name': span.operation,
      'kind': 1, // SPAN_KIND_INTERNAL
      'startTimeUnixNano': '${span.startTime.microsecondsSinceEpoch * 1000}',
      'endTimeUnixNano': '${end.microsecondsSinceEpoch * 1000}',
      'attributes': <Object?>[
        for (final entry in span.attributes.entries)
          <String, Object?>{
            'key': entry.key,
            'value': <String, Object?>{'stringValue': entry.value},
          },
        <String, Object?>{
          'key': 'span.duration_ms',
          'value': <String, Object?>{
            'doubleValue': duration.inMicroseconds / 1000,
          },
        },
      ],
      'status': <String, Object?>{'code': 0},
    };
  }

  /// The metrics signal: one delta `sum` point per operation, in
  /// milliseconds. `null` when the batch has no ended span.
  Map<String, Object?>? _buildMetricsPayload(List<TelemetrySpan> batch) {
    final durations = <String, List<TelemetrySpan>>{};
    for (final span in batch) {
      if (span.duration == null) continue;
      durations.putIfAbsent(span.operation, () => []).add(span);
    }
    if (durations.isEmpty) return null;

    final nowNanos = DateTime.now().microsecondsSinceEpoch * 1000;
    return <String, Object?>{
      'resourceMetrics': <Object?>[
        <String, Object?>{
          'resource': _resource(),
          'scopeMetrics': <Object?>[
            <String, Object?>{
              'scope': <String, Object?>{'name': instrumentationName},
              'metrics': <Object?>[
                for (final entry in durations.entries)
                  <String, Object?>{
                    'name': 'telemetry.span.duration',
                    'unit': 'ms',
                    'sum': <String, Object?>{
                      'aggregationTemporality': 1, // DELTA
                      'isMonotonic': false,
                      'dataPoints': <Object?>[
                        <String, Object?>{
                          'attributes': <Object?>[
                            <String, Object?>{
                              'key': 'span.operation',
                              'value': <String, Object?>{
                                'stringValue': entry.key,
                              },
                            },
                          ],
                          'startTimeUnixNano':
                              '${entry.value.map((span) => span.startTime).reduce((a, b) => a.isBefore(b) ? a : b).microsecondsSinceEpoch * 1000}',
                          'timeUnixNano': '$nowNanos',
                          'asDouble':
                              entry.value
                                  .fold<Duration>(
                                    Duration.zero,
                                    (total, span) => total + span.duration!,
                                  )
                                  .inMicroseconds /
                              1000,
                        },
                      ],
                    },
                  },
              ],
            },
          ],
        },
      ],
    };
  }
}
