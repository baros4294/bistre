import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/gates/plan_path_verifier.dart';
import 'package:test/test.dart';

Directory _tmpRepo(Map<String, String> files) {
  final root = Directory.systemTemp.createTempSync('bistre_antigaming_');
  addTearDown(() => root.deleteSync(recursive: true));
  for (final e in files.entries) {
    File('${root.path}/${e.key}')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(e.value);
  }
  return root;
}

void main() {
  test('clippy complexity gate fails on non-complexity warnings, touched functions, and baseline growth', () {
    const sampleJson = '''
{"reason":"compiler-message","package_id":"path+file:///repo/crates/bistre-core#bistre-core@2.5.0","message":{"level":"warning","code":{"code":"clippy::too_many_lines"},"message":"this function has too many lines (90/80)","spans":[{"file_name":"crates\\\\bistre-core\\\\src\\\\legacy.rs","line_start":10,"line_end":100,"column_start":1,"is_primary":true}]}}
{"reason":"compiler-message","package_id":"path+file:///repo/crates/bistre-storage#bistre-storage@2.5.0","message":{"level":"warning","code":{"code":"clippy::needless_return"},"message":"unneeded return","spans":[{"file_name":"crates/bistre-storage/src/a.rs","line_start":5,"line_end":5,"column_start":5,"is_primary":true}]}}
''';
    final diags = parseClippyJsonLines(sampleJson);
    expect(diags, hasLength(2));

    // Non-complexity warning always hard-fails.
    final withNonComplex = evaluateClippyDiagnostics(
      diags,
      crateBaseline: const <String, int>{'bistre-core': 1, 'bistre-storage': 0},
    );
    expect(withNonComplex.isOk, isFalse);
    expect(
      withNonComplex.errors.join('\n'),
      contains('clippy::needless_return'),
    );

    // Complexity-only warning passes when untouched and within crate baseline.
    final legacyOnly = <ClippyDiagnostic>[diags.first];
    final ok = evaluateClippyDiagnostics(
      legacyOnly,
      crateBaseline: const <String, int>{'bistre-core': 1},
    );
    expect(ok.isOk, isTrue, reason: ok.errors.join('\n'));

    // Fails hard if touched by git diff.
    final diffRanges = parseGitDiffChangedRanges(
      '+++ b/crates/bistre-core/src/legacy.rs\n@@ -20,0 +25,3 @@\n',
    );
    final touched = evaluateClippyDiagnostics(
      legacyOnly,
      crateBaseline: const <String, int>{'bistre-core': 1},
      changedLineRanges: diffRanges,
    );
    expect(touched.isOk, isFalse);
    expect(touched.errors.join('\n'), contains('introduces or modifies'));

    // Fails hard if crate exceeds monotonic baseline.
    final overCap = evaluateClippyDiagnostics(
      legacyOnly,
      crateBaseline: const <String, int>{'bistre-core': 0},
    );
    expect(overCap.isOk, isFalse);
    expect(overCap.errors.join('\n'), contains('> baseline 0'));
  });

  test('verifyPlanDocuments catches nonexistent repo paths and missing just recipes while ignoring MCP methods', () {
    final root = _tmpRepo(<String, String>{
      'justfile': 'guard:\n  echo ok\nlint-rust:\n  echo ok\n',
      'crates/bistre-core/src/real.rs': 'pub fn ok() {}\n',
      'plan.md': '''
See `crates/bistre-core/src/real.rs`, `tools/list`, and `crates/bistre-core/src/ghost.rs`.
Run `just guard` and `just phantom-recipe`.
''',
    });
    final errors = verifyPlanDocuments(root, <File>[
      File('${root.path}/plan.md'),
    ]);
    final joined = errors.join('\n');
    expect(errors, hasLength(2), reason: joined);
    expect(joined, contains('crates/bistre-core/src/ghost.rs'));
    expect(joined, contains('just phantom-recipe'));
  });

  test('ci_planner.py splits Linux/Windows desktop/Rust matrices and FFI roundtrip gating', () {
    final repoRoot = File('../../AGENTS.md').existsSync()
        ? Directory('../..')
        : Directory('.');
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    Map<String, dynamic> plan(String event, List<String> paths) {
      final changed = File('${tmp.path}/changed.txt')
        ..writeAsStringSync('${paths.join('\n')}\n');
      final res = Process.runSync(
        Platform.isWindows ? 'python' : 'python3',
        <String>[
          'tools/bistre_guard/scripts/ci_planner.py',
          '--event',
          event,
          '--changed-file',
          changed.path,
        ],
        workingDirectory: repoRoot.path,
      );
      expect(res.exitCode, 0, reason: '${res.stderr}');
      final decoded = jsonDecode(res.stdout as String) as Map<String, dynamic>;
      return decoded['outputs'] as Map<String, dynamic>;
    }

    final winPkg = plan('pull_request', <String>[
      'packaging/windows/bistre.iss',
    ]);
    expect(winPkg['packaging'], 'true');
    expect(winPkg['desktop_windows'], 'true');
    expect(winPkg['desktop_linux'], 'false');
    expect(winPkg['desktop_os_matrix'], '["windows-2025"]');
    expect(winPkg['ffi_roundtrip'], 'false');

    final coreOnly = plan('pull_request', <String>[
      'crates/bistre-core/src/lib.rs',
    ]);
    expect(coreOnly['rust_linux'], 'true');
    expect(coreOnly['ffi_roundtrip'], 'false');

    final ffiEdit = plan('pull_request', <String>[
      'crates/bistre-ffi/src/lib.rs',
    ]);
    expect(ffiEdit['ffi_roundtrip'], 'true');
    expect(ffiEdit['android'], 'true');

    final dispatch = plan('workflow_dispatch', <String>['README.md']);
    expect(dispatch['rust_linux'], 'true');
    expect(dispatch['rust_windows'], 'true');
    expect(dispatch['desktop_linux'], 'true');
    expect(dispatch['desktop_windows'], 'true');
    expect(dispatch['android'], 'true');
  });
}
