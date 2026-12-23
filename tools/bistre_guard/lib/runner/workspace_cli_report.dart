import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../app_memory.dart';
import '../binary_smoke.dart';
import '../guard_violation.dart';
import '../ledger.dart';
import '../perf_runner.dart';
import '../storage_qc.dart';
import 'guard_cli_report.dart' show violationToCard;

/// Renders Clippy gate failures as Ariadne diagnostic cards or raw stderr frames.
int emitClippyReport({
  required Directory repoRoot,
  required String stepLabel,
  required int processExitCode,
  required String rawStderr,
  required List<String> errors,
  required List<String> infos,
  required String countDesc,
  required int elapsedMs,
}) {
  final reporter = TerminalReporter.auto();
  if (processExitCode != 0 && errors.isEmpty) {
    stderr.writeln(
      reporter.renderOutputFrame(
        title: '$stepLabel (exit $processExitCode)',
        body: rawStderr.trim(),
        reproCommand: 'just lint-rust',
      ),
    );
    return processExitCode;
  }
  if (errors.isNotEmpty) {
    for (final err in errors) {
      stderr.writeln(
        renderDiagnosticCard(
          violationToCard(
            GuardViolation.fromLegacyError(err),
            reproCommand: 'just lint-rust',
          ),
          reporter.style,
          repoRoot: repoRoot,
        ),
      );
    }
    stderr.writeln(
      reporter.renderCheckRow(
        CheckStatus.fail,
        stepLabel,
        detail: '${errors.length} violation(s)',
        elapsedMs: elapsedMs,
      ),
    );
    return 1;
  }
  for (final info in infos) {
    stdout.writeln(reporter.style.paint('  $info', BistrePalette.muted));
  }
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      stepLabel,
      detail: '$countDesc, 0 warnings',
      elapsedMs: elapsedMs,
    ),
  );
  return 0;
}

/// Renders the `ffi-isolation` check result with Bistre Terminal UI framing.
int emitFfiIsolationReport({
  required int processExitCode,
  required String rawStderr,
  required List<String> leakedDeps,
  required int elapsedMs,
}) {
  final reporter = TerminalReporter.auto();
  if (processExitCode != 0) {
    stderr.writeln(
      reporter.renderOutputFrame(
        title: 'ffi-isolation (exit $processExitCode)',
        body: rawStderr.trim(),
        reproCommand: 'just lint-rust',
      ),
    );
    return processExitCode;
  }
  if (leakedDeps.isNotEmpty) {
    stderr.writeln(
      reporter.renderOutputFrame(
        title: 'ffi-isolation',
        body:
            'Forbidden dependency leaked into desktop IPC-only bistre-ffi:\n'
            '${leakedDeps.take(10).join('\n')}',
        reproCommand: 'just lint-rust',
      ),
    );
    return 1;
  }
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'ffi-isolation',
      detail: 'bistre-ffi desktop default features are IPC-only',
      elapsedMs: elapsedMs,
    ),
  );
  return 0;
}

/// Formatted CLI handler for `bistre_guard disk`.
void runDiskCli(Directory repoRoot) {
  final reporter = TerminalReporter.auto();
  final usage = measureStorage(repoRoot);
  stdout
    ..writeln(
      reporter.renderBanner(
        'workspace disk',
        subtitle: 'Spec 11 build-cache budgets',
      ),
    )
    ..writeln();
  _writeStorageRows(reporter, usage);
}

/// Formatted CLI handler for `bistre_guard prune`.
void runPruneCli(Directory repoRoot) {
  final reporter = TerminalReporter.auto();
  final sw = Stopwatch()..start();
  final report = pruneWorkspace(repoRoot);
  final after = measureStorage(repoRoot);
  sw.stop();
  stdout
    ..writeln(
      reporter.renderBanner(
        'workspace prune',
        meta: 'reclaimed ${formatBytes(report.reclaimedBytes)}',
      ),
    )
    ..writeln()
    ..writeln(
      reporter.renderCheckRow(
        CheckStatus.pass,
        'pruned caches',
        detail:
            '${report.removedEntries} stale entr${report.removedEntries == 1 ? 'y' : 'ies'} '
            '(${formatBytes(report.reclaimedBytes)})',
        elapsedMs: sw.elapsedMilliseconds,
      ),
    );
  _writeStorageRows(reporter, after);
}

void _writeStorageRows(TerminalReporter reporter, List<BucketUsage> usage) {
  for (final u in usage) {
    final ratio = u.budget.maxBytes > 0 ? u.bytes / u.budget.maxBytes : 0.0;
    final bar = reporter.renderBar(ratio, overBudget: u.overBudget);
    final label = u.budget.label.padRight(24);
    final sizeText =
        '${formatBytes(u.bytes).padLeft(10)} / ${formatBytes(u.budget.maxBytes)}';
    final status = u.overBudget ? CheckStatus.warn : CheckStatus.pass;
    stdout.writeln(
      reporter.renderCheckRow(status, label, detail: '$bar  $sizeText'),
    );
  }
}

/// Formatted CLI handler for `bistre_guard status`.
void runStatusCli(Directory repoRoot) {
  final reporter = TerminalReporter.auto();
  final over = measureStorage(repoRoot).where((u) => u.overBudget).toList();
  final pending = unverifiedPaths(
    fingerprintWorkspace(repoRoot),
    readLedger(repoRoot),
  );
  stdout.writeln(
    reporter.renderBanner(
      'workspace status',
      meta: pending.isEmpty ? 'clean' : '${pending.length} pending',
    ),
  );
  for (final u in over) {
    stdout.writeln(
      reporter.renderCheckRow(
        CheckStatus.warn,
        u.budget.label,
        detail:
            '${formatBytes(u.bytes)} > ${formatBytes(u.budget.maxBytes)} (run `just prune`)',
      ),
    );
  }
  if (pending.isEmpty) {
    stdout.writeln(
      reporter.renderCheckRow(
        CheckStatus.pass,
        'verification ledger',
        detail: 'All workspace files verified by the last green run',
      ),
    );
    return;
  }
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.warn,
      'unverified files',
      detail: '${pending.length} changed since last green run',
    ),
  );
  for (final p in pending.take(20)) {
    stdout.writeln(
      '    ${reporter.style.paint(reporter.glyphs.pointer, BistrePalette.muted)} '
      '${reporter.style.paint(p, BistrePalette.text)}',
    );
  }
  if (pending.length > 20) {
    stdout.writeln(
      '    ${reporter.style.paint('... ${pending.length - 20} more', BistrePalette.muted)}',
    );
  }
  final nextRecipes = recipesFor(stacksFor(pending)).join(' ');
  stdout.writeln(
    '  ${reporter.style.paint('next:', BistrePalette.accentSoft, bold: true)} '
    '${reporter.style.paint('just $nextRecipes', BistrePalette.text)}',
  );
}

/// Formatted CLI handler for `bistre_guard smoke`.
Future<int> runSmokeCli(Directory repoRoot) async {
  final reporter = TerminalReporter.auto();
  final sw = Stopwatch()..start();
  final failures = await runBinarySmoke(repoRoot);
  sw.stop();
  if (failures.isNotEmpty) {
    for (final f in failures) {
      stderr.writeln(
        renderDiagnosticCard(
          DiagnosticCardData(
            rule: 'daemon-smoke',
            file: 'crates/bistre-daemon/src/main.rs',
            line: 1,
            message: f.message,
            fixHint: 'Verify `bistre-daemon --health-check` emits valid JSON with `wal_mode_active: true` and `diag.ok`.',
            reproCommand: 'just test-rust',
          ),
          reporter.style,
          repoRoot: repoRoot,
        ),
      );
    }
    return 1;
  }
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'daemon-smoke',
      detail: 'bistre-daemon --health-check (WAL active, diag.ok)',
      elapsedMs: sw.elapsedMilliseconds,
    ),
  );
  return 0;
}

/// Formatted CLI handler for `bistre_guard perf [flags]`.
Future<int> runPerfCli(Directory repoRoot, List<String> args) async {
  final reporter = TerminalReporter.auto(
    forceVerbose: args.contains('--verbose') ? true : null,
  );
  final sw = Stopwatch()..start();
  final pkgIdx = args.indexOf('--package');
  final androidPkg = pkgIdx != -1 && pkgIdx + 1 < args.length
      ? args[pkgIdx + 1]
      : androidApplicationId;
  final strict = args.contains('--strict');
  final rssHardFail = !args.contains('--rss-report-only');
  final androidHardFail = !args.contains('--android-report-only');
  final compareSkia = args.contains('--compare-skia');
  final skipLiveStreamProbe = args.contains('--skip-stream-probe');

  final metrics = <PerfMetric>[];
  final notes = <String>[];
  Future<void> section(Future<List<PerfMetric>> Function() run) async {
    try {
      metrics.addAll(await run());
    } on StateError catch (e) {
      notes.add(e.message);
    }
  }

  if (!args.contains('--skip-streaming')) {
    await section(() => runStreamingProbe(repoRoot));
  }
  if (args.contains('--app-memory')) {
    await section(
      () => runAppOwnedMemory(
        repoRoot,
        includeLiveStreamProbe: !skipLiveStreamProbe,
      ),
    );
  }
  if (!args.contains('--skip-desktop')) {
    await section(
      () => runDesktopColdStart(
        repoRoot,
        rssHardFail: rssHardFail,
        compareSkia: compareSkia,
      ),
    );
  }
  if (args.contains('--android')) {
    await section(
      () => runAndroidProbe(packageName: androidPkg, hardFail: androidHardFail),
    );
  }
  sw.stop();

  stdout.writeln(
    reporter.renderBanner(
      'performance harness',
      subtitle: 'Spec 11 streaming, cold-start & RSS budgets',
    ),
  );
  for (final m in metrics) {
    final status = m.failed
        ? CheckStatus.fail
        : m.overBudget
        ? CheckStatus.warn
        : CheckStatus.pass;
    final budgetDesc = m.budget == null ? '' : ' / budget ${m.budget}${m.unit}';
    final bar = m.budget != null && m.budget! > 0
        ? '${reporter.renderBar(m.value / m.budget!, width: 12, overBudget: m.overBudget || m.failed)}  '
        : '';
    stdout.writeln(
      reporter.renderCheckRow(
        status,
        m.taggedName,
        detail: '$bar${m.value}${m.unit}$budgetDesc',
      ),
    );
  }
  for (final note in notes) {
    stdout.writeln(
      reporter.renderCheckRow(CheckStatus.skip, 'skipped', detail: note),
    );
  }
  final failed = (strict && notes.isNotEmpty) || metrics.any((m) => m.failed);
  stdout.writeln(
    reporter.renderVerdict(
      passed: !failed,
      title: failed
          ? 'performance budget exceeded'
          : 'performance probes within hard budgets',
      elapsedMs: sw.elapsedMilliseconds,
    ),
  );
  return failed ? 1 : 0;
}
