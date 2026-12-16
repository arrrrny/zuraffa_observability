/// Resolves one OTLP signal endpoint from a collector base endpoint.
///
/// A base that already carries a signal path (`/v1/traces`, `/v1/metrics`,
/// `/v1/logs`, …) is re-rooted onto [signal], so switching signal never
/// doubles the version prefix. A base without one gets [signal] appended,
/// tolerating a trailing slash. Every OTLP exporter in the package derives
/// its endpoints through this single definition.
Uri otlpEndpointFor(Uri collectorBaseEndpoint, String signal) {
  final path = collectorBaseEndpoint.path;
  final signalIndex = path.indexOf('/v1/');
  if (signalIndex >= 0) {
    return collectorBaseEndpoint.replace(
      path: '${path.substring(0, signalIndex)}$signal',
    );
  }
  return collectorBaseEndpoint.replace(
    path: path.endsWith('/') ? '$path${signal.substring(1)}' : '$path$signal',
  );
}
