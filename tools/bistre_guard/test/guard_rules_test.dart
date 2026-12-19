import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/sloc_and_splinter_gates.dart';
import 'package:bistre_guard/sloc_report.dart';
import 'package:bistre_guard/test_hygiene_gates.dart';
import 'package:test/test.dart';

Directory _tmpRepo(Map<String, String> files) {
  final dir = Directory.systemTemp.createTempSync('bistre_guard_rules_');
  addTearDown(() => dir.deleteSync(recursive: true));
  for (final e in files.entries) {
    final f = File('${dir.path}/${e.key}')..parent.createSync(recursive: true);
    f.writeAsStringSync(e.value);
  }
  return dir;
}

void main() {
  test(
    'catches typed Future<void>.delayed while allowing Duration.zero yields',
    () {
      final files = <String, String>{
        'apps/bistre_app/test/chat/delays_test.dart': '''
import 'package:test/test.dart';
void main() {
  test('zero allowed', () async {
    await Future<void>.delayed(Duration.zero);
    expect(1 + 1, 2);
  });
  test('typed delay banned', () async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(1 + 1, 2);
  });
}
''',
      };
      final root = _tmpRepo(files);
      final errors = <String>[];
      checkTestHygiene(root, files.keys.toList(), errors);
      expect(errors, hasLength(1), reason: errors.join('\n'));
      expect(errors.single, contains('Future.delayed'));
      expect(errors.single, contains(':8 '));
    },
  );

  test('matches any gallery receiver identifier in <ident>.shoot(...)', () {
    final files = <String, String>{
      'apps/bistre_app/test/gallery_test.dart': '''
void main() {
  test('shots', () {
    harness.shoot('scene-a');
    expect(1 + 1, 2);
  });
}
''',
      'apps/bistre_app/test/goldens/linux/scene-a.png': 'png',
      'apps/bistre_app/test/goldens/linux/orphan-b.png': 'png',
    };
    final root = _tmpRepo(files);
    final errors = <String>[];
    checkTestHygiene(root, files.keys.toList(), errors);
    final joined = errors.join('\n');
    expect(joined, isNot(contains('scene-a.png')));
    expect(joined, contains('orphan-b.png'));
  });

  test('credits file-local assertion helpers in Rust and Dart test-bounds', () {
    final files = <String, String>{
      'crates/bistre-core/src/tests/links_tests.rs': '''
fn assert_links(got: &[&str], want: &[&str]) {
    assert_eq!(got, want);
}

#[test]
fn delegates_to_helper() {
    assert_links(&["a"], &["a"]);
}

#[test]
fn zero_assertions_still_fails() {
    let x = 1 + 1;
    let _y = x;
}
''',
      'apps/bistre_app/test/helper_bounds_test.dart': '''
void checkPair(int a, int b) {
  expect(a, b);
}

void main() {
  test('uses helper', () {
    checkPair(1, 1);
  });
  test('empty fails', () {
    final x = 1 + 1;
    print(x);
  });
}
''',
    };
    final root = _tmpRepo(files);
    final errors = <String>[];
    checkTestHygiene(root, files.keys.toList(), errors);
    final joined = errors.join('\n');
    expect(joined, isNot(contains('delegates_to_helper')));
    expect(joined, contains('zero_assertions_still_fails'));
    expect(joined, isNot(contains(':6 Dart test block')));
    expect(joined, contains(':9 Dart test block has 0 assertions'));
  });

  test('excludes Rust test modules from production subsystem SLOC and exempts crate-root barrels', () {
    final prodBody = List<String>.generate(
      10,
      (i) => 'pub fn f$i() -> usize { $i }',
    ).join('\n');
    final testBody = List<String>.generate(
      40,
      (i) => '#[test] fn t$i() { assert_eq!($i, $i); }',
    ).join('\n');
    const barrelLib = '''
mod a;
pub mod b;
pub use a::{Alpha, Beta};
pub fn entry() -> usize { 1 }
''';
    final files = <String, String>{
      'crates/bistre-storage/src/lib.rs': '$barrelLib\n',
      'crates/bistre-storage/src/repo.rs': '$prodBody\n',
      'crates/bistre-storage/src/tests/repo_tests.rs': '$testBody\n',
      'crates/bistre-storage/src/extra_tests.rs': '$testBody\n',
    };
    final root = _tmpRepo(files);
    final counts = measureSubsystemSloc(root, files.keys.toList());
    // barrelLib has 1 non-barrel SLOC (`pub fn entry()`); repo.rs has 10; tests excluded.
    expect(counts['crates/bistre-storage'], 11);
    expect(
      countExecutableSloc(barrelLib, isRust: true, isCrateRootBarrel: true),
      1,
    );
    expect(countExecutableSloc(barrelLib, isRust: true), 3);
  });

  test('downgrades shrunk file_lines_allowlist entries to INFO without blocking errors', () {
    final lock = <String, Object?>{
      'file_lines_allowlist': <String, int>{
        'crates/bistre-core/src/small.rs': 500,
      },
      'ratchets': <String, Object?>{},
    };
    final smallSrc = List<String>.generate(
      40,
      (i) => 'pub fn f$i() -> usize { $i }',
    ).join('\n');
    final files = <String, String>{
      '.guard/policy.lock.json': jsonEncode(lock),
      'crates/bistre-core/src/small.rs': '$smallSrc\n',
    };
    final root = _tmpRepo(files);
    final errors = <String>[];
    final infos = <String>[];
    checkMonotonicRatchets(root, files.keys.toList(), errors, infos: infos);
    expect(errors, isEmpty);
    expect(infos, hasLength(1));
    expect(infos.single, contains('shrank to 40 <= 450 SLOC'));
  });

  test('clippy_gate suppresses improved-complexity INFO on compile failure and detects FFI leaks', () {
    final evalOnFailure = evaluateClippyDiagnostics(
      const <ClippyDiagnostic>[],
      crateBaseline: const <String, int>{'bistre-storage': 9},
      hasCompileFailure: true,
    );
    expect(evalOnFailure.infos, isEmpty);

    final evalOnSuccess = evaluateClippyDiagnostics(
      const <ClippyDiagnostic>[],
      crateBaseline: const <String, int>{'bistre-storage': 9},
    );
    expect(evalOnSuccess.infos, hasLength(1));
    expect(evalOnSuccess.infos.single, contains('improved complexity'));

    // Scoped `-p bistre-ffi` passes must honor full workspace caps for transitive crates
    // without emitting spurious improved-complexity INFO for unscoped workspace dependencies.
    final scopedEval = evaluateClippyDiagnostics(
      const <ClippyDiagnostic>[
        ClippyDiagnostic(
          crateName: 'bistre-storage',
          level: 'warning',
          code: 'clippy::too_many_lines',
          filePath: 'crates/bistre-storage/src/schema.rs',
          lineStart: 1,
          lineEnd: 90,
          columnStart: 1,
          message: 'too many lines',
        ),
      ],
      crateBaseline: const <String, int>{'bistre-ffi': 0, 'bistre-storage': 9},
      infoScope: const <String>{'bistre-ffi'},
    );
    expect(scopedEval.isOk, isTrue);
    expect(scopedEval.infos, isEmpty);

    final leaked = findForbiddenFfiTreeDeps('''
bistre-ffi v2.5.0
├── bistre-ipc-client v2.5.0
├── rusqlite v0.39.0
└── reqwest v0.12.0
''');
    expect(leaked, hasLength(2));
    expect(
      findForbiddenFfiTreeDeps(
        'bistre-ffi v2.5.0\n└── bistre-ipc-client v2.5.0\n',
      ),
      isEmpty,
    );
  });

  test('inspectFilesSloc reports OK headroom and OVER caps accurately', () {
    final longSrc = List<String>.generate(
      455,
      (i) => 'final v$i = $i;',
    ).join('\n');
    final files = <String, String>{
      'apps/bistre_app/lib/ok.dart': 'int ok() => 1;\n',
      'apps/bistre_app/lib/over.dart': '$longSrc\n',
    };
    final root = _tmpRepo(files);
    final report = inspectFilesSloc(root, <String>[
      'apps/bistre_app/lib/ok.dart',
      'apps/bistre_app/lib/over.dart',
    ]);
    expect(report[0].isOverCap, isFalse);
    expect(report[0].describe(), contains('OK  '));
    expect(report[1].isOverCap, isTrue);
    expect(report[1].describe(), contains('OVER'));
  });
}
