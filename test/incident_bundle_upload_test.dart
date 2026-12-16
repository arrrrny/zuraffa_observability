// Issue #19 (follow-up to #17) - the crash-bundle upload half of the v8
// alignment: a `ZfaFlightRecorder` incident bundle (zuraffa_core#351) is
// uploaded over OTLP/HTTP and wired into the global error capture.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _RecordedRequest {
  _RecordedRequest(this.url, this.body);

  final Uri url;
  final String body;
}

/// An HTTP client that records every OTLP request and answers [status].
final class _RecordingClient extends http.BaseClient {
  int status = 200;
  bool throwOnSend = false;
  final List<_RecordedRequest> requests = <_RecordedRequest>[];
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().bytesToString();
    if (throwOnSend) throw http.ClientException('collector unreachable');
    requests.add(_RecordedRequest(request.url, body));
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode('{}')),
      status,
    );
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

/// An [IncidentBundleExporter] whose answer and behavior the test controls.
final class _FakeExporter implements IncidentBundleExporter {
  bool answer = true;
  bool throws = false;
  final List<ZfaIncidentBundle> uploaded = <ZfaIncidentBundle>[];

  @override
  Future<bool> upload(ZfaIncidentBundle bundle) async {
    if (throws) throw StateError('collector exploded');
    uploaded.add(bundle);
    return answer;
  }
}

/// An [IncidentBundleUploadPort] that captures every bundle it is handed.
final class _CapturingUploadPort implements IncidentBundleUploadPort {
  final List<ZfaIncidentBundle> bundles = <ZfaIncidentBundle>[];
  final List<ZfaContext> contexts = <ZfaContext>[];
  Result<void, AppFailure> answer = const Ok<void, AppFailure>(null);

  @override
  String get id => 'capturing-upload-port';

  @override
  Future<Result<void, AppFailure>> uploadIncidentBundle(
    ZfaIncidentBundle bundle, {
    required ZfaContext context,
  }) async {
    bundles.add(bundle);
    contexts.add(context);
    return answer;
  }
}

ZfaFlightRecorder _recorder() {
  final recorder = ZfaFlightRecorder(
    clock: const ZfaSystemClock(),
    maxEntries: 32,
    maxBytes: 64 * 1024,
  );
  recorder.recordFailure(
    AppFailure.unexpected(message: 'recorded-boom', code: 'E_RECORDED'),
    traceId: 'trace-1',
  );
  return recorder;
}

Map<String, Object?> _logRecord(String body) {
  final decoded = jsonDecode(body) as Map<String, Object?>;
  final resourceLogs = decoded['resourceLogs'] as List<Object?>;
  final scopeLogs =
      (resourceLogs.single as Map<String, Object?>)['scopeLogs']
          as List<Object?>;
  final logRecords =
      (scopeLogs.single as Map<String, Object?>)['logRecords'] as List<Object?>;
  return logRecords.single as Map<String, Object?>;
}

/// The `value` object of the log record's attribute named [key].
Map<String, Object?>? _attribute(Map<String, Object?> record, String key) {
  for (final attribute in record['attributes'] as List<Object?>) {
    final entry = attribute as Map<String, Object?>;
    if (entry['key'] == key) return entry['value'] as Map<String, Object?>;
  }
  return null;
}

void main() {
  group('OtlpIncidentBundleExporter', () {
    late _RecordingClient client;
    late OtlpIncidentBundleExporter exporter;

    setUp(() {
      client = _RecordingClient();
      exporter = OtlpIncidentBundleExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        httpClient: client,
      );
    });

    test('uploads the canonical bundle as one OTLP log record', () async {
      final bundle = _recorder().export(
        appVersion: '1.2.3',
        bootId: 'boot-7',
        failure: AppFailure.unexpected(message: 'crash', code: 'E_CRASH'),
      );

      expect(await exporter.upload(bundle), isTrue);

      expect(client.requests, hasLength(1));
      expect(client.requests.single.url.path, '/v1/logs');
      final record = _logRecord(client.requests.single.body);

      // The body IS the replayable artifact: canonical JSON, byte for byte.
      expect(record['body'], <String, Object?>{
        'stringValue': bundle.toTraceJson(),
      });
      expect(record['severityNumber'], 17);
      expect(record['severityText'], 'ERROR');
      expect(
        record['timeUnixNano'],
        '${bundle.createdAt.microsecondsSinceEpoch * 1000}',
      );

      expect(_attribute(record, 'zfa.incident.schema_version'), {
        'stringValue': 'zfa.trace.v1',
      });
      expect(_attribute(record, 'zfa.incident.app_version'), {
        'stringValue': '1.2.3',
      });
      expect(_attribute(record, 'zfa.incident.boot_id'), {
        'stringValue': 'boot-7',
      });
      expect(_attribute(record, 'zfa.incident.records'), {
        'intValue': '${bundle.records.length}',
      });
      expect(_attribute(record, 'zfa.incident.dropped_records'), {
        'intValue': '0',
      });
      expect(_attribute(record, 'zfa.failure.code'), {
        'stringValue': 'E_CRASH',
      });
      expect(
        (_attribute(record, 'zfa.failure.type')?['stringValue'] as String),
        contains('UnexpectedFailure'),
      );
    });

    test('rewrites a /v1/traces base endpoint to /v1/logs', () async {
      final tracesBased = OtlpIncidentBundleExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318/v1/traces'),
        serviceName: 'zik_zak',
        httpClient: client,
      );

      await tracesBased.upload(_recorder().export(appVersion: '1.2.3'));

      expect(client.requests.single.url.path, '/v1/logs');
    });

    test('answers false when the collector rejects the bundle', () async {
      client.status = 500;

      expect(
        await exporter.upload(_recorder().export(appVersion: '1')),
        isFalse,
      );
    });

    test('answers false when the transport throws', () async {
      client.throwOnSend = true;

      expect(
        await exporter.upload(_recorder().export(appVersion: '1')),
        isFalse,
      );
    });

    test('dispose leaves a caller-injected client open', () async {
      await exporter.dispose();

      expect(client.closed, isFalse);
    });
  });

  group('ExporterIncidentBundleUploadPort', () {
    test('maps an accepted upload to Ok', () async {
      final exporter = _FakeExporter();
      final port = ExporterIncidentBundleUploadPort(exporter);
      final bundle = _recorder().export(appVersion: '1');

      final result = await port.uploadIncidentBundle(
        bundle,
        context: ZfaContext.root(),
      );

      expect(result.isOk, isTrue);
      expect(exporter.uploaded.single, same(bundle));
      expect(port.id, 'otlp-incident-bundle-exporter');
    });

    test('maps a rejected upload to a typed Err', () async {
      final exporter = _FakeExporter()..answer = false;
      final port = ExporterIncidentBundleUploadPort(exporter);

      final result = await port.uploadIncidentBundle(
        _recorder().export(appVersion: '1'),
        context: ZfaContext.root(),
      );

      expect(result.isErr, isTrue);
      expect(
        result.errorOrNull?.code,
        'observability.incident_upload_rejected',
      );
    });

    test('maps a thrown exporter error to a typed Err', () async {
      final exporter = _FakeExporter()..throws = true;
      final port = ExporterIncidentBundleUploadPort(exporter);

      final result = await port.uploadIncidentBundle(
        _recorder().export(appVersion: '1'),
        context: ZfaContext.root(),
      );

      expect(result.isErr, isTrue);
      expect(result.errorOrNull, isNotNull);
    });
  });

  group('FlightRecorderUploader', () {
    test(
      'exports the recorder ring and uploads it with its identity',
      () async {
        final port = _CapturingUploadPort();
        final uploader = FlightRecorderUploader(
          recorder: _recorder(),
          port: port,
          appVersion: '1.2.3',
          bootId: 'boot-7',
        );
        final context = ZfaContext.root();
        final failure = AppFailure.unexpected(message: 'crash');

        final result = await uploader.uploadIncident(
          failure: failure,
          context: context,
        );

        expect(result.isOk, isTrue);
        final bundle = port.bundles.single;
        expect(bundle.appVersion, '1.2.3');
        expect(bundle.bootId, 'boot-7');
        expect(bundle.records, hasLength(1));
        expect(bundle.failure?.message, 'crash');
        expect(port.contexts.single, same(context));
      },
    );

    test('propagates the port failure', () async {
      final port = _CapturingUploadPort()
        ..answer = Result.err(AppFailure.network(message: 'collector down'));
      final uploader = FlightRecorderUploader(
        recorder: _recorder(),
        port: port,
        appVersion: '1.2.3',
      );

      final result = await uploader.uploadIncident(context: ZfaContext.root());

      expect(result.isErr, isTrue);
      expect(result.errorOrNull?.message, 'collector down');
    });
  });

  group('ZuraffaObservability crash-bundle capture', () {
    test('an uncaught zone error uploads the flight recorder bundle', () async {
      final port = _CapturingUploadPort();
      final observability = ZuraffaObservability(
        crashBundleUploader: FlightRecorderUploader(
          recorder: _recorder(),
          port: port,
          appVersion: 'test',
        ),
      );
      observability.resetCaptureForTesting();
      addTearDown(() async {
        observability.resetCaptureForTesting();
        await FailureReporterRegistry.instance.reset();
      });

      final zone = await observability.installGlobalErrorCapture(
        reportUncaughtAsSpan: false,
      );
      zone.run(() {
        scheduleMicrotask(() => throw StateError('boom-upload'));
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(port.bundles, hasLength(1));
      expect(port.bundles.single.failure?.message, contains('boom-upload'));
    });
  });
}
