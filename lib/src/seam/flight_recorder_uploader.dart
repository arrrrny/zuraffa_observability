import 'package:zuraffa_core/zuraffa_core.dart';

import '../module/observability_ports.dart';

/// Wires a [ZfaFlightRecorder] to an [IncidentBundleUploadPort] (issue #17).
///
/// The recorder owns the ring buffer and the artifact, the port owns delivery:
/// this class is the one step between them, so a crash handler has a single
/// call to make. [uploadIncident] freezes the ring into a [ZfaIncidentBundle]
/// (with the crash that triggered it, when there is one) and hands it to the
/// port.
final class FlightRecorderUploader {
  /// Creates the wire over [recorder] and [port].
  ///
  /// [appVersion] and [bootId] identify the build and the process boot inside
  /// every exported bundle.
  FlightRecorderUploader({
    required this.recorder,
    required this.port,
    required this.appVersion,
    this.bootId,
  });

  /// The recorder whose ring is exported.
  final ZfaFlightRecorder recorder;

  /// The destination the exported bundle is uploaded to.
  final IncidentBundleUploadPort port;

  /// The application version stamped into every bundle.
  final String appVersion;

  /// The process boot identity stamped into every bundle, when known.
  final String? bootId;

  /// Exports the recorder's ring and uploads it.
  ///
  /// [failure] is the crash that triggered the upload, when there is one: it
  /// is redacted by the recorder and carried inside the bundle so a replay
  /// sees the terminal verdict.
  Future<Result<void, AppFailure>> uploadIncident({
    AppFailure? failure,
    required ZfaContext context,
  }) async {
    final ZfaIncidentBundle bundle;
    try {
      bundle = recorder.export(
        appVersion: appVersion,
        bootId: bootId,
        failure: failure,
      );
    } on Object catch (error, stackTrace) {
      // The recorder's persistence seam is I/O and can throw: keep the typed
      // contract so a crash handler never sees a raw error from here.
      return Result.err(AppFailure.from(error, stackTrace));
    }
    return port.uploadIncidentBundle(bundle, context: context);
  }
}
