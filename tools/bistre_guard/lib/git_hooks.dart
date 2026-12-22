import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import 'check_all.dart';
import 'receipt.dart';

export 'receipt.dart';

/// Checks whether any pushed ref range modifies `crates/**`.
bool pushRangeTouchesCrates(Directory repoRoot, List<String> refLines) {
  const zeroSha = '0000000000000000000000000000000000000000';
  for (final raw in refLines) {
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length < 4) continue;
    final localSha = parts[1];
    final remoteSha = parts[3];
    if (localSha == zeroSha) continue;
    final List<String> diffArgs = remoteSha == zeroSha
        ? <String>[
            'log',
            '--format=',
            '--name-only',
            '-m',
            localSha,
            '--not',
            '--remotes',
            '--',
            'crates/',
          ]
        : <String>[
            'diff',
            '--name-only',
            '$remoteSha..$localSha',
            '--',
            'crates/',
          ];
    final res = Process.runSync(
      'git',
      diffArgs,
      workingDirectory: repoRoot.path,
    );
    if (res.exitCode != 0 || (res.stdout as String).trim().isNotEmpty) {
      return true;
    }
  }
  return false;
}

/// Pre-push gate: clean tree, full `just check-all`, mandatory real FFI test on `crates/**`
/// edits, TOCTOU tree-SHA verification, and HMAC-SHA256 signed verification receipt.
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

  final checkCode = await runFastCheckAll(repoRoot);
  if (checkCode != 0) return checkCode;

  final touchesCrates = pushRangeTouchesCrates(repoRoot, refLines);
  if (touchesCrates) {
    stdout.writeln(
      '==> pre-push: crates/** changed; running mandatory real FFI round-trip test',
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
    ffiTested: touchesCrates,
  );
  final verifyErr = verifyVerificationReceipt(
    repoRoot,
    expectedTreeSha: after.treeSha,
    requireFfiTested: touchesCrates,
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
      detail: 'verified tree ${after.treeSha} (ffi_tested=$touchesCrates)',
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
