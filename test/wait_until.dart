import 'package:test/test.dart';

/// Polls [condition] until it holds, failing the test when it never does.
///
/// A silent give-up turns a timeout into a confusing failure on the following
/// `expect`; failing here names the condition that never became true.
Future<void> waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 2),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(
        'waitUntil timed out after $timeout'
        '${reason == null ? '' : ': $reason'}',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
