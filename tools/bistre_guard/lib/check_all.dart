import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import 'dead_code_audit.dart';
import 'gates/clippy_gate.dart';
import 'git_hooks.dart'
    show isWorkingTreeClean, readGitHeadTree, writeVerificationReceipt;
import 'guard_violation.dart';
import 'ledger.dart';
import 'runner/cli_runner.dart';
import 'runner/flutter_test_runner.dart';
import 'runner/guard_cli_report.dart'
    show GuardResult, resolveNativeGuardBinary, violationToCard;
import 'runner/workspace_cli_report.dart' show runSmokeCli;
import 'storage_qc.dart';

class _CheckTask {
  const _CheckTask(this.label, this.executable, this.args, {this.repro = ''});

  final String label;
  final String executable;
  final List<String> args;
  final String repro;
}

class _CheckOutcome {
  const _CheckOutcome(
    this.label,
    this.exitCode,
    this.output,
    this.elapsedMs,
    this.repro,
  );

  final String label;
  final int exitCode;
  final String output;
  final int elapsedMs;
  final String repro;
}

const List<String> _nextestVerboseArgs = <String>[
  '--status-level',
  'pass',
  '--show-progress',
  'counter',
];

const List<_CheckTask> _fastParallelTasks = <_CheckTask>[
  _CheckTask('cargo-fmt', 'cargo', <String>[
    'fmt',
    '--all',
    '--check',
  ], repro: 'just fmt'),
  _CheckTask('dart-format', 'dart', <String>[
    'format',
    '--output=none',
    '--set-exit-if-changed',
    'apps/bistre_app/lib',
    'apps/bistre_app/test',
    'apps/bistre_app/hook',
    'tools/bistre_lints',
    'tools/bistre_i18n',
    'tools/bistre_guard',
  ], repro: 'just fmt'),
  _CheckTask('dart-analyze', 'dart', <String>[
    'analyze',
    '--fatal-infos',
    '--fatal-warnings',
    'apps/bistre_app',
    'tools/bistre_lints',
    'tools/bistre_i18n',
    'tools/bistre_guard',
  ], repro: 'just lint-dart'),
];

/// Runs the full local verification suite (`just check-all`) in two phases:
/// 1. Lock-free formatting, guards, i18n, cargo-deny, Dart/Flutter analysis, and tooling tests.
/// 2. Heavy Cargo, daemon smoke, and 4-shard Flutter tests under [SingleRunLock].
Future<int> runFastCheckAll(Directory repoRoot) async {
  final reporter = TerminalReporter.auto();
  final totalClock = Stopwatch()..start();
  stdout.writeln(
    reporter.renderBanner(
      'check-all',
      subtitle:
          'Phase 1 static gates + Phase 2 locked Rust & 4-shard Flutter suites',
    ),
  );

  final phase1Ok = await _runPhase1(
    repoRoot,
    reporter,
    extraTasks: const <_CheckTask>[
      _CheckTask('cargo-deny', 'cargo', <String>[
        'deny',
        '--locked',
        'check',
      ], repro: 'just lint-rust'),
      _CheckTask('test-tools', 'dart', <String>[
        'test',
        'tools/bistre_lints',
        'tools/bistre_i18n',
        'tools/bistre_guard',
      ], repro: 'just test-tools'),
    ],
  );
  if (!phase1Ok) {
    totalClock.stop();
    stderr.writeln(
      reporter.renderVerdict(
        passed: false,
        title: 'check-all failed in phase 1',
        elapsedMs: totalClock.elapsedMilliseconds,
      ),
    );
    return 1;
  }

  final lock = SingleRunLock.tryAcquire(repoRoot);
  if (lock == null) {
    stderr.writeln(
      'ERROR: another heavy verification run holds $verificationDir/$lockFileName; wait for it to finish.',
    );
    return 75;
  }
  try {
    stdout.writeln(reporter.renderSectionHeader('Phase 2 - Rust & Flutter'));
    final clippyCode = await runClippyComplexityGate(
      repoRoot,
      acquireLock: false,
    );
    if (clippyCode != 0) return clippyCode;
    final ffiClippyCode = await runClippyComplexityGate(
      repoRoot,
      packages: const <String>['bistre-ffi'],
      features: const <String>['in-process-engine'],
      acquireLock: false,
    );
    if (ffiClippyCode != 0) return ffiClippyCode;
    final isolationCode = await runFfiIsolationGate(repoRoot);
    if (isolationCode != 0) return isolationCode;

    final nextestCode = await runWrappedStep(
      repoRoot: repoRoot,
      title: 'cargo-nextest',
      executable: 'cargo',
      args: const <String>['nextest', 'run', '--locked', '--workspace'],
      reproCommand: 'just test-rust',
      verboseExtraArgs: _nextestVerboseArgs,
    );
    if (nextestCode != 0) return nextestCode;

    final ffiTestCode = await runWrappedStep(
      repoRoot: repoRoot,
      title: 'cargo-nextest-ffi',
      executable: 'cargo',
      args: const <String>[
        'nextest',
        'run',
        '--locked',
        '-p',
        'bistre-ffi',
        '--features',
        'in-process-engine',
      ],
      reproCommand: 'just test-rust',
      verboseExtraArgs: _nextestVerboseArgs,
    );
    if (ffiTestCode != 0) return ffiTestCode;

    final docCode = await runWrappedStep(
      repoRoot: repoRoot,
      title: 'cargo-doctest',
      executable: 'cargo',
      args: const <String>['test', '--doc', '--locked', '--workspace'],
      reproCommand: 'just test-rust',
    );
    if (docCode != 0) return docCode;

    final smokeCode = await runSmokeCli(repoRoot);
    if (smokeCode != 0) return smokeCode;

    final flutterCode = await runFlutterShardedTests(repoRoot);
    if (flutterCode != 0) return flutterCode;

    final pruned = autoEnforceStorageBudget(repoRoot);
    if (pruned != null) {
      stdout.writeln(
        reporter.renderCheckRow(
          CheckStatus.warn,
          'auto-prune',
          detail:
              '${pruned.removedEntries} stale entries (${formatBytes(pruned.reclaimedBytes)})',
        ),
      );
    }
  } finally {
    lock.release();
  }

  final fingerprints = fingerprintWorkspace(repoRoot);
  writeLedger(repoRoot, fingerprints);
  if (isWorkingTreeClean(repoRoot)) {
    final head = readGitHeadTree(repoRoot);
    if (head != null) {
      writeVerificationReceipt(
        repoRoot,
        treeSha: head.treeSha,
        headSha: head.headSha,
        ffiTested: false,
      );
    }
  }
  totalClock.stop();
  stdout.writeln(
    reporter.renderVerdict(
      passed: true,
      title: 'check-all passed',
      summary: '${fingerprints.length} verified file fingerprints recorded.',
      elapsedMs: totalClock.elapsedMilliseconds,
    ),
  );
  return 0;
}

/// Fast deterministic static/lint/guard/i18n/dead-code gate (`just check-fast`).
Future<int> runFastGate(Directory repoRoot) async {
  final reporter = TerminalReporter.auto();
  final sw = Stopwatch()..start();
  stdout.writeln(
    reporter.renderBanner(
      'check-fast',
      subtitle:
          'Repository guards, dead-code, formatting & Dart/Flutter analysis',
    ),
  );
  final ok = await _runPhase1(repoRoot, reporter);
  sw.stop();
  (ok ? stdout : stderr).writeln(
    reporter.renderVerdict(
      passed: ok,
      title: ok ? 'check-fast passed' : 'check-fast failed',
      elapsedMs: sw.elapsedMilliseconds,
      nextHint: ok
          ? ''
          : 'Fix the reported diagnostics and re-run `just check-fast`.',
    ),
  );
  return ok ? 0 : 1;
}

Future<bool> _runPhase1(
  Directory repoRoot,
  TerminalReporter reporter, {
  List<_CheckTask> extraTasks = const <_CheckTask>[],
}) async {
  final tasks = <_CheckTask>[..._fastParallelTasks, ...extraTasks];
  final outcomesFuture = Future.wait<_CheckOutcome>(
    tasks.map((t) => _runBuffered(repoRoot, t)),
  );
  final nativeGuardFuture = _runNativeGuard(repoRoot);
  final deadSymbols = scanDeadPublicSymbols(repoRoot);
  final (guardResult, guardElapsedMs) = await nativeGuardFuture;
  final outcomes = await outcomesFuture;

  var failed = false;
  if (!guardResult.isValid) {
    failed = true;
    stderr.writeln(
      reporter.renderCheckRow(
        CheckStatus.fail,
        'guard',
        detail: '${guardResult.violations.length} violation(s)',
        elapsedMs: guardElapsedMs,
      ),
    );
    for (final v in guardResult.violations.take(10)) {
      stderr.writeln(
        renderDiagnosticCard(
          violationToCard(v),
          reporter.style,
          repoRoot: repoRoot,
        ),
      );
    }
  } else {
    stdout.writeln(
      reporter.renderCheckRow(
        CheckStatus.pass,
        'guard',
        elapsedMs: guardElapsedMs,
      ),
    );
  }

  if (deadSymbols.isNotEmpty) {
    failed = true;
    stderr.writeln(
      reporter.renderCheckRow(
        CheckStatus.fail,
        'dead-code',
        detail: '${deadSymbols.length} unused symbol(s)',
      ),
    );
    for (final sym in deadSymbols.take(10)) {
      stderr.writeln(
        renderDiagnosticCard(
          DiagnosticCardData(
            rule: sym.kind,
            file: sym.path,
            line: sym.line,
            message: '`${sym.name}` has zero production callers.',
            fixHint: 'Remove the dead item or wire a real production caller.',
            reproCommand: 'just dead-code --strict',
          ),
          reporter.style,
          repoRoot: repoRoot,
        ),
      );
    }
  } else {
    stdout.writeln(reporter.renderCheckRow(CheckStatus.pass, 'dead-code'));
  }

  for (final o in outcomes) {
    if (o.exitCode != 0) {
      failed = true;
      stderr.writeln(
        reporter.renderCheckRow(
          CheckStatus.fail,
          o.label,
          detail: 'exit ${o.exitCode}',
          elapsedMs: o.elapsedMs,
        ),
      );
      final cards = parseToolDiagnostics(o.output, reproCommand: o.repro);
      if (cards.isNotEmpty) {
        for (final card in cards.take(10)) {
          stderr.writeln(
            renderDiagnosticCard(card, reporter.style, repoRoot: repoRoot),
          );
        }
      } else if (o.output.isNotEmpty) {
        stderr.writeln(
          reporter.renderOutputFrame(
            title: '${o.label} (exit ${o.exitCode})',
            body: o.output,
            reproCommand: o.repro,
          ),
        );
      }
    } else {
      stdout.writeln(
        reporter.renderCheckRow(
          CheckStatus.pass,
          o.label,
          detail: extractStepSuccessDetail(o.output),
          elapsedMs: o.elapsedMs,
        ),
      );
    }
  }
  return !failed;
}

Future<(GuardResult, int)> _runNativeGuard(Directory repoRoot) async {
  final sw = Stopwatch()..start();
  final nativeBin = resolveNativeGuardBinary(repoRoot);
  if (nativeBin == null) {
    sw.stop();
    const v = GuardViolation(
      file: 'tools/bistre-lint-ast/Cargo.toml',
      line: 1,
      rule: 'native-guard',
      severity: 'error',
      message:
          'Native bistre-lint-ast binary is missing and could not be built.',
      fixHint: 'Run `cargo build --locked --release -p bistre-lint-ast`.',
    );
    return (
      GuardResult(<String>[v.formatHuman()], violations: <GuardViolation>[v]),
      sw.elapsedMilliseconds,
    );
  }
  final res = await Process.run(nativeBin.path, <String>[
    '--guard',
    '--format',
    'jsonl',
    '--root',
    repoRoot.path,
  ], workingDirectory: repoRoot.path);
  sw.stop();
  if (res.exitCode != 0 && res.exitCode != 1) {
    final v = GuardViolation(
      file: 'tools/bistre-lint-ast',
      line: 1,
      rule: 'native-guard',
      severity: 'error',
      message:
          'Native bistre-lint-ast exited with code ${res.exitCode}: ${(res.stderr as String).trim()}',
      fixHint: 'Run `cargo test --locked -p bistre-lint-ast` to diagnose.',
    );
    return (
      GuardResult(<String>[v.formatHuman()], violations: <GuardViolation>[v]),
      sw.elapsedMilliseconds,
    );
  }
  final violations = <GuardViolation>[];
  final errors = <String>[];
  for (final raw in (res.stdout as String).split('\n')) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) continue;
    final decoded = jsonDecode(trimmed) as Map<String, dynamic>;
    final v = GuardViolation(
      file: decoded['file'] as String? ?? '',
      line: decoded['line'] as int? ?? 0,
      rule: decoded['rule'] as String? ?? 'guard',
      severity: decoded['severity'] as String? ?? 'error',
      message: decoded['message'] as String? ?? '',
      fixHint: decoded['fix_hint'] as String? ?? '',
    );
    violations.add(v);
    errors.add(v.formatHuman());
  }
  return (GuardResult(errors, violations: violations), sw.elapsedMilliseconds);
}

Future<_CheckOutcome> _runBuffered(Directory repoRoot, _CheckTask task) async {
  final sw = Stopwatch()..start();
  final res = await Process.run(
    task.executable,
    task.args,
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  sw.stop();
  final out = '${res.stdout}${res.stderr}'.trim();
  return _CheckOutcome(
    task.label,
    res.exitCode,
    out,
    sw.elapsedMilliseconds,
    task.repro,
  );
}
