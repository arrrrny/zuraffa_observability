// Issue #19 (follow-up to #17) - the crash-bundle upload half of the v8
// alignment: a `ZfaFlightRecorder` incident bundle (zuraffa_core#351) is
// uploaded over OTLP/HTTP and wired into the global error capture.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:test/test.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _RecordedRequest {
  _RecordedRequest(this.url, this.body, this.headers);

  final Uri url;
  final String body;
  final Map<String, String> headers;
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
    requests.add(
      _RecordedRequest(
        request.url,
        body,
        Map<String, String>.of(request.headers),
      ),
    );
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

/// An HTTP client that accepts a request and never answers it.
final class _HangingClient extends http.BaseClient {
  int calls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    calls++;
    return Completer<http.StreamedResponse>().future;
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

  /// How many of the next calls throw instead of answering.
  int throwTimes = 0;

  /// Completes on the first call, so a test awaits the call instead of a
  /// wall-clock delay.
  final Completer<void> called = Completer<void>();

  @override
  String get id => 'capturing-upload-port';

  @override
  Future<Result<void, AppFailure>> uploadIncidentBundle(
    ZfaIncidentBundle bundle, {
    required ZfaContext context,
  }) async {
    bundles.add(bundle);
    contexts.add(context);
    if (!called.isCompleted) called.complete();
    if (throwTimes > 0) {
      throwTimes--;
      throw StateError('upload port exploded');
    }
    return answer;
  }
}

/// A [ZfaFlightRecorderArchive] whose writes can be made to throw on demand.
final class _ThrowingArchive implements ZfaFlightRecorderArchive {
  bool throwOnWrite = false;
  final List<ZfaFlightRecord> _records = <ZfaFlightRecord>[];

  @override
  List<ZfaFlightRecord> read() => List<ZfaFlightRecord>.of(_records);

  @override
  void write(List<ZfaFlightRecord> records) {
    if (throwOnWrite) throw StateError('archive is read-only');
    _records
      ..clear()
      ..addAll(records);
  }

  @override
  void clear() => _records.clear();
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

/// Collects the warnings that reach the root logger while the test runs.
List<LogRecord> _captureLogs() {
  final records = <LogRecord>[];
  final subscription = Logger.root.onRecord.listen(records.add);
  addTearDown(subscription.cancel);
  return records;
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

    test('sends a JSON content type and no authorization by default', () async {
      await exporter.upload(_recorder().export(appVersion: '1'));

      final headers = client.requests.single.headers;
      expect(headers['Content-Type'], 'application/json');
      expect(headers.containsKey('Authorization'), isFalse);
    });

    test('sends an api key as a bearer authorization', () async {
      final keyed = OtlpIncidentBundleExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        apiKey: 'secret-token',
        httpClient: client,
      );

      await keyed.upload(_recorder().export(appVersion: '1'));

      expect(
        client.requests.single.headers['Authorization'],
        'Bearer secret-token',
      );
      expect(
        client.requests.single.headers['Content-Type'],
        'application/json',
      );
    });

    test('the default request timeout is ten seconds', () {
      expect(exporter.requestTimeout, const Duration(seconds: 10));
    });

    test('a silent collector times out and answers false', () async {
      final hanging = _HangingClient();
      final timed = OtlpIncidentBundleExporter(
        collectorBaseEndpoint: Uri.parse('http://collector:4318'),
        serviceName: 'zik_zak',
        requestTimeout: const Duration(milliseconds: 20),
        httpClient: hanging,
      );

      expect(await timed.upload(_recorder().export(appVersion: '1')), isFalse);
      expect(hanging.calls, 1);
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

    test('re-roots a signal that is not at the start of the path', () async {
      final rooted = OtlpIncidentBundleExporter(
        collectorBaseEndpoint: Uri.parse(
          'http://collector:4318/otlp/v1/traces',
        ),
        serviceName: 'zik_zak',
        httpClient: client,
      );

      await rooted.upload(_recorder().export(appVersion: '1'));

      expect(client.requests.single.url.path, '/otlp/v1/logs');
    });

    test(
      'appends the signal to a base endpoint with a trailing slash',
      () async {
        final slashed = OtlpIncidentBundleExporter(
          collectorBaseEndpoint: Uri.parse('http://collector:4318/otlp/'),
          serviceName: 'zik_zak',
          httpClient: client,
        );

        await slashed.upload(_recorder().export(appVersion: '1'));

        expect(client.requests.single.url.path, '/otlp/v1/logs');
      },
    );

    for (final status in <int>[201, 204]) {
      test('answers true for the $status success status', () async {
        client.status = status;

        expect(
          await exporter.upload(_recorder().export(appVersion: '1')),
          isTrue,
        );
      });
    }

    test('answers false for a 3xx status', () async {
      client.status = 302;

      expect(
        await exporter.upload(_recorder().export(appVersion: '1')),
        isFalse,
      );
    });

    test('answers false for a 1xx status', () async {
      client.status = 101;

      expect(
        await exporter.upload(_recorder().export(appVersion: '1')),
        isFalse,
      );
    });

    test('logs a warning when the collector rejects the bundle', () async {
      final records = _captureLogs();
      client.status = 500;

      expect(
        await exporter.upload(_recorder().export(appVersion: '1')),
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);

      final warning = records.singleWhere(
        (record) => record.level == Level.WARNING,
      );
      expect(warning.message, contains('/v1/logs'));
      expect(warning.message, contains('500 - {}'));
    });

    test('logs a warning when the transport throws', () async {
      final records = _captureLogs();
      client.throwOnSend = true;

      expect(
        await exporter.upload(_recorder().export(appVersion: '1')),
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);

      final warning = records.singleWhere(
        (record) => record.level == Level.WARNING,
      );
      expect(warning.message, contains('/v1/logs'));
      expect(warning.message, contains('collector unreachable'));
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

    test('maps a throwing recorder export to a typed Err', () async {
      final archive = _ThrowingArchive();
      final recorder = ZfaFlightRecorder(
        clock: const ZfaSystemClock(),
        maxEntries: 8,
        maxBytes: 4096,
        archive: archive,
      );
      recorder.recordFailure(
        AppFailure.unexpected(message: 'boom'),
        traceId: 'trace-1',
      );
      archive.throwOnWrite = true;
      final port = _CapturingUploadPort();
      final uploader = FlightRecorderUploader(
        recorder: recorder,
        port: port,
        appVersion: '1.2.3',
      );

      final result = await uploader.uploadIncident(context: ZfaContext.root());

      expect(result.isErr, isTrue);
      expect(result.errorOrNull?.message, contains('read-only'));
      expect(port.bundles, isEmpty);
    });
  });

  group('ZuraffaObservability crash-bundle capture', () {
    Future<void> armed(_CapturingUploadPort port) async {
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
    }

    Future<LogRecord> warningMatching(
      List<LogRecord> records,
      bool Function(LogRecord) matches,
    ) async {
      // Bounded: a missing warning fails the test instead of hanging it.
      for (var turn = 0; turn < 100; turn++) {
        final found = records.where(matches);
        if (found.isNotEmpty) return found.first;
        await Future<void>.delayed(Duration.zero);
      }
      fail('no matching warning was logged');
    }

    test('an uncaught zone error uploads the flight recorder bundle', () async {
      final port = _CapturingUploadPort();
      await armed(port);

      await port.called.future;

      expect(port.bundles, hasLength(1));
      expect(port.bundles.single.failure?.message, contains('boom-upload'));
    });

    test('a typed Err from the port is swallowed and logged', () async {
      final records = _captureLogs();
      final port = _CapturingUploadPort()
        ..answer = Result.err(AppFailure.network(message: 'collector down'));
      await armed(port);

      final warning = await warningMatching(
        records,
        (record) =>
            record.level == Level.WARNING &&
            record.message.contains('Crash-bundle upload failed'),
      );

      expect(warning.message, contains('collector down'));
      expect(port.bundles, hasLength(1));
    });

    test('a throwing port is swallowed and logged, not rethrown', () async {
      final records = _captureLogs();
      final port = _CapturingUploadPort()..throwTimes = 1;
      await armed(port);

      final warning = await warningMatching(
        records,
        (record) =>
            record.level == Level.WARNING &&
            record.message.contains('Crash-bundle upload failed'),
      );

      // One call: an escaped error would funnel back in and upload again.
      expect(port.bundles, hasLength(1));
      expect(warning.error, isA<StateError>());
    });
  });
}
