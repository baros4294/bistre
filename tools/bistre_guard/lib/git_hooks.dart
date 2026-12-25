import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import 'check_all.dart';
import 'receipt.dart';

export 'receipt.dart';

const Map<String, List<String>> _crateReverseDeps = <String, List<String>>{
  'bistre-protocol': <String>[
    'bistre-crypto',
    'bistre-ipc-client',
    'bistre-storage',
    'bistre-core',
    'bistre-ffi',
    'bistre-daemon',
  ],
  'bistre-crypto': <String>[
    'bistre-ipc-client',
    'bistre-storage',
    'bistre-core',
    'bistre-ffi',
    'bistre-daemon',
  ],
  'bistre-ipc-client': <String>['bistre-core', 'bistre-ffi', 'bistre-daemon'],
  'bistre-storage': <String>['bistre-core', 'bistre-ffi', 'bistre-daemon'],
  'bistre-core': <String>['bistre-ffi', 'bistre-daemon'],
  'bistre-ffi': <String>[],
  'bistre-daemon': <String>[],
  'bistre-lint-ast': <String>[],
};

/// Scoped local verification plan computed from changed paths in a push range.
class PrePushScope {
  const PrePushScope({
    required this.runRust,
    required this.rustPackages,
    required this.runFlutter,
    required this.runTools,
    required this.runFfiRoundtrip,
  });

  static const PrePushScope full = PrePushScope(
    runRust: true,
    rustPackages: null,
    runFlutter: true,
    runTools: true,
    runFfiRoundtrip: true,
  );

  final bool runRust;
  final List<String>? rustPackages;
  final bool runFlutter;
  final bool runTools;
  final bool runFfiRoundtrip;
}

/// Collects repo-relative paths modified across all pushed ref ranges.
/// Returns `null` (fail-closed) when `refLines` has no valid updates or git fails.
List<String>? collectPushChangedFiles(
  Directory repoRoot,
  List<String> refLines,
) {
  const zeroSha = '0000000000000000000000000000000000000000';
  final changed = <String>{};
  var sawNonDeleteRef = false;
  for (final raw in refLines) {
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) continue;
    final localSha = parts[1];
    final remoteSha = parts[3];
    if (localSha == zeroSha) continue;
    sawNonDeleteRef = true;
    final diffArgs = remoteSha == zeroSha
        ? <String>[
            'log',
            '--format=',
            '--name-only',
            '-m',
            localSha,
            '--not',
            '--remotes',
          ]
        : <String>['diff', '--name-only', '$remoteSha..$localSha'];
    final res = Process.runSync(
      'git',
      diffArgs,
      workingDirectory: repoRoot.path,
    );
    if (res.exitCode != 0) return null;
    for (final line in (res.stdout as String).split('\n')) {
      final path = line.trim().replaceAll('\\', '/');
      if (path.isNotEmpty) changed.add(path);
    }
  }
  if (!sawNonDeleteRef) return const <String>[];
  return changed.toList()..sort();
}

/// Computes the minimal local pre-push verification scope from [changedFiles].
/// When [changedFiles] is `null`, fails closed to [PrePushScope.full].
PrePushScope planPrePushScope(List<String>? changedFiles) {
  if (changedFiles == null) return PrePushScope.full;
  var runRust = false;
  var rustFullWorkspace = false;
  var runFlutter = false;
  var runTools = false;
  var runFfiRoundtrip = false;
  final impactedCrates = <String>{};

  for (final raw in changedFiles) {
    final p = raw.replaceAll('\\', '/');
    if (p == 'Cargo.toml' ||
        p == 'Cargo.lock' ||
        p == 'rust-toolchain.toml' ||
        p == 'clippy.toml' ||
        p == 'deny.toml' ||
        p.startsWith('.cargo/') ||
        p.startsWith('.config/')) {
      runRust = true;
      rustFullWorkspace = true;
      if (p == 'Cargo.toml' || p == 'Cargo.lock') {
        runFfiRoundtrip = true;
        runFlutter = true;
      }
      continue;
    }
    if (p.startsWith('crates/')) {
      runRust = true;
      final segs = p.split('/');
      if (segs.length >= 2 && _crateReverseDeps.containsKey(segs[1])) {
        impactedCrates
          ..add(segs[1])
          ..addAll(_crateReverseDeps[segs[1]]!);
      } else {
        rustFullWorkspace = true;
      }
      if (p.startsWith('crates/bistre-ffi/')) {
        runFfiRoundtrip = true;
        runFlutter = true;
      }
      continue;
    }
    if (p.startsWith('tools/bistre-lint-ast/')) {
      runRust = true;
      impactedCrates.add('bistre-lint-ast');
      continue;
    }
    if (p.startsWith('apps/bistre_app/lib/bridge/') ||
        p.startsWith('apps/bistre_app/hook/') ||
        p == 'apps/bistre_app/test/ffi_roundtrip_test.dart') {
      runRust = true;
      impactedCrates.add('bistre-ffi');
      runFlutter = true;
      runFfiRoundtrip = true;
      continue;
    }
    if (p.startsWith('apps/') ||
        p.startsWith('l10n/') ||
        p == 'docs/DESIGN.md') {
      runFlutter = true;
      continue;
    }
    if (p.startsWith('tools/')) {
      runTools = true;
      continue;
    }
    if (p == 'pubspec.yaml' ||
        p == 'pubspec.lock' ||
        p == 'analysis_options.yaml') {
      runFlutter = true;
      runTools = true;
    }
  }

  final sortedCrates = impactedCrates.toList()..sort();
  return PrePushScope(
    runRust: runRust,
    rustPackages: (!runRust || rustFullWorkspace || sortedCrates.isEmpty)
        ? null
        : sortedCrates,
    runFlutter: runFlutter,
    runTools: runTools,
    runFfiRoundtrip: runFfiRoundtrip,
  );
}

/// Checks whether any pushed ref range modifies `crates/**`.
bool pushRangeTouchesCrates(Directory repoRoot, List<String> refLines) {
  final changed = collectPushChangedFiles(repoRoot, refLines);
  if (changed == null) return true;
  return changed.any((p) => p.startsWith('crates/'));
}

/// Pre-push gate: clean tree, scoped fast `check-all`, mandatory real FFI test when
/// `bistre-ffi` or Dart FFI bridge changes, TOCTOU tree-SHA verification, and receipt.
Future<int> runPrePush(Directory repoRoot, List<String> refLines) async {
  if (!isWorkingTreeClean(repoRoot)) {
    stderr.writeln(
      'PRE-PUSH ERROR: working tree has uncommitted changes; commit or stash before pushing.',
    );
    return 1;
  }

  final before = readGitHeadTree(repoRoot);
  if (before == null) {
    stderr.writeln('PRE-PUSH ERROR: could not resolve git HEAD^{tree}.');
    return 1;
  }

  const zeroSha = '0000000000000000000000000000000000000000';
  for (final raw in refLines) {
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) continue;
    final localSha = parts[1];
    if (localSha == zeroSha) continue;
    final refTree = Process.runSync('git', <String>[
      'rev-parse',
      '$localSha^{tree}',
    ], workingDirectory: repoRoot.path);
    if (refTree.exitCode != 0 ||
        (refTree.stdout as String).trim() != before.treeSha) {
      stderr.writeln(
        'PRE-PUSH ERROR: pushed ref $localSha does not match checked-out HEAD tree ${before.treeSha}.',
      );
      return 1;
    }
  }

  final changedFiles = refLines.isEmpty
      ? null
      : collectPushChangedFiles(repoRoot, refLines);
  final scope = planPrePushScope(changedFiles);
  final checkCode = await runFastCheckAll(
    repoRoot,
    rustPackages: scope.rustPackages,
    runRust: scope.runRust,
    runFlutter: scope.runFlutter,
    runTools: scope.runTools,
  );
  if (checkCode != 0) return checkCode;

  if (scope.runFfiRoundtrip) {
    stdout.writeln(
      '==> pre-push: FFI/bridge changed; running mandatory real FFI round-trip test',
    );
    final ffiCode = await _runRealFfiRoundtripTest(repoRoot);
    if (ffiCode != 0) {
      stderr.writeln(
        'PRE-PUSH ERROR: mandatory real FFI round-trip test failed (exit $ffiCode).',
      );
      return ffiCode;
    }
  }

  if (!isWorkingTreeClean(repoRoot)) {
    stderr.writeln(
      'PRE-PUSH ERROR: working tree mutated during verification; aborting push.',
    );
    return 1;
  }
  final after = readGitHeadTree(repoRoot);
  if (after == null || after.treeSha != before.treeSha) {
    stderr.writeln(
      'PRE-PUSH ERROR: HEAD^{tree} changed during verification (TOCTOU detected).',
    );
    return 1;
  }

  writeVerificationReceipt(
    repoRoot,
    treeSha: after.treeSha,
    headSha: after.headSha,
    ffiTested: scope.runFfiRoundtrip,
  );
  final verifyErr = verifyVerificationReceipt(
    repoRoot,
    expectedTreeSha: after.treeSha,
    requireFfiTested: scope.runFfiRoundtrip,
  );
  if (verifyErr != null) {
    stderr.writeln('PRE-PUSH ERROR: $verifyErr');
    return 1;
  }
  final reporter = TerminalReporter.auto();
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'pre-push',
      detail:
          'verified tree ${after.treeSha} (ffi_tested=${scope.runFfiRoundtrip})',
    ),
  );
  return 0;
}

/// Returns environment overrides for `_runRealFfiRoundtripTest`.
///
/// On Linux, injects a test-only `BISTRE_VAULT_PASSPHRASE` when unset or empty
/// so headless hosts without Secret Service pass and desktop keyrings stay isolated.
/// Returns `null` on non-Linux hosts or when a non-empty passphrase is already set.
Map<String, String>? realFfiRoundtripEnvironment({
  bool? isLinux,
  Map<String, String>? baseEnvironment,
}) {
  final linux = isLinux ?? Platform.isLinux;
  if (!linux) return null;
  final env = baseEnvironment ?? Platform.environment;
  final existing = env['BISTRE_VAULT_PASSPHRASE'];
  if (existing != null && existing.isNotEmpty) return null;
  return const <String, String>{
    'BISTRE_VAULT_PASSPHRASE': 'ci-test-only-vault-passphrase',
  };
}

Future<int> _runRealFfiRoundtripTest(Directory repoRoot) async {
  final build = await Process.start(
    'cargo',
    const <String>['build', '--locked', '-p', 'bistre-ffi'],
    workingDirectory: repoRoot.path,
    mode: ProcessStartMode.inheritStdio,
    runInShell: Platform.isWindows,
  );
  final buildCode = await build.exitCode;
  if (buildCode != 0) return buildCode;

  final libFile = Platform.isWindows
      ? File('${repoRoot.path}/target/debug/bistre_ffi.dll')
      : Platform.isMacOS
      ? File('${repoRoot.path}/target/debug/libbistre_ffi.dylib')
      : File('${repoRoot.path}/target/debug/libbistre_ffi.so');
  if (!libFile.existsSync()) {
    stderr.writeln(
      'PRE-PUSH ERROR: expected built FFI library at ${libFile.path}.',
    );
    return 1;
  }

  final hookModeFile = File(
    '${repoRoot.path}/apps/bistre_app/.dart_tool/bistre_hook_mode.json',
  );
  hookModeFile.parent.createSync(recursive: true);
  hookModeFile.writeAsStringSync(
    '${jsonEncode(<String, String>{'prebuilt_ffi_lib': libFile.absolute.path.replaceAll('\\', '/')})}\n',
  );
  try {
    final testProc = await Process.start(
      'flutter',
      const <String>['test', 'test/ffi_roundtrip_test.dart'],
      workingDirectory: '${repoRoot.path}/apps/bistre_app',
      environment: realFfiRoundtripEnvironment(),
      mode: ProcessStartMode.inheritStdio,
      runInShell: Platform.isWindows,
    );
    return await testProc.exitCode;
  } finally {
    if (hookModeFile.existsSync()) {
      hookModeFile.deleteSync();
    }
  }
}
