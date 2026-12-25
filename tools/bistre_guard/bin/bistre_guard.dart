import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/check_all.dart';
import 'package:bistre_guard/elf_verify.dart';
import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/gates/plan_path_verifier.dart';
import 'package:bistre_guard/gates/test_quality_gates.dart';
import 'package:bistre_guard/git_hooks.dart';
import 'package:bistre_guard/ledger.dart';
import 'package:bistre_guard/runner/cli_runner.dart';
import 'package:bistre_guard/runner/flutter_test_runner.dart';
import 'package:bistre_guard/runner/guard_cli_report.dart';
import 'package:bistre_guard/runner/workspace_cli_report.dart';
import 'package:bistre_guard/storage_qc.dart';
import 'package:bistre_i18n/bistre_i18n.dart';
import 'package:bistre_i18n/cli_ui.dart';

const String _usage = '''
Usage: bistre_guard [command] [flags]

Commands:
  (none) [--format jsonl] [--json] [--github-annotations] [--summary-file <p>]
         [--with-fmt] [--verbose] [--sloc <paths...>]
                           Run repository guards (or `--sloc <paths...>` for SLOC vs allowlist cap)
  check-all [--fast|--full] Run parallel fast verification suite (or --fast / --full exhaustive run)
  check-full               Alias for `check-all --full` (includes doctests & heavy fuzz/stress/bench)
  check-fast               Alias for `check-all --fast`
  step [flags] -- <cmd>    Run an external tool with quiet-on-green Bistre formatting & Ariadne cards
  run-flutter-tests [fl]   Run 4 parallel Flutter test shards with live progress & <= 10.0s budget
  i18n-check / i18n-gen    Validate ICU localization catalogs or regenerate typed L10nKey assets
  policy-verify            Verify .guard/policy.lock.json SHA-256 hashes and numeric ratchets
  policy-rehash [--yes]    Deterministically update .guard/policy.lock.json (non-interactive; --yes accepted)
  assertion-delta          Fail if net test assertion count drops > 10% (`--base-sha`, `--head-sha`)
  pre-commit / pre-push    Verify staged git index blobs or run full pre-push verification + receipt
  verify-receipt           Verify the signed HMAC-SHA256 tree-SHA receipt against HEAD^{tree}
  dead-code [--strict]     Scan for unused public Rust items, Dart files/classes, and L10nKey entries
  disk / prune / status    Report budgets, prune stale caches/logs, or show unverified files
  affected [--run]         Print (or run) the just recipes affected by unverified files
  record                   Record current file fingerprints after a green verification run
  locked [--no-prune] <c>  Run a heavy command under the single-run lock (optional `--no-prune`)
  clippy-check             Run Clippy complexity gate (`--features`, `-p`, `--target`, `--no-prune`)
  ffi-isolation            Verify desktop IPC-only `bistre-ffi` links zero core/SQLite/HTTP/regex crates
  smoke / verify-elf       Run daemon health smoke test or verify 16 KiB PT_LOAD ELF alignment
  verify-plan [paths...]   Verify Markdown plan/ADR paths and justfile recipes
  check-test-runtimes <f>  Verify `flutter test --reporter json` suites stay <= 10.0s
  perf [flags]             Streaming frame probe + 300-chat desktop & daemon idle RSS budgets
''';

Future<void> main(List<String> args) async {
  final repoRoot = _findRepoRoot(Directory.current);
  final options = CliOutputOptions.parse(args);
  final command = args.isEmpty || args.first.startsWith('--') ? '' : args.first;
  switch (command) {
    case '':
      exitCode = await runNativeGuardDelegated(repoRoot, <String>[
        '--guard',
        ...args,
      ]);
    case 'check-all':
      exitCode = args.contains('--fast')
          ? await runFastGate(repoRoot)
          : args.contains('--full')
          ? await runFullCheckAll(repoRoot)
          : await runFastCheckAll(repoRoot);
    case 'check-full':
      exitCode = await runFullCheckAll(repoRoot);
    case 'check-fast':
      exitCode = await runFastGate(repoRoot);
    case 'step':
      exitCode = await runStepCli(repoRoot, args);
    case 'run-flutter-tests':
      exitCode = await runFlutterTestsCli(repoRoot, args);
    case 'i18n-check':
      exitCode = await runNativeGuardDelegated(repoRoot, <String>[
        '--guard',
        '--i18n-check',
        ...args.sublist(1),
      ]);
    case 'i18n-gen':
      final sw = Stopwatch()..start();
      generateL10nArtifacts(
        catalogDir: Directory('${repoRoot.path}/l10n/catalog'),
        dartOutFile: File(
          '${repoRoot.path}/apps/bistre_app/lib/l10n/l10n_keys.g.dart',
        ),
        assetOutDir: Directory('${repoRoot.path}/apps/bistre_app/assets/l10n'),
      );
      sw.stop();
      stdout.writeln(
        TerminalReporter.auto().renderCheckRow(
          CheckStatus.pass,
          'i18n-gen',
          detail: 'apps/bistre_app/lib/l10n/l10n_keys.g.dart + assets/l10n',
          elapsedMs: sw.elapsedMilliseconds,
        ),
      );
    case 'policy-verify':
      exitCode = await runNativeGuardDelegated(repoRoot, <String>[
        '--guard',
        '--policy-verify',
        ...args.sublist(1),
      ]);
    case 'policy-rehash':
      exitCode = await runNativeGuardDelegated(repoRoot, <String>[
        '--policy-rehash',
        ...args.sublist(1),
      ]);
    case 'assertion-delta':
      exitCode = runAssertionDeltaCli(repoRoot, args, jsonl: options.jsonl);
    case 'pre-commit':
      exitCode = await runNativeGuardDelegated(repoRoot, <String>[
        '--pre-commit',
        ...args.sublist(1),
      ]);
    case 'pre-push':
      final refLines = <String>[];
      if (!stdin.hasTerminal) {
        final raw = await stdin.transform(utf8.decoder).join();
        refLines.addAll(raw.split('\n').where((l) => l.trim().isNotEmpty));
      }
      exitCode = await runPrePush(repoRoot, refLines);
    case 'verify-receipt':
      final head = readGitHeadTree(repoRoot);
      if (head == null) {
        stderr.writeln('ERROR: could not resolve git HEAD^{tree}.');
        exitCode = 1;
        return;
      }
      final err = verifyVerificationReceipt(
        repoRoot,
        expectedTreeSha: head.treeSha,
        requireFfiTested: args.contains('--require-ffi'),
      );
      if (err != null) {
        stderr.writeln('RECEIPT ERROR: $err');
        exitCode = 1;
        return;
      }
      stdout.writeln(
        TerminalReporter.auto().renderCheckRow(
          CheckStatus.pass,
          'verify-receipt',
          detail: 'tree ${head.treeSha}',
        ),
      );
    case 'dead-code':
      exitCode = runDeadCodeCli(repoRoot, args);
    case 'clean-gallery':
      final galleryDir = Directory(
        '${repoRoot.path}/apps/bistre_app/build/ui_gallery',
      );
      if (galleryDir.existsSync()) galleryDir.deleteSync(recursive: true);
    case 'disk':
      runDiskCli(repoRoot);
    case 'prune':
      runPruneCli(repoRoot);
    case 'status':
      runStatusCli(repoRoot);
    case 'affected':
      exitCode = await _affected(repoRoot, run: args.contains('--run'));
    case 'record':
      final fingerprints = fingerprintWorkspace(repoRoot);
      writeLedger(repoRoot, fingerprints);
      stdout.writeln(
        TerminalReporter.auto().renderCheckRow(
          CheckStatus.pass,
          'record',
          detail: '${fingerprints.length} verified file fingerprint(s)',
        ),
      );
    case 'locked':
      final noPrune = args.length > 1 && args[1] == '--no-prune';
      final cmdIdx = noPrune ? 2 : 1;
      if (args.length <= cmdIdx) {
        stderr.write(_usage);
        exitCode = 64;
        return;
      }
      exitCode = await _locked(
        repoRoot,
        args[cmdIdx],
        args.sublist(cmdIdx + 1),
        autoPrune: !noPrune,
      );
    case 'smoke':
      exitCode = await runSmokeCli(repoRoot);
    case 'verify-elf':
      if (args.length != 2) {
        stderr.write(_usage);
        exitCode = 64;
        return;
      }
      final results = verifyElfPath(args[1]);
      for (final r in results) {
        stdout.writeln(r.describe());
      }
      if (results.isEmpty || results.any((r) => !r.isValid)) exitCode = 1;
    case 'clippy-check':
      exitCode = await runClippyCheckCli(repoRoot, args);
    case 'ffi-isolation':
      exitCode = await runFfiIsolationGate(repoRoot);
    case 'verify-plan':
      exitCode = runVerifyPlanCli(repoRoot, args);
    case 'check-test-runtimes':
      exitCode = runCheckTestRuntimesCli(args);
    case 'perf':
      exitCode = await runPerfCli(repoRoot, args);
    default:
      stderr.write(_usage);
      exitCode = 64;
  }
}

Future<int> _affected(Directory repoRoot, {required bool run}) async {
  final current = fingerprintWorkspace(repoRoot);
  final pending = unverifiedPaths(current, readLedger(repoRoot));
  final recipes = recipesFor(stacksFor(pending));
  if (pending.isEmpty) {
    stdout.writeln('Nothing to verify.');
    return 0;
  }
  stdout.writeln(recipes.join(' '));
  if (!run) return 0;
  for (final recipe in recipes) {
    final proc = await Process.start(
      'just',
      <String>[recipe],
      workingDirectory: repoRoot.path,
      mode: ProcessStartMode.inheritStdio,
      runInShell: Platform.isWindows,
    );
    final code = await proc.exitCode;
    if (code != 0) return code;
  }
  writeLedger(repoRoot, fingerprintWorkspace(repoRoot));
  return 0;
}

Future<int> _locked(
  Directory repoRoot,
  String executable,
  List<String> args, {
  bool autoPrune = true,
}) async {
  final lock = SingleRunLock.tryAcquire(repoRoot);
  if (lock == null) {
    stderr.writeln(
      'ERROR: another heavy verification run holds $verificationDir/$lockFileName; wait for it to finish.',
    );
    return 75;
  }
  try {
    final proc = await Process.start(
      executable,
      args,
      mode: ProcessStartMode.inheritStdio,
      runInShell: Platform.isWindows,
    );
    final code = await proc.exitCode;
    if (autoPrune) {
      final report = autoEnforceStorageBudget(repoRoot);
      if (report != null) {
        stdout.writeln(
          'Storage budget exceeded: auto-pruned ${report.removedEntries} entries (${formatBytes(report.reclaimedBytes)}).',
        );
      }
    }
    return code;
  } finally {
    lock.release();
  }
}

Directory _findRepoRoot(Directory start) {
  var dir = start.absolute;
  while (true) {
    if (File('${dir.path}/AGENTS.md').existsSync() &&
        File('${dir.path}/Cargo.toml').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      return start.absolute;
    }
    dir = parent;
  }
}
