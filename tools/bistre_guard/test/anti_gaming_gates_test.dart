import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/bistre_guard.dart';
import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/gates/plan_path_verifier.dart';
import 'package:bistre_guard/guard_violation.dart';
import 'package:bistre_guard/rust_static_perf_gates.dart';
import 'package:bistre_guard/sloc_and_splinter_gates.dart';
import 'package:bistre_guard/static_gates.dart';
import 'package:bistre_guard/test_hygiene_gates.dart';
import 'package:bistre_guard/writing_gates.dart';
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

void _expectSelfSteering(List<String> errors, String expectedRule) {
  final violations = <GuardViolation>[
    for (final e in errors) GuardViolation.fromLegacyError(e),
  ];
  final matching = violations.where((v) => v.rule == expectedRule).toList();
  expect(
    matching,
    isNotEmpty,
    reason: 'Expected rule [$expectedRule] in:\n${errors.join('\n')}',
  );
  for (final v in matching) {
    expect(v.fixHint, isNotEmpty);
    expect(v.formatHuman(), contains('Fix: '));
    final decoded = jsonDecode(v.toJsonLine()) as Map<String, dynamic>;
    expect(decoded['fix_hint'], v.fixHint);
  }
}

void main() {
  test('balanced-brace rustProdPart stops top-of-file #[cfg(test)] mod dummy {} from hiding prod code', () {
    const src = '''
#[cfg(test)]
mod dummy {
    fn ok() { let _s = "gpt-4.1"; }
}

pub fn prod_sneaky(storage: &S) {
    let _m = "gpt-4.1";
    let _c = std::process::Command::new("sh");
    let _x = storage.load().ok();
}
''';
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/sneaky.rs': src,
    });
    final rels = <String>['crates/bistre-core/src/sneaky.rs'];
    final modelErrors = <String>[];
    checkHardcodedModelsAndBrands(root, rels, modelErrors);
    _expectSelfSteering(modelErrors, 'hardcoded-model');

    final procErrors = <String>[];
    checkProcessSpawnAndMmap(root, rels, procErrors);
    _expectSelfSteering(procErrors, 'process-spawn');

    final errSilence = <String>[];
    checkErrorSilencing(root, rels, errSilence);
    _expectSelfSteering(errSilence, 'error-silencing');
  });

  test('catches nested cfg_attr allow, clippy::all, clippy::complexity, and bistre-ffi/src/lib.rs smuggling', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/a.rs': '''
#[cfg_attr(all(not(test), unix), allow(warnings))]
pub fn nested_cfg() {}
#[allow(clippy::complexity)]
pub fn complex_bypass() {}
''',
      'crates/bistre-ffi/src/lib.rs': '''
#[allow(clippy::all)]
pub fn smuggled_before_frb() {}
#[allow(clippy::all)]
pub mod frb_generated;
''',
    });
    final errors = <String>[];
    checkCodeHygiene(
      root,
      errors,
      files: <String>[
        'crates/bistre-core/src/a.rs',
        'crates/bistre-ffi/src/lib.rs',
      ],
      checkWorkspaceManifests: false,
    );
    expect(errors.join('\n'), contains('crates/bistre-core/src/a.rs'));
    expect(errors.join('\n'), contains('crates/bistre-ffi/src/lib.rs'));
    _expectSelfSteering(errors, 'lint-bypass');
  });

  test('catches unpinned container digests and unsafe pull_request_target PR head checkouts', () {
    final root = _tmpRepo(<String, String>{
      '.github/dependabot.yml': 'updates:\n  - package-ecosystem: github-actions\n  - package-ecosystem: cargo\n  - package-ecosystem: pub\n  cooldown:\n    default-days: 7\n',
      '.github/workflows/bad_prt.yml': '''
name: Bad PRT
on:
  pull_request_target:
permissions: {}
concurrency:
  group: bad
jobs:
  j:
    runs-on: ubuntu-24.04
    container: ubuntu:22.04
    timeout-minutes: 5
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          persist-credentials: false
          ref: \${{ github.event.pull_request.head.sha }}
''',
    });
    final errors = <String>[];
    checkWorkflowSecurity(root, errors);
    final joined = errors.join('\n');
    expect(joined, contains('container image "ubuntu:22.04"'));
    expect(joined, contains('pull_request_target'));
    _expectSelfSteering(errors, 'ci-security');
  });

  test('catches line-stuffed AGENTS.md bytes, oversized SESSION_STATE.md, and missing spec headings', () {
    final stuffedLine = 'x' * 7500;
    final root = _tmpRepo(<String, String>{
      'AGENTS.md': '# AGENTS\n$stuffedLine\n',
      'state/SESSION_STATE.md': '${'y' * 6600}\n',
      'docs/specs/99-broken.md': 'No headings at all.\n',
    });
    final errors = <String>[];
    checkDocBudgets(root, <String>[
      'AGENTS.md',
      'state/SESSION_STATE.md',
      'docs/specs/99-broken.md',
    ], errors);
    final joined = errors.join('\n');
    expect(joined, contains('AGENTS.md is'));
    expect(joined, contains('SESSION_STATE.md is'));
    expect(joined, contains('missing required top-level'));
    _expectSelfSteering(errors, 'doc-budget');
  });

  test('catches zero-assertion tests, >100-SLOC mega-tests, expect() in test/support/, and Record Matchers', () {
    final megaBody = List<String>.generate(
      105,
      (i) => '    final x$i = $i;',
    ).join('\n');
    final root = _tmpRepo(<String, String>{
      'apps/bistre_app/test/chat/bad_test.dart':
          '''
void main() {
  test('zero assertions smoke', () {
    final x = 1 + 1;
  });
  test('mega test', () {
$megaBody
    expect(1, 2);
  });
  test('record matcher trap', () {
    expect((true, 'abc'), (isTrue, contains('a')));
  });
}
''',
      'apps/bistre_app/test/support/shadow_helper.dart': '''
void assertShadow(int a) {
  expect(a, 1);
}
''',
    });
    final errors = <String>[];
    checkTestHygiene(root, <String>[
      'apps/bistre_app/test/chat/bad_test.dart',
      'apps/bistre_app/test/support/shadow_helper.dart',
    ], errors);
    final joined = errors.join('\n');
    expect(joined, contains('has 0 assertions'));
    expect(joined, contains('> $maxSingleTestSloc cap'));
    _expectSelfSteering(errors, 'test-bounds');
    _expectSelfSteering(errors, 'record-matcher');
    _expectSelfSteering(errors, 'test-support-assertion');
  });

  test('catches magic sleeps, Future.delayed, rogue gateway, dated model IDs in tests, and temporal labels', () {
    final root = _tmpRepo(<String, String>{
      'apps/bistre_app/test/chat/ux_wave2_parity_test.dart': '''
// Wave 2 regression test
class SneakyGateway implements BistreEngineGateway {}
void main() {
  testWidgets('sleep and model', (tester) async {
    await tester.pump(const Duration(seconds: 9));
    await Future.delayed(const Duration(milliseconds: 50));
    const m = 'gpt-4.1';
    const ok = 'test-chat-model';
    expect(m, ok);
  });
}
''',
      'crates/bistre-core/src/tests/sample_tests.rs': '''
#[test]
fn uses_dated_model() {
    let m = "gemini-2.5-pro";
    let ok = "test-gemini-model";
    assert_ne!(m, ok);
}
''',
    });
    final errors = <String>[];
    checkTestHygiene(root, <String>[
      'apps/bistre_app/test/chat/ux_wave2_parity_test.dart',
      'crates/bistre-core/src/tests/sample_tests.rs',
    ], errors);
    _expectSelfSteering(errors, 'test-sleep');
    _expectSelfSteering(errors, 'test-gateway');
    _expectSelfSteering(errors, 'temporal-label');
    _expectSelfSteering(errors, 'hardcoded-model');
    expect(errors.join('\n'), contains('sample_tests.rs'));
    expect(errors.join('\n'), isNot(contains('test-chat-model')));
  });

  test('catches <30-SLOC splinter files, subsystem SLOC growth, and allows thin re-export barrels', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/splinter.rs':
          'pub fn tiny_wrapper(x: i32) -> i32 { x + 1 }\n',
      'crates/bistre-core/src/sub/mod.rs': 'pub mod a;\n',
      'apps/bistre_app/lib/barrel.dart': "export 'other.dart';\n",
    });
    final files = <String>[
      'crates/bistre-core/src/splinter.rs',
      'crates/bistre-core/src/sub/mod.rs',
      'apps/bistre_app/lib/barrel.dart',
    ];
    final splinterErrors = <String>[];
    checkSplinterFiles(root, files, const <String>{}, splinterErrors);
    expect(splinterErrors, hasLength(1));
    expect(splinterErrors.single, contains('splinter.rs'));
    _expectSelfSteering(splinterErrors, 'splinter-file');

    final subErrors = <String>[];
    checkSubsystemSlocRatchets(root, files, const <String, int>{
      'crates/bistre-core': 1,
    }, subErrors);
    _expectSelfSteering(subErrors, 'ratchet-subsystem-sloc');
  });

  test('catches Rust Regex::new outside LazyLock, blocking async std::fs, WITHOUT ROWID, and reqwest::Client::new', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/bad_perf.rs': '''
static OK_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new("ok").unwrap());
pub fn bad_re() {
    let _r = Regex::new("bad");
    let _c = reqwest::Client::new();
}
pub async fn bad_async() {
    let _b = std::fs::read("a.txt");
    let _ok = tokio::task::spawn_blocking(|| std::fs::read("b.txt"));
}
const SQL: &str = "CREATE TABLE big (id TEXT PRIMARY KEY, body BLOB) WITHOUT ROWID;";
''',
    });
    final errors = <String>[];
    checkRustStaticPerfSlop(root, <String>[
      'crates/bistre-core/src/bad_perf.rs',
    ], errors);
    _expectSelfSteering(errors, 'rust-regex-outside-lazylock');
    _expectSelfSteering(errors, 'rust-reqwest-client');
    _expectSelfSteering(errors, 'rust-async-blocking');
    _expectSelfSteering(errors, 'rust-sqlite-without-rowid');
    // Only the direct std::fs::read outside spawn_blocking is flagged.
    expect(
      errors.where((e) => e.contains('[rust-async-blocking]')),
      hasLength(1),
    );
  });

  test('catches missing TTS_SERVICE in AndroidManifest.xml and missing /PURGEDATA in bistre.iss', () {
    final root = _tmpRepo(<String, String>{
      'apps/bistre_app/android/app/src/main/AndroidManifest.xml': '<manifest><queries><package android:name="com.termux" /></queries></manifest>\n',
      'packaging/windows/bistre.iss': '[Setup]\nAppName=Bistre\n',
    });
    final errors = <String>[];
    checkTestHygiene(root, <String>[
      'apps/bistre_app/android/app/src/main/AndroidManifest.xml',
      'packaging/windows/bistre.iss',
    ], errors);
    expect(errors, hasLength(2));
    expect(errors.join('\n'), contains('TTS_SERVICE'));
    expect(errors.join('\n'), contains('/PURGEDATA'));
    _expectSelfSteering(errors, 'manifest-handoff');
  });

  test('SLOC counter ignores comments, blank lines, Dart imports, and single/multi-line Rust use directives', () {
    const dartSrc = '''
// Top comment
/// Doc comment
import 'dart:io';
import 'package:foo/bar.dart'
    show Baz;

/* multi-line
   block comment */
void main() {
  final x = 1;
}
''';
    const rustSrc = '''
//! Module doc
use std::io;
pub use crate::alpha::Beta;
pub(crate) use crate::{
    foo::{A, B}, // trailing comment with }
    bar::C,
};
use crate::long_path
    as Alias;

fn a() {
    let x = 1;
    let y = x + 1;
}
''';
    expect(countExecutableSloc(dartSrc, isRust: false), 3);
    expect(countExecutableSloc(rustSrc, isRust: true), 4);
  });

  test('SQLite ErrorCode integer cast guard catches ErrorCode as i32 and ffi::Error::new(ErrorCode::*)', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-storage/src/tests/bad_err.rs': '''
// Comment mentioning ErrorCode::DiskFull as i32 is fine
fn bad() {
    let a = rusqlite::ErrorCode::DiskFull as i32;
    let b = rusqlite::ffi::Error::new(ErrorCode::ReadOnly as std::os::raw::c_int);
    let ok = rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_FULL);
}
''',
    });
    final errors = <String>[];
    checkRustSqliteErrorCodeCast(root, <String>[
      'crates/bistre-storage/src/tests/bad_err.rs',
    ], errors);
    expect(errors, hasLength(2), reason: errors.join('\n'));
    _expectSelfSteering(errors, 'rust-sqlite-errorcode-cast');
  });

  test('[process-spawn] diagnostic explicitly recommends both no_window_command and spawn_contained', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/bad_proc.rs': 'let c = Command::new("sh");\n',
    });
    final errors = <String>[];
    checkProcessSpawnAndMmap(root, <String>[
      'crates/bistre-core/src/bad_proc.rs',
    ], errors);
    expect(errors, hasLength(1));
    expect(errors.single, contains('no_window_command'));
    expect(errors.single, contains('spawn_contained'));
    final hint = fixHintForRule('process-spawn');
    expect(hint, contains('no_window_command'));
    expect(hint, contains('spawn_contained'));
  });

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

  Map<String, dynamic> runCiPlanner(
    Directory tmp,
    String event,
    List<String> paths,
  ) {
    final repoRoot = File('../../AGENTS.md').existsSync()
        ? Directory('../..')
        : Directory('.');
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
    return jsonDecode(res.stdout as String) as Map<String, dynamic>;
  }

  test(
    'ci_planner.py routes ci.yml, nextest config, and non-CI github metadata',
    () {
      final tmp = Directory.systemTemp.createTempSync('bistre_planner_ci_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      const allJobs = <String>[
        'guard-and-lint',
        'workflow-security',
        'packaging-validate',
        'rust-linux',
        'rust-windows',
        'ffi-roundtrip',
        'flutter-test-linux',
        'flutter-desktop-linux',
        'flutter-desktop-windows',
        'android-arm64-16kb',
      ];

      final ciYml = runCiPlanner(tmp, 'pull_request', <String>[
        '.github/workflows/ci.yml',
      ]);
      expect((ciYml['plan'] as Map<String, dynamic>)['selected_jobs'], allJobs);

      final nextest = runCiPlanner(tmp, 'pull_request', <String>[
        '.config/nextest.toml',
      ]);
      final nextestOut = nextest['outputs'] as Map<String, dynamic>;
      expect(
        (nextest['plan'] as Map<String, dynamic>)['selected_jobs'],
        <String>['guard-and-lint', 'rust-linux', 'rust-windows'],
      );
      expect(nextestOut['rust_linux'], 'true');
      expect(nextestOut['rust_windows'], 'true');
      expect(nextestOut['security'], 'false');

      final prTemplate = runCiPlanner(tmp, 'pull_request', <String>[
        '.github/PULL_REQUEST_TEMPLATE.md',
      ]);
      final prTemplateOut = prTemplate['outputs'] as Map<String, dynamic>;
      expect(
        (prTemplate['plan'] as Map<String, dynamic>)['selected_jobs'],
        <String>['guard-and-lint', 'workflow-security'],
      );
      expect(prTemplateOut['security'], 'true');
      expect(prTemplateOut['rust_linux'], 'false');
      expect(prTemplateOut['flutter'], 'false');

      final releaseWorkflow = runCiPlanner(tmp, 'pull_request', <String>[
        '.github/workflows/release.yml',
      ]);
      expect(
        (releaseWorkflow['plan'] as Map<String, dynamic>)['selected_jobs'],
        <String>['guard-and-lint', 'workflow-security'],
      );
    },
  );

  test('ci_planner.py routes github scripts to affected jobs and fails closed on unknown scripts', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_scripts_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    const allJobs = <String>[
      'guard-and-lint',
      'workflow-security',
      'packaging-validate',
      'rust-linux',
      'rust-windows',
      'ffi-roundtrip',
      'flutter-test-linux',
      'flutter-desktop-linux',
      'flutter-desktop-windows',
      'android-arm64-16kb',
    ];

    final androidProvision = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/provision-android-sdk.sh',
    ]);
    expect(
      (androidProvision['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'workflow-security', 'android-arm64-16kb'],
    );

    final androidVerify = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/verify-android-apk.sh',
    ]);
    expect(
      (androidVerify['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'workflow-security', 'android-arm64-16kb'],
    );

    final winUnzip = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/ensure-windows-unzip.sh',
    ]);
    expect(
      (winUnzip['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>[
        'guard-and-lint',
        'workflow-security',
        'rust-windows',
        'flutter-desktop-windows',
      ],
    );

    final installRust = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/install-rust.sh',
    ]);
    expect(
      (installRust['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>[
        'guard-and-lint',
        'workflow-security',
        'rust-linux',
        'rust-windows',
        'ffi-roundtrip',
        'flutter-desktop-linux',
        'flutter-desktop-windows',
        'android-arm64-16kb',
      ],
    );

    final retry = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/with-download-retry.sh',
    ]);
    expect((retry['plan'] as Map<String, dynamic>)['selected_jobs'], allJobs);

    final summary = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/ci_summary.py',
    ]);
    expect((summary['plan'] as Map<String, dynamic>)['selected_jobs'], allJobs);

    for (final script in const <String>[
      '.github/scripts/install-actionlint.sh',
      '.github/scripts/render_release_notes.py',
      '.github/scripts/test_ci_scripts.py',
    ]) {
      final guardOnly = runCiPlanner(tmp, 'pull_request', <String>[script]);
      expect(
        (guardOnly['plan'] as Map<String, dynamic>)['selected_jobs'],
        <String>['guard-and-lint', 'workflow-security'],
      );
    }

    final unknownScript = runCiPlanner(tmp, 'pull_request', <String>[
      '.github/scripts/new-helper.sh',
    ]);
    expect(
      (unknownScript['plan'] as Map<String, dynamic>)['selected_jobs'],
      allJobs,
    );
  });
}
