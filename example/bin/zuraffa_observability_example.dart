// Self-verifying runnable example for zuraffa_observability.
// Exercises REQ-01..REQ-08 from ../EXAMPLE_PLAN.md completely offline using
// in-memory span capture and an ephemeral loopback HttpServer.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:zuraffa_core/zuraffa_core.dart';
import 'package:zuraffa_observability/zuraffa_observability.dart';

final class _AssertionFailure implements Exception {
  _AssertionFailure(this.message);
  final String message;

  @override
  String toString() => message;
}

void _check(bool condition, String message) {
  if (!condition) {
    throw _AssertionFailure(message);
  }
}

void _pass(String reqId, String title) {
  stdout.writeln('[PASS] $reqId: $title');
}

final class _RecordingReporter extends FailureReporter {
  _RecordingReporter(this.reporterId, {this.shouldThrow = false});

  final String reporterId;
  final bool shouldThrow;
  final List<FailureReport> reports = [];
  int failCallsRemaining = 0;

  @override
  String get id => reporterId;

  @override
  Future<void> reportBatch(List<FailureReport> batch) async {
    if (shouldThrow) {
      throw StateError('simulated reporter failure');
    }
    if (failCallsRemaining > 0) {
      failCallsRemaining -= 1;
      throw StateError('transient failure');
    }
    reports.addAll(batch);
  }
}

final class _LoopbackOtlpServer {
  _LoopbackOtlpServer(this.server);

  final HttpServer server;
  final List<({String path, String body, Map<String, String> headers})>
  requests = [];
  int statusCode = 200;

  Uri get baseUri => Uri.parse('http://127.0.0.1:${server.port}');

  static Future<_LoopbackOtlpServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wrapper = _LoopbackOtlpServer(server);
    unawaited(
      server.forEach((request) async {
        final body = await utf8.decoder.bind(request).join();
        final headers = <String, String>{};
        request.headers.forEach((name, values) {
          headers[name.toLowerCase()] = values.join(',');
        });
        wrapper.requests.add((
          path: request.uri.path,
          body: body,
          headers: headers,
        ));
        request.response.statusCode = wrapper.statusCode;
        request.response.write('{}');
        await request.response.close();
      }),
    );
    return wrapper;
  }

  Future<void> close() => server.close(force: true);
}

final class _FakeIncidentExporter implements IncidentBundleExporter {
  _FakeIncidentExporter({this.succeed = true});
  final bool succeed;
  int uploads = 0;

  @override
  Future<bool> upload(ZfaIncidentBundle bundle) async {
    uploads += 1;
    return succeed;
  }
}

Future<void> _runReq01(OtelAdapter adapter) async {
  // Verify pubspec does not directly depend on dartastic_opentelemetry.
  final pubspec = File(
    '${File.fromUri(Platform.script).parent.parent.path}/pubspec.yaml',
  ).readAsStringSync();
  _check(
    !pubspec.contains('dartastic_opentelemetry'),
    'example/pubspec.yaml must not list dartastic_opentelemetry directly',
  );

  // Exercise all 17 re-exported dartastic_opentelemetry facade symbols.
  final OTel _ = OTel();
  final TraceId traceId = OTel.traceId();
  final SpanId spanId = OTel.spanId();
  final TraceFlags traceFlags = OTel.traceFlags(TraceFlags.SAMPLED_FLAG);
  final TraceState traceState = TraceState.empty().put('env', 'example');
  final SpanContext spanContext = OTel.spanContext(
    traceId: traceId,
    spanId: spanId,
    traceFlags: traceFlags,
    traceState: traceState,
  );
  final Attribute<String> attr = OTel.attributeString('demo.key', 'demo.val');
  final Attributes attrs = OTel.attributes([attr]);
  final SpanEvent event = OTel.spanEvent('demo.event', attrs);
  final SpanLink link = OTel.spanLink(spanContext, attributes: attrs);
  final ContextKey<String> ctxKey = OTel.contextKey<String>('demo.ctx');
  final Context otelCtx = OTel.context(spanContext: spanContext)
      .copyWith(ctxKey, 'ok');
  const SpanKind kind = SpanKind.internal;
  const SpanStatusCode statusCode = SpanStatusCode.Ok;

  _check(traceId.isValid && spanId.isValid, 'OTel IDs should be valid');
  _check(spanContext.isValid, 'OTel SpanContext should be valid');
  _check(event.name == 'demo.event', 'OTel SpanEvent mismatch');
  _check(link.spanContext.isValid, 'OTel SpanLink mismatch');
  _check(otelCtx.get(ctxKey) == 'ok', 'OTel Context value mismatch');
  _check(
    kind == SpanKind.internal && statusCode == SpanStatusCode.Ok,
    'OTel enums mismatch',
  );

  // Verify APITracerProvider / APITracer / APISpan types resolve through facade.
  final APITracerProvider provider = otelTracerProvider();
  final APITracer apiTracer = provider.getTracer('req01');
  final APISpan apiSpan = apiTracer.startSpan('req01.facade');
  apiSpan.addEvent(event);
  apiSpan.end();
  _check(adapter.hasSpan('req01.facade'), 'Facade APISpan was not captured');

  // Module & facade lifecycle.
  final registry = FailureReporterRegistry();
  final obs = ZuraffaObservability(
    failureRegistry: registry,
    traceObserver: OtelTracer.instance,
  );
  final observer1 = obs.init();
  final observer2 = obs.init();
  _check(identical(observer1, observer2), 'init() should be idempotent');

  final zone1 = await obs.installGlobalErrorCapture(reportUncaughtAsSpan: true);
  final zone2 = await obs.installGlobalErrorCapture(reportUncaughtAsSpan: true);
  _check(
    identical(zone1, zone2),
    'installGlobalErrorCapture() must be idempotent',
  );
  _check(identical(obs.captureZone, zone1), 'captureZone getter mismatch');
  obs.resetCaptureForTesting();

  final module = ObservabilityModule(
    failureRegistry: registry,
    traceObserver: OtelTracer.instance,
  );
  final ObservabilityPort portRef = module.failurePort;
  _check(portRef.id.isNotEmpty, 'ObservabilityPort.id empty');
  final start1 = await module.start(ZfaContext.root());
  final start2 = await module.start(ZfaContext.root());
  _check(start1.isOk && start2.isOk, 'ObservabilityModule start failed');
  await module.stop();
  await module.stop();

  final classified = classifyObservabilityFailure(
    SocketException('offline'),
    StackTrace.current,
  );
  _check(
    classified is AppFailure,
    'classifyObservabilityFailure returned null',
  );

  await obs.disposeFailureReporters();
  adapter.reset();
  _pass('REQ-01', 'Facade, Module & Sealed OTel Re-exports');
}

Future<void> _runReq02(OtelAdapter adapter) async {
  final SimulationSpanCapture capture = adapter;

  final tracer = OtelTracer.instance;
  final parent = tracer.startSpan(
    'req02.parent',
    attributes: OTel.attributesFromMap({'stage': 'outer'}),
  );
  final child = tracer.startSpan(
    'req02.child',
    parentContext: OTel.context(spanContext: parent.spanContext),
  );
  tracer.setAttribute(child, OTel.attributeString('role', 'inner'));
  tracer.addEvent(child, 'step.done');
  tracer.endSpanWithError(child, StateError('boom'), StackTrace.current);
  tracer.endSpan(parent);

  _check(capture.spanNames.contains('req02.parent'), 'Missing parent span');
  _check(capture.spanNames.contains('req02.child'), 'Missing child span');
  final SpanSnapshot? childSnap = capture.byName('req02.child');
  _check(childSnap != null, 'SpanSnapshot for req02.child missing');
  _check(
    childSnap!.attributes['role'] == 'inner',
    'Child span attribute missing: ${childSnap.attributes}',
  );

  // TelemetrySpan lifecycle check.
  final tParent = TelemetrySpan(operation: 't.parent');
  final tChild = TelemetrySpan(operation: 't.child', parent: tParent);
  tChild.setAttribute('k', 'v');
  tChild.end();
  tParent.end();
  _check(
    tChild.isEnded &&
        tParent.isEnded &&
        tChild.traceId == tParent.traceId &&
        tChild.parentSpanId == tParent.spanId,
    'TelemetrySpan parent/child lineage mismatch',
  );

  // NoOpTraceObserver accepts zero side effects.
  const TraceObserver noop = NoOpTraceObserver();
  _check(
    noop.currentSpanId == null && noop.currentTraceId == null,
    'NoOpTraceObserver should expose null IDs',
  );
  TraceObserver.instance = noop;
  TraceObserver.resetToDefault();

  // OtelFailureReporter constructs and safely reports without active span.
  final loopback = await _LoopbackOtlpServer.start();
  try {
    final reporter = OtelFailureReporter(
      collectorEndpoint: loopback.baseUri,
      serviceName: 'req02-reporter',
    );
    await reporter.initialize();
    await reporter.reportBatch([
      FailureReport(
        failure: AppFailure.unexpected(message: 'no active span probe'),
        timestamp: DateTime.utc(2026, 12, 27),
      ),
    ]);
    await reporter.dispose();
  } finally {
    await loopback.close();
  }

  capture.reset();
  _check(capture.captured.isEmpty, 'SimulationSpanCapture.reset failed');
  _pass('REQ-02', 'Tracer, Adapter, Reporter & Capture');
}

Future<void> _runReq03(_LoopbackOtlpServer loopback) async {
  final ctx = ZfaContext.root();

  final registry = FailureReporterRegistry();
  final rec = _RecordingReporter('req03-rec');
  registry.configure(flushInterval: const Duration(milliseconds: 20));
  await registry.register(rec);
  final FailureReportingPort failurePort = RegistryFailureReportingPort(
    registry,
  );
  final reportRes = await failurePort.reportFailure(
    AppFailure.unexpected(message: 'port failure'),
    context: ctx,
  );
  await registry.flush();
  _check(
    reportRes.isOk && rec.reports.length == 1,
    'RegistryFailureReportingPort failed',
  );

  final portReporter = PortFailureReporter(failurePort, ctx);
  await portReporter.reportBatch([
    FailureReport(
      failure: AppFailure.unexpected(message: 'delegated'),
      timestamp: DateTime.utc(2026, 12, 27),
    ),
  ]);
  await registry.flush();
  _check(rec.reports.length == 2, 'PortFailureReporter did not delegate');
  await registry.dispose();

  final inMemory = InMemoryTelemetrySpanExporter();
  final SpanExportPort spanPort = ExporterSpanExportPort(inMemory);
  final span = TelemetrySpan(operation: 'req03.span')..end();
  final spanRes = await spanPort.exportSpan(span, context: ctx);
  _check(
    spanRes.isOk && inMemory.byOperation('req03.span').length == 1,
    'ExporterSpanExportPort failed',
  );

  final logExporter = OtelLogExporter(
    collectorBaseEndpoint: loopback.baseUri,
    serviceName: 'req03-logs',
  );
  final LogExportPort logPort = OtelLogExportPort(logExporter);
  _check(
    (await logPort.startLogExport(context: ctx)).isOk,
    'startLogExport failed',
  );
  _check((await logPort.flushLogs(context: ctx)).isOk, 'flushLogs failed');
  _check(
    (await logPort.stopLogExport(context: ctx)).isOk,
    'stopLogExport failed',
  );
  await logExporter.dispose();

  final okBundleExporter = _FakeIncidentExporter(succeed: true);
  final IncidentBundleUploadPort okBundlePort =
      ExporterIncidentBundleUploadPort(okBundleExporter);
  final recorder = ZfaFlightRecorder(
    clock: const ZfaSystemClock(),
    maxEntries: 16,
    maxBytes: 16 * 1024,
  );
  recorder.recordFailure(
    AppFailure.unexpected(message: 'incident'),
    traceId: 'trace-req03',
  );
  final bundle = recorder.export(
    appVersion: '1.0.0',
    bootId: 'boot-1',
    failure: AppFailure.unexpected(message: 'incident'),
  );
  _check(
    (await okBundlePort.uploadIncidentBundle(bundle, context: ctx)).isOk,
    'ExporterIncidentBundleUploadPort ok path failed',
  );

  // Probe HTTP 500 error mapping through ExporterIncidentBundleUploadPort.
  loopback.statusCode = 500;
  try {
    final otlpBundleExporter = OtlpIncidentBundleExporter(
      collectorBaseEndpoint: loopback.baseUri,
      serviceName: 'req03-fail',
    );
    final failingPort = ExporterIncidentBundleUploadPort(otlpBundleExporter);
    final failRes = await failingPort.uploadIncidentBundle(
      bundle,
      context: ctx,
    );
    _check(
      failRes.isErr,
      'ExporterIncidentBundleUploadPort should return Err on HTTP 500',
    );
    await otlpBundleExporter.dispose();
  } finally {
    loopback.statusCode = 200;
  }

  _pass('REQ-03', 'Port Seams & Concrete Adapters');
}

Future<void> _runReq04() async {
  // Retry policies.
  const exp = ExponentialBackoffRetryPolicy(
    initialDelay: Duration(milliseconds: 10),
    multiplier: 2.0,
    maxInterval: Duration(milliseconds: 25),
    maxRetries: 3,
  );
  final d1 = exp.nextDelay(0, Duration.zero)!;
  final d2 = exp.nextDelay(1, d1)!;
  final d3 = exp.nextDelay(2, d2)!;
  final d4 = exp.nextDelay(3, d3);
  _check(
    d1 <= d2 && d2 <= d3 && d3.inMilliseconds <= 25 && d4 == null,
    'ExponentialBackoffRetryPolicy mismatch',
  );

  const fixed = FixedIntervalRetryPolicy(
    interval: Duration(milliseconds: 15),
    maxRetries: 2,
  );
  _check(
    fixed.nextDelay(0, Duration.zero) == const Duration(milliseconds: 15) &&
        fixed.nextDelay(1, Duration.zero) == const Duration(milliseconds: 15) &&
        fixed.nextDelay(2, Duration.zero) == null,
    'FixedIntervalRetryPolicy mismatch',
  );

  const noRetry = NoRetryPolicy();
  _check(
    noRetry.nextDelay(0, Duration.zero) == null,
    'NoRetryPolicy should stop after attempt 0',
  );

  // Registry isolates failing reporter from healthy reporter.
  final registry = FailureReporterRegistry();
  final bad = _RecordingReporter('bad', shouldThrow: true);
  final good = _RecordingReporter('good');
  registry.configure(flushInterval: const Duration(milliseconds: 10));
  await registry.register(bad);
  await registry.register(good);
  registry.reportFailure(
    AppFailure.unexpected(message: 'isolated failure'),
    attributes: {'scope': 'req04'},
  );
  await registry.flush();
  _check(
    good.reports.length == 1,
    'Healthy reporter did not receive isolated report',
  );
  await registry.dispose();

  // FailureReportQueue + FailureReportStore persistence.
  final tempDir = Directory.systemTemp.createTempSync('zobs_queue_');
  try {
    final store = FailureReportStore(filePath: '${tempDir.path}/queue.json');
    final target = _RecordingReporter('queue-target');
    target.failCallsRemaining = 1;
    final queue = FailureReportQueue(
      reporters: [target],
      retryPolicy: const NoRetryPolicy(),
      store: store,
      flushInterval: const Duration(hours: 1),
    );
    await queue.flush(); // Empty flush probe.
    queue.enqueue(
      FailureReport(
        failure: AppFailure.unexpected(message: 'queued'),
        timestamp: DateTime.utc(2026, 12, 27),
      ),
    );
    await queue.flush();
    target.failCallsRemaining = 0;
    queue.enqueue(
      FailureReport(
        failure: AppFailure.unexpected(message: 'delivered'),
        timestamp: DateTime.utc(2026, 12, 27),
      ),
    );
    await queue.flush();
    _check(
      target.reports.length == 1,
      'Queue should deliver report once healthy',
    );
    await queue.dispose();
  } finally {
    tempDir.deleteSync(recursive: true);
  }

  _pass('REQ-04', 'Failure Queue, Store, Registry & Retry');
}

Future<void> _runReq05(_LoopbackOtlpServer loopback) async {
  loopback.requests.clear();
  loopback.statusCode = 200;

  // Verify ZuraffaLogLevel maps every level to logging.Level.
  for (final level in ZuraffaLogLevel.values) {
    final mapped = level.toLevel();
    _check(
      mapped.name.isNotEmpty,
      'ZuraffaLogLevel.$level mapped to empty name',
    );
  }

  // OtlpTelemetryExporter: empty flush probe + span export.
  final telemetryExporter = OtlpTelemetryExporter(
    collectorBaseEndpoint: loopback.baseUri,
    serviceName: 'req05-service',
  );
  await telemetryExporter.flush();
  _check(
    loopback.requests.isEmpty,
    'Empty OtlpTelemetryExporter flush should skip network POST',
  );

  final span = TelemetrySpan(
    operation: 'req05.op',
    attributes: {'channel': 'trendyol'},
  )..end();
  telemetryExporter.export(span);
  await telemetryExporter.flush();
  final traceReqs = loopback.requests
      .where((r) => r.path == '/v1/traces')
      .toList();
  final metricReqs = loopback.requests
      .where((r) => r.path == '/v1/metrics')
      .toList();
  _check(traceReqs.isNotEmpty, 'Expected POST to /v1/traces');
  _check(
    traceReqs.first.body.contains('req05.op'),
    '/v1/traces body missing span operation name',
  );
  _check(metricReqs.isNotEmpty, 'Expected POST to /v1/metrics');

  // OtelLogExporter -> /v1/logs.
  final logExporter = OtelLogExporter(
    collectorBaseEndpoint: loopback.baseUri,
    serviceName: 'req05-service',
    remoteLogLevel: ZuraffaLogLevel.info,
  );
  logExporter.start();
  Logger('Req05Logger').warning('sample warning for OTLP logs');
  await logExporter.flush();
  await logExporter.dispose();
  _check(
    loopback.requests.any(
      (r) => r.path == '/v1/logs' && r.body.contains('sample warning'),
    ),
    'Expected POST to /v1/logs with warning log record',
  );

  // FlightRecorderUploader + OtlpIncidentBundleExporter -> /v1/logs.
  final bundleExporter = OtlpIncidentBundleExporter(
    collectorBaseEndpoint: loopback.baseUri,
    serviceName: 'req05-service',
  );
  final recorder = ZfaFlightRecorder(
    clock: const ZfaSystemClock(),
    maxEntries: 16,
    maxBytes: 16 * 1024,
  );
  recorder.recordFailure(
    AppFailure.unexpected(message: 'crash'),
    traceId: 'trace-req05',
  );
  final uploader = FlightRecorderUploader(
    appVersion: '8.0.0',
    bootId: 'boot-req05',
    port: ExporterIncidentBundleUploadPort(bundleExporter),
    recorder: recorder,
  );
  final upOk = await uploader.uploadIncident(
    context: ZfaContext.root(),
    failure: AppFailure.unexpected(message: 'crash'),
  );
  _check(upOk.isOk, 'FlightRecorderUploader ok path failed');

  // HTTP 500 path fails cleanly without throwing.
  loopback.statusCode = 500;
  final upFail = await uploader.uploadIncident(
    context: ZfaContext.root(),
    failure: AppFailure.unexpected(message: 'crash-500'),
  );
  _check(upFail.isErr, 'FlightRecorderUploader should return Err on HTTP 500');

  await bundleExporter.dispose();
  await telemetryExporter.dispose();
  loopback.statusCode = 200;

  _pass('REQ-05', 'OTLP HTTP Exporters & Flight Recorder');
}

Future<void> _runReq06() async {
  final exporter = InMemoryTelemetrySpanExporter();
  final telemetry = ScraperTelemetry(ZfaContext.root(), exporter: exporter);

  await telemetry.stage<void>(
    operation: 'scrape.product',
    attributes: {
      'seller.channel': SellerChannel.trendyol.label,
      'page.type': PageType.product.label,
      'cache.result': CacheResult.miss.label,
      'cache.freshness': Freshness.stale.label,
      'retry.attempt': RetryAttempt.of(1).label,
    },
    body: (outer) async {
      await telemetry.retry<void>(
        operation: 'scrape.fetch',
        maxRetries: 1,
        body: (attempt, span) async {
          telemetry.recordCostOnce(
            'fetch:1',
            inputTokens: 120,
            outputTokens: 30,
            cost: 0.02,
          );
          telemetry.recordCostOnce(
            'fetch:1',
            inputTokens: 120,
            outputTokens: 30,
            cost: 0.02,
          );
          if (attempt == 0) {
            throw const ScraperFailure(
              kind: ScraperFailureKind.timeout,
              message: 'first attempt timed out',
              retryable: true,
            );
          }
        },
      );
      telemetry.receipt(operation: 'scrape.commit');
    },
  );

  // Verify exactly-once cost accounting across retry.
  final ZfaCostSnapshot cost = telemetry.costSnapshot;
  _check(
    cost.inputTokens == 120 &&
        cost.outputTokens == 30 &&
        cost.totalTokens == 150 &&
        cost.cost == 0.02,
    'Cost should be recorded exactly once: $cost',
  );
  _check(
    exporter.firstByOperation('scrape.product') != null &&
        exporter.firstByOperation('scrape.commit') != null,
    'Missing expected causal scraper spans: ${exporter.operations}',
  );
  _check(RetryAttempt.none.label.isNotEmpty, 'RetryAttempt.none label empty');
  for (final kind in ScraperFailureKind.values) {
    final failure = ScraperFailure(kind: kind, message: 'msg');
    _check(
      failure.code.isNotEmpty && failure.label.isNotEmpty,
      'ScraperFailureKind.$kind empty metadata',
    );
  }
  final fromApp = ScraperFailure.fromAppFailure(
    AppFailure.network(message: 'off'),
  );
  final fromObj = ScraperFailure.fromObject(StateError('err'));
  _check(
    fromApp.kind == ScraperFailureKind.network && fromObj.message.isNotEmpty,
    'ScraperFailure constructors failed',
  );

  _pass('REQ-06', 'v8 Scraper Telemetry & Cost');
}

Future<void> _runReq07() async {
  final exporter = InMemoryTelemetrySpanExporter();
  final middleware = OtelTelemetryMiddleware<String, String>(
    exporter: exporter,
    operation: 'req07.usecase',
    redactionPolicy: RedactionTrustPolicy.strict,
    attributes: {
      'Authorization': 'Bearer super-secret-token',
      'Set-Cookie': 'session=abc123',
      'note': 'ok',
    },
  );

  final okRes = await middleware.intercept(
    'input',
    ZfaContext.root(),
    (input, ctx) async => Ok<String, AppFailure>('ok:$input'),
  );
  _check(
    okRes.isOk && okRes.valueOrNull == 'ok:input',
    'Middleware altered Ok value',
  );

  final errRes = await middleware.intercept(
    'bad',
    ZfaContext.root(),
    (input, ctx) async =>
        Err<String, AppFailure>(AppFailure.policyDenied(message: 'denied')),
  );
  _check(errRes.isErr, 'Middleware altered Err value');

  final captured = exporter.byOperation('req07.usecase').toList();
  _check(
    captured.length == 2,
    'Expected 2 middleware spans, got ${captured.length}',
  );
  final serializedAttrs = jsonEncode(captured.first.attributes);
  _check(
    !serializedAttrs.contains('super-secret-token') &&
        !serializedAttrs.contains('session=abc123'),
    'Middleware leaked unredacted secrets: $serializedAttrs',
  );

  // Exercise TelemetryRedaction directly across both trust policies.
  final redactedStrict = TelemetryRedaction.redactAttributes({
    'authorization': 'Bearer secret',
    'cookie': 'sid=999',
    'email': 'alice@example.com',
  }, policy: RedactionTrustPolicy.strict);
  final redactedStandard = TelemetryRedaction.redactAttributes({
    'authorization': 'Bearer secret',
    'safe': 'value',
  }, policy: RedactionTrustPolicy.standard);
  _check(
    redactedStrict['authorization'] == TelemetryRedaction.redacted &&
        redactedStrict['cookie'] == TelemetryRedaction.redacted,
    'Strict redaction failed: $redactedStrict',
  );
  _check(
    redactedStandard['authorization'] == TelemetryRedaction.redacted &&
        redactedStandard['safe'] == 'value',
    'Standard redaction failed: $redactedStandard',
  );
  _check(
    TelemetryRedaction.cookie('sid=1') == TelemetryRedaction.redacted &&
        TelemetryRedaction.credential('tok') == TelemetryRedaction.redacted &&
        TelemetryRedaction.pii('a@b.com') == TelemetryRedaction.redacted &&
        TelemetryRedaction.rawContent('<html>') == TelemetryRedaction.redacted,
    'TelemetryRedaction helper returned unredacted value',
  );
  _check(
    !TelemetryRedaction.url('https://example.com/item?token=xyz')
        .contains('xyz'),
    'TelemetryRedaction.url leaked query secret',
  );
  _check(
    !TelemetryRedaction.uri(Uri.parse('https://example.com/p?api_key=abc'))
        .contains('abc'),
    'TelemetryRedaction.uri leaked query secret',
  );

  _pass('REQ-07', 'Middleware & Redaction Policy');
}

Future<void> _runReq08() async {
  final exporter = InMemoryTelemetrySpanExporter();
  final telemetry = ScraperTelemetry(ZfaContext.root(), exporter: exporter);

  // Built-in fixture replay.
  final built = ZikZakTelemetryFixture.build();
  _check(
    built.name.isNotEmpty && built.steps.isNotEmpty,
    'Built fixture empty',
  );
  await built.replay(telemetry);

  // Explicit custom step fixture.
  final custom = ZikZakTelemetryFixture('req08-custom', [
    ZikZakTelemetryStep('custom.step', (t) async {
      t.receipt(operation: 'zikzak.custom.receipt');
    }),
  ]);
  await custom.replay(telemetry);
  _check(
    exporter.firstByOperation('zikzak.custom.receipt') != null,
    'Custom ZikZakTelemetryStep did not emit receipt',
  );

  // Direct runZikZakPriceHydration: expired cache -> fetch -> patch commit.
  const previous = ZikZakPrice(sku: 'SKU-1', amount: 100.0, currency: 'TRY');
  const fresh = ZikZakPrice(sku: 'SKU-1', amount: 120.0, currency: 'TRY');
  var committed = false;
  final hydrated = await runZikZakPriceHydration(
    telemetry,
    listingKey: 'sku-1',
    channel: SellerChannel.zikzak,
    readCache: (_) async =>
        const ZikZakCacheEntry(price: previous, freshness: Freshness.expired),
    fetchFresh: (_) async => fresh,
    commitPatch: (f, p) async {
      committed = f == fresh && p == previous;
    },
  );
  _check(
    hydrated == fresh && committed,
    'Hydration did not commit fresh price',
  );
  _check(
    exporter.firstByOperation('price.cache.lookup') != null &&
        exporter.firstByOperation('price.hydrate') != null &&
        exporter.firstByOperation('price.patch.commit') != null,
    'Missing expected ZikZak hydration spans: ${exporter.operations}',
  );

  _pass('REQ-08', 'ZikZak Telemetry Fixture');
}

Future<void> main() async {
  final adapter = OtelAdapter();
  await initializeOtelForCapture(adapter, serviceName: 'zuraffa-obs-example');
  final loopback = await _LoopbackOtlpServer.start();
  try {
    await _runReq01(adapter);
    await _runReq02(adapter);
    await _runReq03(loopback);
    await _runReq04();
    await _runReq05(loopback);
    await _runReq06();
    await _runReq07();
    await _runReq08();
  } finally {
    await loopback.close();
  }
  stdout.writeln('ALL CHECKS PASSED');
  exit(0);
}
