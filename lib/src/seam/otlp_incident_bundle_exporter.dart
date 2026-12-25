import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:zuraffa_core/zuraffa_core.dart';

import 'incident_bundle_exporter.dart';
import 'otlp_endpoint.dart';

/// Uploads a [ZfaIncidentBundle] to an OpenTelemetry collector over
/// OTLP/HTTP JSON (issue #17, `zuraffa_core#351`).
///
/// The bundle is shipped as the body of ONE OTLP log record on `/v1/logs`:
/// its canonical `.zfa.trace.json` form is the replayable artifact, and a log
/// body carries it byte for byte. The record's attributes describe the
/// incident (schema, app version, record counts, terminal failure) so a
/// collector can route or filter it without parsing the body.
///
/// Delivery is best effort and bounded by [requestTimeout]: a crash handler
/// calls this while the process is going down, so a silent collector must
/// not hang it. A rejected or unreachable upload answers `false` and is
/// logged; the caller decides whether to retry.
final class OtlpIncidentBundleExporter implements IncidentBundleExporter {
  static final Logger _logger = Logger('OtlpIncidentBundleExporter');

  /// The collector base endpoint.
  final Uri collectorBaseEndpoint;

  /// The `service.name` resource attribute the record carries.
  final String serviceName;

  /// Optional bearer token sent as the `Authorization` header.
  final String? apiKey;

  /// Instrumentation scope name.
  final String instrumentationName;

  /// How long one upload may take before it counts as a failed delivery.
  final Duration requestTimeout;

  final http.Client _httpClient;
  final bool _ownsHttpClient;
  late final Uri _logsEndpoint;

  OtlpIncidentBundleExporter({
    required this.collectorBaseEndpoint,
    required this.serviceName,
    this.apiKey,
    this.instrumentationName = 'zuraffa_observability',
    this.requestTimeout = const Duration(seconds: 10),
    http.Client? httpClient,
  }) : _ownsHttpClient = httpClient == null,
       _httpClient = httpClient ?? http.Client() {
    _logsEndpoint = otlpEndpointFor(collectorBaseEndpoint, '/v1/logs');
  }

  /// The resolved OTLP logs endpoint.
  Uri get logsEndpoint => _logsEndpoint;

  @override
  Future<bool> upload(ZfaIncidentBundle bundle) async {
    try {
      final response = await _httpClient
          .post(
            _logsEndpoint,
            headers: <String, String>{
              'Content-Type': 'application/json',
              if (apiKey != null) 'Authorization': 'Bearer $apiKey',
            },
            body: jsonEncode(_payload(bundle)),
          )
          .timeout(requestTimeout);
      if (response.statusCode >= 200 && response.statusCode < 300) return true;
      _logger.warning(
        'OTLP incident bundle upload to $_logsEndpoint failed: '
        '${response.statusCode} - ${response.body}',
      );
    } on TimeoutException catch (error, stackTrace) {
      _logger.warning(
        'OTLP incident bundle upload to $_logsEndpoint timed out after '
        '$requestTimeout: $error',
        error,
        stackTrace,
      );
    } on http.ClientException catch (error, stackTrace) {
      _logger.warning(
        'OTLP incident bundle upload to $_logsEndpoint failed: $error',
        error,
        stackTrace,
      );
    } on Object catch (error, stackTrace) {
      _logger.warning(
        'OTLP incident bundle upload to $_logsEndpoint failed: $error',
        error,
        stackTrace,
      );
    }
    return false;
  }

  /// Releases the HTTP client when this exporter created it.
  Future<void> dispose() async {
    if (_ownsHttpClient) _httpClient.close();
  }

  Map<String, Object?> _payload(ZfaIncidentBundle bundle) => <String, Object?>{
    'resourceLogs': <Object?>[
      <String, Object?>{
        'resource': <String, Object?>{
          'attributes': <Object?>[
            _stringAttribute('service.name', serviceName),
          ],
        },
        'scopeLogs': <Object?>[
          <String, Object?>{
            'scope': <String, Object?>{'name': instrumentationName},
            'logRecords': <Object?>[_recordJson(bundle)],
          },
        ],
      },
    ],
  };

  Map<String, Object?> _recordJson(ZfaIncidentBundle bundle) {
    final failure = bundle.failure;
    return <String, Object?>{
      'timeUnixNano': '${bundle.createdAt.microsecondsSinceEpoch * 1000}',
      'severityNumber': 17, // ERROR: an incident bundle is incident material.
      'severityText': 'ERROR',
      'body': <String, Object?>{'stringValue': bundle.toTraceJson()},
      'attributes': <Object?>[
        _stringAttribute('zfa.incident.schema_version', bundle.schemaVersion),
        _stringAttribute('zfa.incident.app_version', bundle.appVersion),
        if (bundle.bootId != null)
          _stringAttribute('zfa.incident.boot_id', bundle.bootId!),
        _stringAttribute('zfa.incident.connectivity', bundle.connectivity),
        _intAttribute('zfa.incident.records', bundle.records.length),
        _intAttribute('zfa.incident.dropped_records', bundle.droppedRecords),
        if (failure != null) ...<Object?>[
          _stringAttribute('zfa.failure.type', failure.runtimeType.toString()),
          if (failure.code != null)
            _stringAttribute('zfa.failure.code', failure.code!),
        ],
      ],
    };
  }

  Map<String, Object?> _stringAttribute(String key, String value) =>
      <String, Object?>{
        'key': key,
        'value': <String, Object?>{'stringValue': value},
      };

  Map<String, Object?> _intAttribute(String key, int value) =>
      <String, Object?>{
        'key': key,
        'value': <String, Object?>{'intValue': '$value'},
      };
}
