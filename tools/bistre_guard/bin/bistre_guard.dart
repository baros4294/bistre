import 'dart:convert';
import 'dart:io';

import 'package:bistre_guard/app_memory.dart';
import 'package:bistre_guard/binary_smoke.dart';
import 'package:bistre_guard/bistre_guard.dart';
import 'package:bistre_guard/check_all.dart';
import 'package:bistre_guard/dead_code_audit.dart';
import 'package:bistre_guard/elf_verify.dart';
import 'package:bistre_guard/gates/clippy_gate.dart';
import 'package:bistre_guard/gates/plan_path_verifier.dart';
import 'package:bistre_guard/git_hooks.dart';
import 'package:bistre_guard/guard_violation.dart';
import 'package:bistre_guard/ledger.dart';
import 'package:bistre_guard/perf_runner.dart';
import 'package:bistre_guard/policy_lock.dart';
import 'package:bistre_guard/sloc_and_splinter_gates.dart';
import 'package:bistre_guard/storage_qc.dart';
import 'package:bistre_i18n/bistre_i18n.dart';

const String _usage = '''
Usage: bistre_guard [command] [flags]

Commands:
  (none) [--format jsonl] [--with-fmt]
                           Run all repository guards (policy lock, syn AST, i18n, ratchets, hygiene, CI security; --with-fmt adds rustfmt/dart format)
  check-all [--fast]       Run full verification suite (or --fast static/lint/guard/dead-code gate)
  check-fast               Alias for `check-all --fast`
  i18n-check               Validate ICU localization catalogs, Rust DiagnosticKey parity, and generated assets
  i18n-gen                 Regenerate typed Dart L10nKey enum and compact bundled locale assets
  policy-verify            Verify .guard/policy.lock.json SHA-256 hashes and numeric ratchets
  policy-rehash            Interactively update .guard/policy.lock.json (requires human TTY; zero env-var bypass)
  assertion-delta --base-sha <sha> --head-sha <sha> [--allow-reduction] [--format jsonl]
                           Fail if net test assertion count drops > 10% without refactor approval
  pre-commit [--format jsonl]
                           Verify staged git index blobs only (<3s, never reads dirty working tree)
  pre-push                 Run full check-all, mandatory real FFI test on crates/** changes, and tree-SHA receipt
  verify-receipt [--require-ffi]
                           Verify the signed HMAC-SHA256 tree-SHA receipt against HEAD^{tree}
  dead-code [--strict]     Scan for unused public Rust items, Dart files/classes, and L10nKey entries
  disk                     Report workspace build-cache usage against Spec 11 budgets
  prune                    Non-destructively prune stale Cargo/Flutter caches and oversized logs
  status                   Show storage warnings and files not yet verified by a green run
  affected [--run]         Print (or run) the just recipes affected by unverified files
  record                   Record current file fingerprints after a green verification run
  locked <cmd> [args]      Run a heavy command under the single-run lock, then enforce budgets
  smoke                    Build bistre-daemon (debug) and run the CI smoke check
  verify-elf <path>        Verify 16 KiB PT_LOAD alignment of a .so, directory, or APK
  perf [--android] [--skip-desktop] [--skip-streaming] [--app-memory] [--strict]
       [--rss-report-only]
                           Streaming frame probe + 300-chat desktop cold start / idle RSS
''';

bool _wantsJsonl(List<String> args) {
  final idx = args.indexOf('--format');
  return (idx != -1 && idx + 1 < args.length && args[idx + 1] == 'jsonl') ||
      args.contains('--format=jsonl');
}

Future<void> main(List<String> args) async {
  final repoRoot = _findRepoRoot(Directory.current);
  final jsonl = _wantsJsonl(args);
  final command = args.isEmpty || args.first.startsWith('--') ? '' : args.first;
  switch (command) {
    case '':
      _runGuards(repoRoot, jsonl: jsonl, checkFmt: args.contains('--with-fmt'));
    case 'check-all':
      exitCode = args.contains('--fast')
          ? await runFastGate(repoRoot)
          : await runFastCheckAll(repoRoot);
    case 'check-fast':
      exitCode = await runFastGate(repoRoot);
    case 'i18n-check':
      exitCode = _runI18nCheck(repoRoot, jsonl: jsonl);
    case 'i18n-gen':
      generateL10nArtifacts(
        catalogDir: Directory('${repoRoot.path}/l10n/catalog'),
        dartOutFile: File(
          '${repoRoot.path}/apps/bistre_app/lib/l10n/l10n_keys.g.dart',
        ),
        assetOutDir: Directory('${repoRoot.path}/apps/bistre_app/assets/l10n'),
      );
      stdout.writeln(
        'GENERATED: apps/bistre_app/lib/l10n/l10n_keys.g.dart and apps/bistre_app/assets/l10n',
      );
    case 'policy-verify':
      final errors = <String>[];
      checkPolicyLock(repoRoot, workspaceFiles(repoRoot), errors);
      if (errors.isNotEmpty) {
        for (final err in errors) {
          final v = GuardViolation.fromLegacyError(err);
          if (jsonl) {
            stdout.writeln(v.toJsonLine());
          } else {
            stderr.writeln('POLICY ERROR: ${v.formatHuman()}');
          }
        }
        exitCode = 1;
        return;
      }
      stdout.writeln('OK: $policyLockRelPath verified.');
    case 'policy-rehash':
      exitCode = runInteractivePolicyRehash(repoRoot, workspaceFiles(repoRoot));
    case 'assertion-delta':
      exitCode = _runAssertionDelta(repoRoot, args, jsonl: jsonl);
    case 'pre-commit':
      exitCode = await runPreCommit(repoRoot, jsonl: jsonl);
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
      stdout.writeln('OK: receipt verified for tree ${head.treeSha}.');
    case 'dead-code':
      exitCode = _runDeadCodeAudit(repoRoot, strict: args.contains('--strict'));
    case 'clean-gallery':
      final galleryDir = Directory(
        '${repoRoot.path}/apps/bistre_app/build/ui_gallery',
      );
      if (galleryDir.existsSync()) galleryDir.deleteSync(recursive: true);
    case 'disk':
      stdout.write(renderDiskReport(measureStorage(repoRoot)));
    case 'prune':
      final before = measureStorage(repoRoot);
      final report = pruneWorkspace(repoRoot);
      stdout
        ..writeln('Before:')
        ..write(renderDiskReport(before))
        ..writeln(
          'Pruned ${report.removedEntries} stale entr${report.removedEntries == 1 ? 'y' : 'ies'}, '
          'reclaimed ${formatBytes(report.reclaimedBytes)}.',
        )
        ..writeln('After:')
        ..write(renderDiskReport(measureStorage(repoRoot)));
    case 'status':
      _status(repoRoot);
    case 'affected':
      exitCode = await _affected(repoRoot, run: args.contains('--run'));
    case 'record':
      final fingerprints = fingerprintWorkspace(repoRoot);
      writeLedger(repoRoot, fingerprints);
      stdout.writeln(
        'Recorded ${fingerprints.length} verified file fingerprint(s).',
      );
    case 'locked':
      if (args.length < 2) {
        stderr.write(_usage);
        exitCode = 64;
        return;
      }
      exitCode = await _locked(repoRoot, args[1], args.sublist(2));
    case 'smoke':
      final failures = await runBinarySmoke(repoRoot);
      for (final f in failures) {
        stderr.writeln('SMOKE ERROR: $f');
      }
      if (failures.isNotEmpty) {
        exitCode = 1;
        return;
      }
      stdout.writeln('OK: bistre-daemon health check.');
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
    case 'verify-plan':
      exitCode = runVerifyPlanCli(repoRoot, args);
    case 'perf':
      final pkgIdx = args.indexOf('--package');
      final androidPkg = pkgIdx != -1 && pkgIdx + 1 < args.length
          ? args[pkgIdx + 1]
          : androidApplicationId;
      exitCode = await _perf(
        repoRoot,
        android: args.contains('--android'),
        androidPackage: androidPkg,
        desktop: !args.contains('--skip-desktop'),
        strict: args.contains('--strict'),
        rssHardFail: !args.contains('--rss-report-only'),
        streaming: !args.contains('--skip-streaming'),
        appMemory: args.contains('--app-memory'),
      );
    default:
      stderr.write(_usage);
      exitCode = 64;
  }
}

int _runAssertionDelta(
  Directory repoRoot,
  List<String> args, {
  required bool jsonl,
}) {
  String flagValue(String name) {
    final idx = args.indexOf(name);
    if (idx != -1 && idx + 1 < args.length) return args[idx + 1];
    final prefix = '$name=';
    for (final a in args) {
      if (a.startsWith(prefix)) return a.substring(prefix.length);
    }
    return '';
  }

  final baseSha = flagValue('--base-sha');
  final headSha = flagValue('--head-sha');
  final allowReduction = args.contains('--allow-reduction');
  if (baseSha.isEmpty || headSha.isEmpty) {
    stderr.writeln(
      'ERROR: assertion-delta requires --base-sha <sha> and --head-sha <sha>.',
    );
    return 64;
  }
  final report = computeGitAssertionDelta(
    repoRoot,
    baseSha: baseSha,
    headSha: headSha,
  );
  if (report.exceedsDropBudget && !allowReduction) {
    final v = GuardViolation(
      file: '',
      line: 0,
      rule: 'assertion-delta',
      severity: 'error',
      message:
          'Net test assertions dropped by ${report.dropPercent.toStringAsFixed(1)}% '
          '(${report.baseCount} -> ${report.headCount} across ${report.changedTestFiles} changed test file(s); cap ${maxAssertionDropPercent.toStringAsFixed(0)}%).',
      fixHint: fixHintForRule('assertion-delta'),
    );
    if (jsonl) {
      stdout.writeln(v.toJsonLine());
    } else {
      stderr.writeln('GUARD ERROR: ${v.formatHuman()}');
    }
    return 1;
  }
  if (!jsonl) {
    stdout.writeln(
      'OK: assertion-delta (${report.baseCount} -> ${report.headCount} across '
      '${report.changedTestFiles} changed test file(s), drop ${report.dropPercent.toStringAsFixed(1)}%).',
    );
  }
  return 0;
}

int _runI18nCheck(Directory repoRoot, {required bool jsonl}) {
  final errors = <String>[];
  checkI18nInGuard(repoRoot, errors);
  if (errors.isNotEmpty) {
    for (final err in errors) {
      final v = GuardViolation.fromLegacyError(err);
      if (jsonl) {
        stdout.writeln(v.toJsonLine());
      } else {
        stderr.writeln('ERROR: $err');
      }
    }
    return 1;
  }
  if (!jsonl) {
    stdout.writeln(
      'OK: all ICU localization catalogs, Rust DiagnosticKey parity, and generated assets passed validation.',
    );
  }
  return 0;
}

Future<int> _perf(
  Directory repoRoot, {
  required bool android,
  String androidPackage = androidApplicationId,
  required bool desktop,
  bool strict = false,
  bool rssHardFail = true,
  bool streaming = true,
  bool appMemory = false,
}) async {
  final metrics = <PerfMetric>[];
  final notes = <String>[];
  Future<void> section(Future<List<PerfMetric>> Function() run) async {
    try {
      metrics.addAll(await run());
    } on StateError catch (e) {
      notes.add('SKIP ${e.message}');
    }
  }

  if (streaming) await section(() => runStreamingProbe(repoRoot));
  if (appMemory) await section(() => runAppOwnedMemory(repoRoot));
  if (desktop) {
    await section(
      () => runDesktopColdStart(repoRoot, rssHardFail: rssHardFail),
    );
  }
  if (android) {
    await section(() => runAndroidProbe(packageName: androidPackage));
  }
  for (final m in metrics) {
    stdout.writeln(m.describe());
  }
  for (final n in notes) {
    stdout.writeln(n);
  }
  if (strict && notes.isNotEmpty) return 1;
  return metrics.any((m) => m.failed) ? 1 : 0;
}

void _runGuards(
  Directory repoRoot, {
  required bool jsonl,
  bool checkFmt = false,
}) {
  final result = runRepoGuards(repoRoot);
  final violations = <GuardViolation>[...result.violations];
  if (checkFmt) {
    _appendFormatCheckViolations(repoRoot, violations);
  }
  if (violations.isNotEmpty) {
    if (jsonl) {
      for (final v in violations) {
        stdout.writeln(v.toJsonLine());
      }
    } else {
      for (final v in violations) {
        stderr.writeln('GUARD ERROR: ${v.formatHuman()}');
      }
      stderr.writeln(
        '\nFAILED: ${violations.length} repository rigor violation(s) detected.',
      );
    }
    exitCode = 1;
    return;
  }
  if (!jsonl) {
    stdout.writeln(
      'OK: all Bistre policy-lock, syn AST, i18n, ratchet, hygiene, doc, version, and CI guards passed.',
    );
  }
}

void _appendFormatCheckViolations(
  Directory repoRoot,
  List<GuardViolation> violations,
) {
  final rustFmt = Process.runSync(
    'cargo',
    const <String>['fmt', '--all', '--', '--check'],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (rustFmt.exitCode != 0) {
    violations.add(
      const GuardViolation(
        file: 'Cargo.toml',
        line: 1,
        rule: 'fmt',
        severity: 'error',
        message: 'Rust workspace has unformatted files (`cargo fmt --all -- --check` failed).',
        fixHint: 'Run `just fmt` (`cargo fmt --all`); never pack lines to stay under SLOC caps.',
      ),
    );
  }
  final dartFmt = Process.runSync(
    'dart',
    const <String>[
      'format',
      '--output=none',
      '--set-exit-if-changed',
      'apps/bistre_app/lib',
      'apps/bistre_app/test',
      'apps/bistre_app/hook',
      'tools/bistre_lints',
      'tools/bistre_i18n',
      'tools/bistre_guard',
    ],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (dartFmt.exitCode != 0) {
    violations.add(
      const GuardViolation(
        file: 'apps/bistre_app/pubspec.yaml',
        line: 1,
        rule: 'fmt',
        severity: 'error',
        message: 'Dart workspace has unformatted files (`dart format --output=none --set-exit-if-changed` failed).',
        fixHint: 'Run `just fmt` (`dart format`); never pack expressions onto long lines to dodge SLOC caps.',
      ),
    );
  }
}

int _runDeadCodeAudit(Directory repoRoot, {required bool strict}) {
  final dead = scanDeadPublicSymbols(repoRoot);
  for (final d in dead) {
    stdout.writeln(d.describe());
  }
  stdout.writeln(
    dead.isEmpty
        ? 'OK: zero unused public Rust items, Dart files/classes, or L10nKey entries found.'
        : 'Found ${dead.length} unused public symbol(s) / L10nKey entry(ies).',
  );
  return strict && dead.isNotEmpty ? 1 : 0;
}

void _status(Directory repoRoot) {
  for (final u in measureStorage(repoRoot).where((u) => u.overBudget)) {
    stdout.writeln(
      'WARNING: ${u.budget.label} is ${formatBytes(u.bytes)} (budget ${formatBytes(u.budget.maxBytes)}); run `just prune`.',
    );
  }
  final pending = unverifiedPaths(
    fingerprintWorkspace(repoRoot),
    readLedger(repoRoot),
  );
  if (pending.isEmpty) {
    stdout.writeln('All files verified by the last green run.');
    return;
  }
  stdout.writeln('Not yet verified: ${pending.length} file(s).');
  for (final p in pending.take(20)) {
    stdout.writeln('  $p');
  }
  if (pending.length > 20) stdout.writeln('  ...');
  stdout.writeln(
    'Next check: just ${recipesFor(stacksFor(pending)).join(' ')}',
  );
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
  List<String> args,
) async {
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
    final report = autoEnforceStorageBudget(repoRoot);
    if (report != null) {
      stdout.writeln(
        'Storage budget exceeded: auto-pruned ${report.removedEntries} entries (${formatBytes(report.reclaimedBytes)}).',
      );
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
