import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../gates/test_quality_gates.dart';
import '../ledger.dart';
import '../storage_qc.dart';
import 'flutter_test_parser.dart';
import 'guard_cli_report.dart';

export 'flutter_test_parser.dart';

/// Runs Flutter tests across parallel shards, enforcing the `<= 10.0s` logical suite budget.
Future<int> runFlutterShardedTests(
  Directory repoRoot, {
  bool acquireLock = false,
  bool autoPrune = true,
  String? excludeTags,
  String? includeTags,
  int concurrency = 4,
  String shardsDir = 'test/shards',
  String? jsonReportPath,
  String? summaryFile,
  bool githubAnnotations = false,
  bool strictRuntimes = false,
  bool? forceVerbose,
  bool showSpinner = true,
}) async {
  SingleRunLock? lock;
  if (acquireLock) {
    lock = SingleRunLock.tryAcquire(repoRoot);
    if (lock == null) {
      stderr.writeln(
        'ERROR: another heavy verification run holds $verificationDir/$lockFileName; wait for it to finish.',
      );
      return 75;
    }
  }
  try {
    final reporter = TerminalReporter.auto(forceVerbose: forceVerbose);
    final appDir = '${repoRoot.path}/apps/bistre_app';
    final sw = Stopwatch()..start();

    final baseArgs = <String>[
      'test',
      '-j',
      '$concurrency',
      if (excludeTags != null && excludeTags.isNotEmpty) ...<String>[
        '--exclude-tags',
        excludeTags,
      ],
      if (includeTags != null && includeTags.isNotEmpty) ...<String>[
        '--tags',
        includeTags,
      ],
    ];

    final excludeFfi =
        excludeTags != null &&
        excludeTags.split(',').map((t) => t.trim()).contains('ffi');
    final childEnv = excludeFfi
        ? <String, String>{...Platform.environment, 'BISTRE_EXCLUDE_FFI': '1'}
        : null;

    if (reporter.caps.verbose && jsonReportPath == null) {
      final proc = await Process.start(
        'flutter',
        <String>[...baseArgs, shardsDir],
        workingDirectory: appDir,
        environment: childEnv,
        mode: ProcessStartMode.inheritStdio,
        runInShell: Platform.isWindows,
      );
      final code = await proc.exitCode;
      sw.stop();
      stdout.writeln(
        reporter.renderVerdict(
          passed: code == 0,
          title: code == 0
              ? 'flutter test shards passed'
              : 'flutter test shards failed (exit $code)',
          elapsedMs: sw.elapsedMilliseconds,
        ),
      );
      _maybeAutoPrune(repoRoot, acquireLock: acquireLock, autoPrune: autoPrune);
      return code;
    }

    final proc = await Process.start(
      'flutter',
      <String>[...baseArgs, '--reporter', 'json', shardsDir],
      workingDirectory: appDir,
      environment: childEnv,
      runInShell: Platform.isWindows,
    );
    final parser = FlutterJsonStreamParser();
    final rawJsonBuf = StringBuffer();
    final nonJsonBuf = StringBuffer();

    final outDone = proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) {
          if (parser.addLine(line)) {
            rawJsonBuf.writeln(line);
          } else if (line.trim().isNotEmpty) {
            nonJsonBuf.writeln(line);
          }
        });
    final errFuture = proc.stderr.transform(utf8.decoder).join();

    Timer? ticker;
    var frameIdx = 0;
    if (showSpinner && reporter.caps.isTty) {
      ticker = Timer.periodic(const Duration(milliseconds: 120), (_) {
        final sp = reporter
            .glyphs
            .spinner[frameIdx++ % reporter.glyphs.spinner.length];
        final dur = TerminalStyle.formatDuration(sw.elapsedMilliseconds);
        final failStr = parser.failedCount > 0
            ? '  ${reporter.style.paint('${parser.failedCount} failed', BistrePalette.error)}'
            : '';
        stderr.write(
          '\r${reporter.style.paint(sp, BistrePalette.accent)}  '
          '${reporter.style.paint('flutter-tests', BistrePalette.text)}  '
          '${reporter.style.paint('${parser.passedCount} passed', BistrePalette.success)}'
          '$failStr  '
          '${reporter.style.paint('${parser.shardCount} shards  $dur', BistrePalette.muted)}   ',
        );
      });
    }

    final int exitVal;
    final String stderrText;
    try {
      await outDone;
      stderrText = await errFuture;
      exitVal = await proc.exitCode;
    } finally {
      ticker?.cancel();
      if (showSpinner && reporter.caps.isTty) {
        stderr.write('\r\x1b[2K');
      }
    }
    sw.stop();

    final rawNdjson = rawJsonBuf.toString();
    if (jsonReportPath != null && jsonReportPath.isNotEmpty) {
      File(jsonReportPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(rawNdjson);
    }

    final summary = parser.finish();
    final runtimeReport = rawNdjson.trim().isEmpty
        ? const FlutterTestRuntimeReport(
            suiteDurationsMs: <String, int>{},
            violations: <String>[],
          )
        : checkFlutterTestSuiteRuntimes(rawNdjson);
    final runtimeViolations = exitVal == 0 && strictRuntimes
        ? runtimeReport.violations
        : const <String>[];
    final runtimeWarnings = exitVal == 0 && !strictRuntimes
        ? runtimeReport.violations
        : const <String>[];

    if (githubAnnotations) {
      for (final f in summary.failures) {
        stdout.writeln(formatGithubAnnotation(flutterFailureToCard(f)));
      }
    }

    if (exitVal != 0 && summary.failures.isEmpty) {
      final rawErr = '$nonJsonBuf\n$stderrText'.trim();
      stderr.writeln(
        reporter.renderOutputFrame(
          title: 'flutter-tests (exit $exitVal)',
          body: rawErr.isEmpty
              ? 'flutter test exited with code $exitVal'
              : rawErr,
          reproCommand: 'just test-flutter',
        ),
      );
      return exitVal;
    }

    final rendered = renderFlutterTestReport(
      summary,
      reporter,
      repoRoot: repoRoot,
      elapsedMs: sw.elapsedMilliseconds,
      runtimeViolations: runtimeViolations,
      runtimeWarnings: runtimeWarnings,
    );
    final overallOk = exitVal == 0 && runtimeViolations.isEmpty;
    (overallOk ? stdout : stderr).writeln(rendered);

    if (summaryFile != null && summaryFile.isNotEmpty) {
      final outliers = <(String, int)>[
        for (final e in summary.suiteDurationsMs.entries) (e.key, e.value),
      ];
      writeMarkdownSummaryFile(
        summaryFile,
        reporter.renderSummaryMarkdown(
          title: 'Flutter test shards',
          passed: overallOk,
          rows: <CheckRowItem>[
            CheckRowItem(
              status: overallOk ? CheckStatus.pass : CheckStatus.fail,
              label: 'flutter-tests',
              detail:
                  '${summary.passedCount} passed, ${summary.failedCount} failed '
                  '(${summary.logicalSuiteCount} suites / ${summary.shardCount} shards)',
              elapsedMs: sw.elapsedMilliseconds,
            ),
          ],
          violations: <DiagnosticCardData>[
            for (final f in summary.failures) flutterFailureToCard(f),
          ],
          slowOutliers: outliers,
          reproCommand: 'just test-flutter',
        ),
      );
    }

    if (overallOk) {
      _maybeAutoPrune(repoRoot, acquireLock: acquireLock, autoPrune: autoPrune);
      return 0;
    }
    return exitVal != 0 ? exitVal : 1;
  } finally {
    lock?.release();
  }
}

/// CLI entrypoint for `bistre_guard run-flutter-tests [flags]`.
Future<int> runFlutterTestsCli(Directory repoRoot, List<String> args) {
  final concStr = cliFlagValue(args, '--concurrency');
  final concurrency = int.tryParse(concStr ?? '') ?? 4;
  return runFlutterShardedTests(
    repoRoot,
    acquireLock: args.contains('--locked'),
    autoPrune: !args.contains('--no-prune'),
    excludeTags: cliFlagValue(args, '--exclude-tags'),
    includeTags: cliFlagValue(args, '--tags'),
    concurrency: concurrency > 0 ? concurrency : 4,
    shardsDir: cliFlagValue(args, '--shards-dir') ?? 'test/shards',
    jsonReportPath: cliFlagValue(args, '--json-report'),
    summaryFile: cliFlagValue(args, '--summary-file'),
    githubAnnotations: args.contains('--github-annotations'),
    strictRuntimes: args.contains('--strict-runtimes'),
    forceVerbose: args.contains('--verbose') ? true : null,
  );
}

void _maybeAutoPrune(
  Directory repoRoot, {
  required bool acquireLock,
  required bool autoPrune,
}) {
  if (!acquireLock || !autoPrune) return;
  final report = autoEnforceStorageBudget(repoRoot);
  if (report != null) {
    stdout.writeln(
      'Storage budget exceeded: auto-pruned ${report.removedEntries} entries (${formatBytes(report.reclaimedBytes)}).',
    );
  }
}
