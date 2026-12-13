import 'dart:io';

import 'package:bistre_guard/writing_gates.dart';
import 'package:test/test.dart';

/// Writes [files] into a fresh temp repo, runs [gate], and returns its errors.
List<String> _run(
  void Function(Directory, List<String>, List<String>) gate,
  Map<String, String> files,
) {
  final root = Directory.systemTemp.createTempSync('bistre_writing_test_');
  addTearDown(() => root.deleteSync(recursive: true));
  for (final e in files.entries) {
    File('${root.path}/${e.key}')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(e.value);
  }
  final errors = <String>[];
  gate(root, files.keys.toList()..sort(), errors);
  return errors;
}

void main() {
  test('stock filler words and emoji are rejected, fixtures are data', () {
    final errors = _run(checkProse, <String, String>{
      'docs/a.md': 'Switches models Seamlessly.\n',
      'apps/bistre_app/lib/a.dart':
          '/// A robust parser.\nfinal leverageRatio = 1;\n',
      'crates/bistre-core/fixtures/sse/a.sse': 'data: seamless\n',
      'README.md': 'Fast ${String.fromCharCode(0x1F680)}\n',
      'docs/ok.md': 'Switches models without a restart.\n',
    });
    final joined = errors.join('\n');
    expect(joined, contains('docs/a.md:1 uses "Seamlessly"'));
    expect(joined, contains('a.dart:1 uses "robust"'));
    expect(joined, contains('README.md:1 has an emoji'));
    expect(errors, hasLength(3), reason: joined);
  });

  test('file and folder names are lowercase unless a tool needs the name', () {
    final errors = _run(checkFileNames, <String, String>{
      'docs/adr/ADR-0001-x.md': '',
      'docs/Design/notes.md': '',
      'apps/bistre_app/assets/fonts/Inter-Bold.ttf': '',
      'docs/my notes.md': '',
      'AGENTS.md': '',
      'CLAUDE.md': '',
      'DESIGN.md': '',
      'docs/STACK.md': '',
      'docs/DESIGN_TOKENS.md': '',
      'state/SESSION_STATE.md': '',
      'README.md': '',
      'crates/a/Cargo.toml': '',
      'apps/bistre_app/windows/CMakeLists.txt': '',
      'apps/bistre_app/android/app/src/main/AndroidManifest.xml': '',
      'apps/bistre_app/android/app/src/main/kotlin/dev/a/MainActivity.kt': '',
      '.github/ISSUE_TEMPLATE/bug_report.yml': '',
      'docs/adr/adr-0002-y.md': '',
      'apps/bistre_app/lib/folio_shell.dart': '',
    });
    final joined = errors.join('\n');
    expect(joined, contains('docs/adr/ADR-0001-x.md'));
    expect(joined, contains('docs/Design/notes.md'));
    expect(joined, contains('Inter-Bold.ttf'));
    expect(joined, contains('docs/my notes.md'));
    expect(errors, hasLength(4), reason: joined);
  });

  test(
    'structural doc budgets cap AGENTS.md, SESSION_STATE.md, and tasks.md',
    () {
      final longAgents = List<String>.generate(
        maxAgentsLines + 2,
        (i) => '${i + 1}. Rule $i',
      ).join('\n');
      final longState = List<String>.generate(
        maxSessionStateLines + 1,
        (i) => 'line $i',
      ).join('\n');
      final errors = _run(checkDocBudgets, <String, String>{
        'AGENTS.md': '$longAgents\n',
        'state/SESSION_STATE.md': '$longState\n',
        'tasks.md': '- [ ] open item\n- [v] finished item\n  - done: old evidence\n- [u] needs a device\n',
      });
      final joined = errors.join('\n');
      expect(joined, contains('AGENTS.md has ${maxAgentsLines + 2} lines'));
      expect(
        joined,
        contains('AGENTS.md lists ${maxAgentsLines + 2} numbered'),
      );
      expect(
        joined,
        contains(
          'state/SESSION_STATE.md has ${maxSessionStateLines + 1} lines',
        ),
      );
      expect(joined, contains('tasks.md:2 lists finished work'));
      expect(joined, contains('tasks.md:3 lists finished work'));
      expect(errors, hasLength(5), reason: joined);
    },
  );
}
