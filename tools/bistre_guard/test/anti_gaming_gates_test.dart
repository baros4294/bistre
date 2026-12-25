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

  test('computeGitChangedRanges fails closed on explicit SHA diff errors', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/lib.rs': 'pub fn init() {}\n',
    });
    void runGit(List<String> args) {
      final res = Process.runSync('git', args, workingDirectory: root.path);
      expect(res.exitCode, 0, reason: 'git ${args.join(' ')}: ${res.stderr}');
    }

    runGit(<String>['init']);
    runGit(<String>['add', '.']);
    runGit(<String>[
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.com',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-m',
      'init',
    ]);

    final missing = computeGitChangedRanges(
      root,
      baseSha: '0000000000000000000000000000000000000001',
      headSha: '0000000000000000000000000000000000000002',
    );
    expect(missing.error, isNotNull);
    expect(missing.error, contains('[clippy-complexity]'));
    expect(missing.error, contains('fetch-depth: 0'));
    expect(missing.ranges, isEmpty);

    final halfSpecified = computeGitChangedRanges(root, baseSha: 'HEAD');
    expect(halfSpecified.error, isNotNull);
    expect(halfSpecified.error, contains('--base-sha'));
    expect(halfSpecified.ranges, isEmpty);
  });

  test('computeGitChangedRanges parses valid explicit SHA diffs and local HEAD fallback', () {
    final root = _tmpRepo(<String, String>{
      'crates/bistre-core/src/android.rs': 'pub fn a() {\n    let x = 1;\n}\n',
    });
    String runGit(List<String> args) {
      final res = Process.runSync('git', args, workingDirectory: root.path);
      expect(res.exitCode, 0, reason: 'git ${args.join(' ')}: ${res.stderr}');
      return (res.stdout as String).trim();
    }

    runGit(<String>['init']);
    runGit(<String>['add', '.']);
    runGit(<String>[
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.com',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-m',
      'base',
    ]);
    final baseSha = runGit(<String>['rev-parse', 'HEAD']);

    File('${root.path}/crates/bistre-core/src/android.rs').writeAsStringSync(
      'pub fn a() {\n    let x = 1;\n    let y = x + 1;\n}\n',
    );
    runGit(<String>['add', '.']);
    runGit(<String>[
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.com',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-m',
      'head',
    ]);
    final headSha = runGit(<String>['rev-parse', 'HEAD']);

    final explicit = computeGitChangedRanges(
      root,
      baseSha: baseSha,
      headSha: headSha,
    );
    expect(explicit.error, isNull);
    expect(explicit.ranges['crates/bistre-core/src/android.rs'], <(int, int)>[
      (3, 3),
    ]);

    // Local fallback without SHA flags detects uncommitted working-tree edits.
    File('${root.path}/crates/bistre-core/src/android.rs').writeAsStringSync(
      'pub fn a() {\n    let x = 1;\n    let y = x + 1;\n    let z = y + 1;\n}\n',
    );
    final local = computeGitChangedRanges(root);
    expect(local.error, isNull);
    expect(local.ranges['crates/bistre-core/src/android.rs'], <(int, int)>[
      (4, 4),
    ]);

    // Local fallback outside a git repository stays non-fatal.
    final nonGit = _tmpRepo(<String, String>{
      'crates/bistre-core/src/a.rs': '',
    });
    final nonGitResult = computeGitChangedRanges(nonGit);
    expect(nonGitResult.error, isNull);
    expect(nonGitResult.ranges, isEmpty);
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
    Map<String, dynamic> plan(String event, List<String> paths, {String? ref}) {
      final changed = File('${tmp.path}/changed.txt')
        ..writeAsStringSync('${paths.join('\n')}\n');
      final res = Process.runSync(
        Platform.isWindows ? 'python' : 'python3',
        <String>[
          'tools/bistre_guard/scripts/ci_planner.py',
          '--event',
          event,
          if (ref != null) ...<String>['--ref', ref],
          '--changed-file',
          changed.path,
        ],
        workingDirectory: repoRoot.path,
      );
      expect(res.exitCode, 0, reason: '${res.stderr}');
      final decoded = jsonDecode(res.stdout as String) as Map<String, dynamic>;
      return decoded['outputs'] as Map<String, dynamic>;
    }

    final winPkg = plan('push', <String>[
      'packaging/windows/bistre.iss',
    ], ref: 'refs/heads/main');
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

    final ffiEditPr = plan('pull_request', <String>[
      'crates/bistre-ffi/src/lib.rs',
    ]);
    expect(ffiEditPr['ffi_roundtrip'], 'true');
    expect(ffiEditPr['android'], 'false');

    final ffiEditMain = plan('push', <String>[
      'crates/bistre-ffi/src/lib.rs',
    ], ref: 'refs/heads/main');
    expect(ffiEditMain['ffi_roundtrip'], 'true');
    expect(ffiEditMain['android'], 'true');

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
    List<String> paths, {
    String? ref,
    bool full = false,
  }) {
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
        if (ref != null) ...<String>['--ref', ref],
        if (full) '--full',
        '--changed-file',
        changed.path,
      ],
      workingDirectory: repoRoot.path,
    );
    expect(res.exitCode, 0, reason: '${res.stderr}');
    return jsonDecode(res.stdout as String) as Map<String, dynamic>;
  }

  test('ci_planner.py routes tools/bistre-lint-ast edits to rust-linux without FFI or packaging', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_ast_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final astEdit = runCiPlanner(tmp, 'pull_request', <String>[
      'tools/bistre-lint-ast/src/guard/gates/i18n_icu.rs',
    ]);
    final plan = astEdit['plan'] as Map<String, dynamic>;
    final outputs = astEdit['outputs'] as Map<String, dynamic>;

    expect(outputs['rust_linux'], 'true');
    expect(outputs['rust_windows'], 'false');
    expect(outputs['rust_os_matrix'], '["ubuntu-24.04"]');
    expect(outputs['ffi_roundtrip'], 'false');
    expect(outputs['android'], 'false');
    expect(outputs['desktop_linux'], 'false');
    expect(outputs['desktop_windows'], 'false');
    expect(outputs['packaging'], 'false');
    expect(plan['impacted_crates'], contains('bistre-lint-ast'));
  });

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

      const prFastJobs = <String>[
        'guard-and-lint',
        'workflow-security',
        'rust-linux',
        'ffi-roundtrip',
        'flutter-test-linux',
      ];

      final ciYml = runCiPlanner(tmp, 'pull_request', <String>[
        '.github/workflows/ci.yml',
      ]);
      expect(
        (ciYml['plan'] as Map<String, dynamic>)['selected_jobs'],
        prFastJobs,
      );

      final ciYmlMain = runCiPlanner(tmp, 'push', <String>[
        '.github/workflows/ci.yml',
      ], ref: 'refs/heads/main');
      expect(
        (ciYmlMain['plan'] as Map<String, dynamic>)['selected_jobs'],
        allJobs,
      );

      final nextest = runCiPlanner(tmp, 'pull_request', <String>[
        '.config/nextest.toml',
      ]);
      final nextestOut = nextest['outputs'] as Map<String, dynamic>;
      expect(
        (nextest['plan'] as Map<String, dynamic>)['selected_jobs'],
        <String>['guard-and-lint', 'rust-linux'],
      );
      expect(nextestOut['rust_linux'], 'true');
      expect(nextestOut['rust_windows'], 'false');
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

    final androidProvision = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/provision-android-sdk.sh',
    ], ref: 'refs/heads/main');
    expect(
      (androidProvision['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'workflow-security', 'android-arm64-16kb'],
    );

    final androidVerify = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/verify-android-apk.sh',
    ], ref: 'refs/heads/main');
    expect(
      (androidVerify['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'workflow-security', 'android-arm64-16kb'],
    );

    final winUnzip = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/ensure-windows-unzip.sh',
    ], ref: 'refs/heads/main');
    expect(
      (winUnzip['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>[
        'guard-and-lint',
        'workflow-security',
        'rust-windows',
        'flutter-desktop-windows',
      ],
    );

    final installRust = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/install-rust.sh',
    ], ref: 'refs/heads/main');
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

    final retry = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/with-download-retry.sh',
    ], ref: 'refs/heads/main');
    expect((retry['plan'] as Map<String, dynamic>)['selected_jobs'], allJobs);

    final summary = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/ci_summary.py',
    ], ref: 'refs/heads/main');
    expect((summary['plan'] as Map<String, dynamic>)['selected_jobs'], allJobs);

    for (final script in const <String>[
      '.github/scripts/install-actionlint.sh',
      '.github/scripts/render_release_notes.py',
      '.github/scripts/test_ci_scripts.py',
      '.github/scripts/verify_release_manifest.py',
    ]) {
      final guardOnly = runCiPlanner(tmp, 'pull_request', <String>[script]);
      expect(
        (guardOnly['plan'] as Map<String, dynamic>)['selected_jobs'],
        <String>['guard-and-lint', 'workflow-security'],
      );
    }

    final unknownScript = runCiPlanner(tmp, 'push', <String>[
      '.github/scripts/new-helper.sh',
    ], ref: 'refs/heads/main');
    expect(
      (unknownScript['plan'] as Map<String, dynamic>)['selected_jobs'],
      allJobs,
    );
  });

  test('ci_planner.py keeps core crate edits on fast Linux tier and scopes Android/Windows edits', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_tier_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final coreEdit = runCiPlanner(tmp, 'pull_request', <String>[
      'crates/bistre-core/src/lib.rs',
    ]);
    expect(
      (coreEdit['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'rust-linux'],
    );
    final coreOut = coreEdit['outputs'] as Map<String, dynamic>;
    expect(coreOut['rust_linux'], 'true');
    expect(coreOut['rust_windows'], 'false');
    expect(coreOut['desktop_linux'], 'false');
    expect(coreOut['desktop_windows'], 'false');
    expect(coreOut['android'], 'false');

    final androidEdit = runCiPlanner(tmp, 'push', <String>[
      'apps/bistre_app/android/app/build.gradle.kts',
    ], ref: 'refs/heads/main');
    expect(
      (androidEdit['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'android-arm64-16kb'],
    );

    final windowsEdit = runCiPlanner(tmp, 'push', <String>[
      'apps/bistre_app/windows/runner/main.cpp',
    ], ref: 'refs/heads/main');
    expect(
      (windowsEdit['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'flutter-desktop-windows'],
    );
  });

  test('ci_planner.py supports PR-scoped workflow_dispatch and fails closed on invalid inputs', () {
    final repoRoot = File('../../AGENTS.md').existsSync()
        ? Directory('../..')
        : Directory('.');
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_pr_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final changed = File('${tmp.path}/changed.txt')
      ..writeAsStringSync('apps/bistre_app/test/goldens/linux/chat_dark.png\n');

    Map<String, dynamic> runDispatch(List<String> extraArgs) {
      final res = Process.runSync(
        Platform.isWindows ? 'python' : 'python3',
        <String>[
          'tools/bistre_guard/scripts/ci_planner.py',
          '--event',
          'workflow_dispatch',
          '--changed-file',
          changed.path,
          ...extraArgs,
        ],
        workingDirectory: repoRoot.path,
      );
      expect(res.exitCode, 0, reason: '${res.stderr}');
      return jsonDecode(res.stdout as String) as Map<String, dynamic>;
    }

    final scoped = runDispatch(<String>[
      '--base-ref',
      'main',
      '--pr-number',
      '42',
    ]);
    expect((scoped['plan'] as Map<String, dynamic>)['selected_jobs'], <String>[
      'guard-and-lint',
      'flutter-test-linux',
    ]);
    final scopedOut = scoped['outputs'] as Map<String, dynamic>;
    expect(scopedOut['flutter'], 'true');
    expect(scopedOut['rust_linux'], 'false');
    expect(scopedOut['android'], 'false');

    final badBase = runDispatch(<String>[
      '--base-ref',
      'dev',
      '--pr-number',
      '42',
    ]);
    expect(
      ((badBase['plan'] as Map<String, dynamic>)['selected_jobs']
              as List<dynamic>)
          .length,
      10,
    );

    final badPr = runDispatch(<String>[
      '--base-ref',
      'main',
      '--pr-number',
      '42x',
    ]);
    expect(
      ((badPr['plan'] as Map<String, dynamic>)['selected_jobs']
              as List<dynamic>)
          .length,
      10,
    );
  });

  test('ci_planner.py scopes main and branch diffs while honoring full and manifest fallbacks', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_dispatch_');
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

    final goldenOnly = runCiPlanner(tmp, 'workflow_dispatch', <String>[
      'apps/bistre_app/test/goldens/linux/matrix-chat-day-desktop-100-en.png',
    ], ref: 'refs/heads/chore/sync-linux-goldens-1234567');
    expect(
      (goldenOnly['plan'] as Map<String, dynamic>)['selected_jobs'],
      <String>['guard-and-lint', 'flutter-test-linux'],
    );
    final goldenOut = goldenOnly['outputs'] as Map<String, dynamic>;
    expect(goldenOut['flutter'], 'true');
    expect(goldenOut['dart_guard'], 'true');
    expect(goldenOut['rust_linux'], 'false');

    final mainDispatch = runCiPlanner(tmp, 'workflow_dispatch', <String>[
      'apps/bistre_app/test/goldens/linux/matrix-chat-day-desktop-100-en.png',
    ], ref: 'refs/heads/main');
    expect(
      (mainDispatch['plan'] as Map<String, dynamic>)['selected_jobs'],
      allJobs,
    );

    final mainFull = runCiPlanner(
      tmp,
      'workflow_dispatch',
      <String>[
        'apps/bistre_app/test/goldens/linux/matrix-chat-day-desktop-100-en.png',
      ],
      ref: 'refs/heads/main',
      full: true,
    );
    expect(
      (mainFull['plan'] as Map<String, dynamic>)['selected_jobs'],
      allJobs,
    );

    final mainManifest = runCiPlanner(tmp, 'push', <String>[
      'pubspec.yaml',
    ], ref: 'refs/heads/main');
    expect(
      (mainManifest['plan'] as Map<String, dynamic>)['selected_jobs'],
      allJobs,
    );

    final omittedRef = runCiPlanner(tmp, 'workflow_dispatch', <String>[
      'apps/bistre_app/test/goldens/linux/matrix-chat-day-desktop-100-en.png',
    ]);
    expect(
      (omittedRef['plan'] as Map<String, dynamic>)['selected_jobs'],
      allJobs,
    );
  });

  test('ci_planner.py emits dart_guard, rust_full_workspace, and impacted_crates outputs', () {
    final tmp = Directory.systemTemp.createTempSync('bistre_planner_scope_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final daemonEdit = runCiPlanner(tmp, 'pull_request', <String>[
      'crates/bistre-daemon/src/main.rs',
    ]);
    final daemonOut = daemonEdit['outputs'] as Map<String, dynamic>;
    expect(daemonOut['dart_guard'], 'false');
    expect(daemonOut['rust_full_workspace'], 'false');
    expect(daemonOut['impacted_crates'], '["bistre-daemon"]');

    final lockEdit = runCiPlanner(tmp, 'pull_request', <String>['Cargo.lock']);
    final lockOut = lockEdit['outputs'] as Map<String, dynamic>;
    expect(lockOut['dart_guard'], 'true');
    expect(lockOut['rust_full_workspace'], 'true');
    expect(lockOut['impacted_crates'], '[]');

    final perfPr = runCiPlanner(tmp, 'pull_request', <String>[
      'apps/bistre_app/integration_test/streaming_perf_test.dart',
    ]);
    final perfPrOut = perfPr['outputs'] as Map<String, dynamic>;
    expect(perfPrOut['desktop_linux'], 'false');
    expect(perfPrOut['desktop_windows'], 'false');

    final perfMain = runCiPlanner(tmp, 'push', <String>[
      'apps/bistre_app/integration_test/streaming_perf_test.dart',
    ], ref: 'refs/heads/main');
    final perfMainOut = perfMain['outputs'] as Map<String, dynamic>;
    expect(perfMainOut['desktop_linux'], 'true');
    expect(perfMainOut['desktop_windows'], 'true');
  });
}
