/// OpenTelemetry capability for Zuraffa (optional companion package).
///
/// Spec 1653-trim-heavy-deps (issue #1661): the otel-backed tracer, failure
/// reporter, telemetry hook, and simulation span capture moved out of the
/// core package. v8 (`zuraffa_core` 8.0.0-dev.40) keeps no telemetry seam, so
/// this package owns it: `ObservabilityModule` composes the capability as a
/// `ZfaModule` from constructor-injected ports.
///
/// ## Sealed facade (issue #4)
///
/// The OTel value types a consumer needs — the span handle ([APISpan]), the
/// attribute types ([Attribute] / [Attributes]), the ambient context
/// ([Context] and [SpanContext]) and the status/span-kind enums — are
/// re-exported here, so a downstream app never imports an OTel package
/// directly.
library;

export 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart'
    show
        APISpan,
        APITracer,
        APITracerProvider,
        Attribute,
        Attributes,
        Context,
        ContextKey,
        OTel,
        SpanContext,
        SpanEvent,
        SpanId,
        SpanKind,
        SpanLink,
        SpanStatusCode,
        TraceFlags,
        TraceId,
        TraceState;

export 'src/facade.dart';
export 'src/module/observability_module.dart';
export 'src/module/observability_ports.dart';
export 'src/otel_adapter.dart';
export 'src/otel_failure_reporter.dart';
export 'src/otel_tracer.dart';
export 'src/seam/cost_snapshot.dart';
export 'src/seam/failure_report.dart';
export 'src/seam/failure_report_queue.dart';
export 'src/seam/failure_report_store.dart';
export 'src/seam/failure_reporter_registry.dart';
export 'src/seam/flight_recorder_uploader.dart';
export 'src/seam/incident_bundle_exporter.dart';
export 'src/seam/log_level.dart';
export 'src/seam/otel_log_exporter.dart';
export 'src/seam/otlp_incident_bundle_exporter.dart';
export 'src/seam/otlp_telemetry_exporter.dart';
export 'src/seam/retry_policy.dart';
export 'src/seam/span_snapshot.dart';
export 'src/seam/telemetry_span.dart';
export 'src/seam/trace_observer.dart';
export 'src/test_capture.dart';
export 'src/v8/scraper_failure_taxonomy.dart';
export 'src/v8/scraper_telemetry.dart';
export 'src/v8/span_recorder.dart';
export 'src/v8/telemetry_dimensions.dart';
export 'src/v8/telemetry_middleware.dart';
export 'src/v8/telemetry_redaction.dart';
export 'src/v8/zikzak_telemetry_fixture.dart';
