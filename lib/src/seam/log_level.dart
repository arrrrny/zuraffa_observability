import 'package:logging/logging.dart';

/// The log levels an OTel log exporter can be pinned to.
///
/// This enum used to live on the v7 `Zuraffa` facade; the observability
/// package owns its log pipeline, so it owns the level vocabulary too.
enum ZuraffaLogLevel {
  all,
  finest,
  finer,
  fine,
  config,
  info,
  warning,
  severe,
  shout,
  off;

  /// The `package:logging` level this maps to.
  Level toLevel() => switch (this) {
    ZuraffaLogLevel.all => Level.ALL,
    ZuraffaLogLevel.finest => Level.FINEST,
    ZuraffaLogLevel.finer => Level.FINER,
    ZuraffaLogLevel.fine => Level.FINE,
    ZuraffaLogLevel.config => Level.CONFIG,
    ZuraffaLogLevel.info => Level.INFO,
    ZuraffaLogLevel.warning => Level.WARNING,
    ZuraffaLogLevel.severe => Level.SEVERE,
    ZuraffaLogLevel.shout => Level.SHOUT,
    ZuraffaLogLevel.off => Level.OFF,
  };
}
