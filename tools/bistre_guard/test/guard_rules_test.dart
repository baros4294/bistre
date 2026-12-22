import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/gates/plan_path_verifier.dart';
import 'package:bistre_guard/gates/test_quality_gates.dart';
import 'package:bistre_guard/guard_violation.dart';
import 'package:test/test.dart';

void main() {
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

  test('runtime budget gate enforces <= 10.0s per logical test file in single-isolate JSON reports', () {
    final ndjson = <String>[
      jsonEncode(<String, Object?>{
        'type': 'suite',
        'suite': <String, Object?>{
          'id': 0,
          'path': 'test/all_tests_runner.dart',
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'group',
        'group': <String, Object?>{'id': 1, 'suiteID': 0, 'name': ''},
      }),
      jsonEncode(<String, Object?>{
        'type': 'group',
        'group': <String, Object?>{
          'id': 2,
          'suiteID': 0,
          'name': 'chat/fast_test.dart',
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'group',
        'group': <String, Object?>{
          'id': 3,
          'suiteID': 0,
          'name': 'chat/slow_test.dart',
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testStart',
        'time': 0,
        'test': <String, Object?>{
          'id': 10,
          'suiteID': 0,
          'name': 'loading test/all_tests_runner.dart',
          'groupIDs': <int>[],
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testDone',
        'time': 25000,
        'testID': 10,
        'hidden': true,
      }),
      jsonEncode(<String, Object?>{
        'type': 'testStart',
        'time': 25000,
        'test': <String, Object?>{
          'id': 11,
          'suiteID': 0,
          'name': 'chat/fast_test.dart ok',
          'groupIDs': <int>[1, 2],
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testDone',
        'time': 26500,
        'testID': 11,
        'hidden': false,
      }),
      jsonEncode(<String, Object?>{
        'type': 'testStart',
        'time': 26500,
        'test': <String, Object?>{
          'id': 12,
          'suiteID': 0,
          'name': 'chat/slow_test.dart sluggish',
          'groupIDs': <int>[1, 3],
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testDone',
        'time': 37200,
        'testID': 12,
        'hidden': false,
      }),
    ].join('\n');

    final report = checkFlutterTestSuiteRuntimes(ndjson);
    expect(report.isValid, isFalse);
    expect(report.suiteDurationsMs['chat/fast_test.dart'], 1500);
    expect(report.suiteDurationsMs['chat/slow_test.dart'], 10700);
    expect(report.violations, hasLength(1));
    expect(report.violations.single, contains('chat/slow_test.dart'));
    expect(fixHintForRule('test-runtime'), isNotEmpty);
  });

  test('runtime budget gate handles multi-isolate JSON reports and fails closed on empty output', () {
    final ndjson = <String>[
      jsonEncode(<String, Object?>{
        'type': 'suite',
        'suite': <String, Object?>{
          'id': 5,
          'path': 'test/feed_paging_test.dart',
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testStart',
        'time': 100,
        'test': <String, Object?>{
          'id': 20,
          'suiteID': 5,
          'name': 'pages cleanly',
          'groupIDs': <int>[],
        },
      }),
      jsonEncode(<String, Object?>{
        'type': 'testDone',
        'time': 900,
        'testID': 20,
        'hidden': false,
      }),
    ].join('\n');
    final multi = checkFlutterTestSuiteRuntimes(ndjson);
    expect(multi.isValid, isTrue, reason: multi.violations.join('\n'));
    expect(multi.suiteDurationsMs['test/feed_paging_test.dart'], 800);

    final emptyReport = checkFlutterTestSuiteRuntimes('');
    expect(emptyReport.isValid, isFalse);
    expect(emptyReport.violations.single, contains('0 executed test suites'));
  });

  test('assertion-delta counts Rust and Dart assertions and enforces 10% drop budget', () {
    const rustSrc = '''
#[test]
fn sample() {
  assert!(true);
  assert_eq!(1, 1);
  assert_ne!(1, 2);
  prop_assert_eq!(2, 2);
}
''';
    const dartSrc = '''
test('sample', () {
  expect(1, 1);
  expectLater(Future.value(1), completion(1));
});
''';
    expect(countAssertionsInTestSource(rustSrc, isRust: true), 4);
    expect(countAssertionsInTestSource(dartSrc, isRust: false), 2);

    const withinBudget = AssertionDeltaReport(
      baseCount: 100,
      headCount: 92,
      changedTestFiles: 3,
    );
    expect(withinBudget.dropPercent, closeTo(8.0, 0.01));
    expect(withinBudget.exceedsDropBudget, isFalse);

    const overBudget = AssertionDeltaReport(
      baseCount: 100,
      headCount: 85,
      changedTestFiles: 3,
    );
    expect(overBudget.dropPercent, closeTo(15.0, 0.01));
    expect(overBudget.exceedsDropBudget, isTrue);

    const growth = AssertionDeltaReport(
      baseCount: 50,
      headCount: 75,
      changedTestFiles: 2,
    );
    expect(growth.dropPercent, 0.0);
    expect(growth.exceedsDropBudget, isFalse);
  });

  test(
    'verifyJustRecipeParity accepts valid recipes and rejects nonexistent ones',
    () {
      final tmp = Directory.systemTemp.createTempSync('bistre_just_parity_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      File(
        '${tmp.path}/justfile',
      ).writeAsStringSync('check-all:\n\techo ok\ntest-rust:\n\techo rust\n');
      Directory('${tmp.path}/.github/workflows').createSync(recursive: true);
      Directory('${tmp.path}/.github/scripts').createSync(recursive: true);
      File('${tmp.path}/AGENTS.md')
          .writeAsStringSync('Run `just check-all`.\n');
      File('${tmp.path}/.github/workflows/ci.yml')
          .writeAsStringSync('run: just test-rust\n');
      File('${tmp.path}/.github/scripts/ci_summary.py')
          .writeAsStringSync('repro = "just check-all"\n');
      expect(verifyJustRecipeParity(tmp), isEmpty);

      File('${tmp.path}/.github/scripts/ci_summary.py')
          .writeAsStringSync('repro = "just nonexistent-recipe"\n');
      final errs = verifyJustRecipeParity(tmp);
      expect(errs, hasLength(1));
      expect(errs.single, contains('nonexistent-recipe'));
    },
  );

  test(
    'sprawl fix hint is non-empty and omits removed legacyPartOfAllowlist',
    () {
      final hint = fixHintForRule('sprawl');
      expect(hint, isNotEmpty);
      expect(hint, isNot(contains('legacyPartOfAllowlist')));
    },
  );
}
