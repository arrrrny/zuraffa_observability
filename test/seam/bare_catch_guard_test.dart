import 'dart:io';

import 'package:test/test.dart';

/// Regression lock for issue #30's acceptance criterion:
/// `grep -rn "catch (" lib/ | grep -v "on "` must return **0 lines**.
///
/// Every catch in `lib/` is an explicit typed clause (`on Type ...`); a bare
/// `catch (e)` / `catch (e, st)` / `catch (_)` is a violation. The mirror of
/// the acceptance grep keeps this test exactly aligned with the criterion.
void main() {
  test('lib/ contains no bare catch clauses (issue #30 acceptance)', () {
    final libDir = Directory('lib');
    if (!libDir.existsSync()) {
      fail('lib/ not found — run from the package root');
    }

    final violations = <String>[];
    final files = <String>[];
    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is File && entity.path.endsWith('.dart')) {
        files.add(entity.path);
      }
    }
    files.sort();

    for (final path in files) {
      final lines = File(path).readAsLinesSync();
      for (var index = 0; index < lines.length; index++) {
        final line = lines[index];
        if (line.contains('catch (') && !line.contains('on ')) {
          violations.add('$path:${index + 1}: ${line.trim()}');
        }
      }
    }

    expect(
      violations,
      isEmpty,
      reason:
          'bare catch clauses found — issue #30 requires typed clauses:\n'
          '${violations.join('\n')}',
    );
  });
}
