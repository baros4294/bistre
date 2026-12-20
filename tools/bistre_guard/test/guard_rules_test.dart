import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/guard_violation.dart';
import 'package:bistre_guard/policy_lock.dart';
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

  test('omits apps/bistre_app/test from global subsystem SLOC ratchet while keeping per-file 650 cap and support ratchet', () {
    expect(ratchetedSubsystems, isNot(contains('apps/bistre_app/test')));
    expect(ratchetedSubsystems, contains('apps/bistre_app/test/support'));

    final okSuite = List<String>.generate(
      50,
      (i) => 'final v$i = $i;',
    ).join('\n');
    final hugeSuite = List<String>.generate(
      maxTestFileSloc + 10,
      (i) => 'final h$i = $i;',
    ).join('\n');
    final files = <String, String>{
      'apps/bistre_app/test/chat/a_test.dart': '$okSuite\n',
      'apps/bistre_app/test/chat/b_test.dart': '$okSuite\n',
      'apps/bistre_app/test/chat/huge_test.dart': '$hugeSuite\n',
      'apps/bistre_app/test/support/helpers.dart': '$okSuite\n',
    };
    final root = _tmpRepo(files);
    final rels = files.keys.toList()..sort();

    final measured = measureSubsystemSloc(root, rels);
    expect(measured.containsKey('apps/bistre_app/test'), isFalse);
    expect(measured['apps/bistre_app/test/support'], 50);

    // Retired apps/bistre_app/test cap in an old lockfile must not trip subsystem ratchets,
    // while apps/bistre_app/test/support growth and per-file >650 SLOC still fail.
    final subErrors = <String>[];
    checkSubsystemSlocRatchets(root, rels, const <String, int>{
      'apps/bistre_app/test': 10,
      'apps/bistre_app/test/support': 10,
    }, subErrors);
    expect(subErrors, hasLength(1), reason: subErrors.join('\n'));
    expect(subErrors.single, contains('apps/bistre_app/test/support'));

    final ratchetErrors = <String>[];
    checkMonotonicRatchets(root, rels, ratchetErrors);
    expect(
      ratchetErrors.join('\n'),
      contains('[ratchet-file-lines] apps/bistre_app/test/chat/huge_test.dart'),
    );

    final payload = buildPolicyLockPayload(root, rels);
    final subsystems = payload['subsystem_sloc_ratchets']! as Map<String, int>;
    final ratchets = payload['ratchets']! as Map<String, int>;
    expect(subsystems.containsKey('apps/bistre_app/test'), isFalse);
    expect(ratchets['max_flutter_test_suite_runtime_ms'], 10000);
    expect(ratchets['min_flutter_test_assertions_per_100_sloc'], 3);
  });

  test('assertion density gate rejects bloated assertion-starved Flutter tests while passing healthy and exempt suites', () {
    final padding = List<String>.generate(
      80,
      (i) => '    final setup$i = $i;',
    ).join('\n');
    final assertions = List<String>.generate(
      4,
      (i) => '    expect(setup$i, $i);',
    ).join('\n');
    final files = <String, String>{
      'apps/bistre_app/test/chat/starved_test.dart':
          '''
void main() {
  test('one lonely expect', () {
$padding
    expect(setup0, 0);
  });
}
''',
      'apps/bistre_app/test/chat/healthy_test.dart':
          '''
void main() {
  test('dense assertions', () {
$padding
$assertions
  });
}
''',
      'apps/bistre_app/test/perf/streaming_frame_probe_test.dart':
          '''
void main() {
  test('probe harness', () {
$padding
    expect(setup0, 0);
  });
}
''',
    };
    final root = _tmpRepo(files);
    final errors = <String>[];
    checkTestHygiene(root, files.keys.toList()..sort(), errors);
    final densityErrors = errors
        .where((e) => e.startsWith('[test-density]'))
        .toList();
    expect(densityErrors, hasLength(1), reason: errors.join('\n'));
    expect(densityErrors.single, contains('starved_test.dart'));
    expect(fixHintForRule('test-density'), isNotEmpty);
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

  test('recursive 4-shard coverage gate flags missing, duplicate, orphan, and untagged ffi suites', () {
    const sampleTest =
        "void main() { test('ok', () { expect(1 + 1, 2); }); }\n";
    final files = <String, String>{
      'apps/bistre_app/test/shards/shard_1_test.dart':
          "const shard1Suites = [ShardSuite('chat/a_test.dart', s1.main)];\n",
      'apps/bistre_app/test/shards/shard_2_test.dart': "const shard2Suites = [ShardSuite('chat/a_test.dart', s1.main), ShardSuite('ghost_test.dart', s2.main)];\n",
      'apps/bistre_app/test/shards/shard_3_test.dart': "const shard3Suites = [ShardSuite('perf/streaming_frame_probe_test.dart', s1.main)];\n",
      'apps/bistre_app/test/shards/shard_4_test.dart': "const shard4Suites = [ShardSuite('ffi_roundtrip_test.dart', s1.main)];\n",
      'apps/bistre_app/test/chat/a_test.dart': sampleTest,
      'apps/bistre_app/test/chat/unregistered_test.dart': sampleTest,
      'apps/bistre_app/test/gallery_test.dart': sampleTest,
      'apps/bistre_app/test/ffi_roundtrip_test.dart': sampleTest,
      'apps/bistre_app/test/perf/streaming_frame_probe_test.dart': sampleTest,
    };
    final root = _tmpRepo(files);
    final errors = <String>[];
    checkTestHygiene(root, files.keys.toList()..sort(), errors);
    final joined = errors.join('\n');
    expect(joined, contains('[test-shard-parity]'));
    expect(joined, contains('duplicate suite `chat/a_test.dart`'));
    expect(joined, contains('nonexistent or excluded suite `ghost_test.dart`'));
    expect(joined, contains('does not register `chat/unregistered_test.dart`'));
    expect(joined, contains("without required `tags: <String>['ffi']`"));
    expect(joined, isNot(contains('gallery_test.dart')));
    expect(joined, isNot(contains('[test-bounds]')));
    expect(fixHintForRule('test-shard-parity'), isNotEmpty);

    // Clean 4-shard wiring with tagged ffi suite passes with zero errors.
    final cleanFiles = <String, String>{
      'apps/bistre_app/test/shards/shard_1_test.dart':
          "const shard1Suites = [ShardSuite('chat/a_test.dart', s1.main)];\n",
      'apps/bistre_app/test/shards/shard_2_test.dart':
          "const shard2Suites = [ShardSuite('chat/b_test.dart', s1.main)];\n",
      'apps/bistre_app/test/shards/shard_3_test.dart': "const shard3Suites = [ShardSuite('perf/streaming_frame_probe_test.dart', s1.main)];\n",
      'apps/bistre_app/test/shards/shard_4_test.dart': "const shard4Suites = [ShardSuite('ffi_roundtrip_test.dart', s1.main, tags: <String>['ffi'])];\n",
      'apps/bistre_app/test/chat/a_test.dart': sampleTest,
      'apps/bistre_app/test/chat/b_test.dart': sampleTest,
      'apps/bistre_app/test/gallery_test.dart': sampleTest,
      'apps/bistre_app/test/ffi_roundtrip_test.dart': sampleTest,
      'apps/bistre_app/test/perf/streaming_frame_probe_test.dart': sampleTest,
    };
    final cleanRoot = _tmpRepo(cleanFiles);
    final cleanErrors = <String>[];
    checkTestHygiene(cleanRoot, cleanFiles.keys.toList()..sort(), cleanErrors);
    expect(cleanErrors, isEmpty, reason: cleanErrors.join('\n'));
  });

  test('buildPolicyLockPayload prunes graduated file SLOC and resolved legacy hygiene entries', () {
    final existingLock = <String, Object?>{
      'schema_version': 1,
      'ratchets': compiledNumericRatchets(),
      'file_lines_allowlist': <String, int>{
        'crates/bistre-core/src/shrunk.rs': 500,
      },
      'legacy_hygiene_allowlist': <String, int>{
        'apps/bistre_app/test/gallery_test.dart::hardcoded-model': 2,
        'apps/bistre_app/test/support/gallery_gateway.dart::hardcoded-model': 5,
      },
      'files': <String, String>{},
    };
    final files = <String, String>{
      '.guard/policy.lock.json': jsonEncode(existingLock),
      'crates/bistre-core/src/shrunk.rs': 'pub fn ok() -> usize { 1 }\n',
      'apps/bistre_app/test/gallery_test.dart': "void main() { test('ok', () { const m = 'test-chat-model'; expect(m, isNotEmpty); }); }\n",
      'apps/bistre_app/test/support/gallery_gateway.dart':
          "const a = 'gpt-4.1';\nconst b = 'test-chat-model';\n",
    };
    final root = _tmpRepo(files);
    final payload = buildPolicyLockPayload(root, files.keys.toList()..sort());
    final fileLines = payload['file_lines_allowlist']! as Map<String, int>;
    final legacy = payload['legacy_hygiene_allowlist']! as Map<String, int>;
    expect(fileLines.containsKey('crates/bistre-core/src/shrunk.rs'), isFalse);
    expect(
      legacy.containsKey(
        'apps/bistre_app/test/gallery_test.dart::hardcoded-model',
      ),
      isFalse,
    );
    expect(
      legacy['apps/bistre_app/test/support/gallery_gateway.dart::hardcoded-model'],
      1,
    );
  });
}
