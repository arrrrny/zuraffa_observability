import 'package:zuraffa_core/zuraffa_core.dart';

/// Ships one exported [ZfaIncidentBundle] to its destination (issue #17).
///
/// The bundle is the canonical `.zfa.trace.json` artifact a
/// [ZfaFlightRecorder] freezes on a crash, so an implementation forwards the
/// artifact as a whole: converting it into spans would lose the timeline's
/// non-span records and the replayable verdict state.
abstract interface class IncidentBundleExporter {
  /// Uploads [bundle], answering `true` when the destination accepted it.
  Future<bool> upload(ZfaIncidentBundle bundle);
}
