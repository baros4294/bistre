import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../ledger.dart';
import '../storage_qc.dart';
import 'guard_cli_report.dart';

final RegExp _dartAnalyzeLineRe = RegExp(
  r'^\s*(info|warning|error)\s*(?:\u2022|-)\s*(.+?)\s*(?:\u2022|-)\s*([^\s:]+(?::[^\s:]+)?):(\d+):(\d+)\s*(?:\u2022|-)\s*([a-z0-9_]+)\s*$',
);
final RegExp _rustErrorHeadRe = RegExp(
  r'^(error|warning)(?:\[([A-Z0-9_]+)\])?:\s+(.+)$',
);
final RegExp _rustSpanLocRe = RegExp(r'^\s*-->\s+([^:]+):(\d+):(\d+)\s*$');

/// Parses recognizable `dart analyze`, `flutter analyze`, and `rustc` diagnostics
/// from raw command output into structured [DiagnosticCardData] cards.
List<DiagnosticCardData> parseToolDiagnostics(
  String rawOutput, {
  String reproCommand = '',
  String pathPrefix = '',
}) {
  final out = <DiagnosticCardData>[];
  final lines = rawOutput.split('\n');
  String? pendingRustSeverity;
  String? pendingRustRule;
  String? pendingRustMsg;

  for (final rawLine in lines) {
    final trimmed = rawLine.trimRight();
    final dm = _dartAnalyzeLineRe.firstMatch(trimmed);
    if (dm != null) {
      final rawPath = dm.group(3)!.replaceAll('\\', '/');
      final file = pathPrefix.isNotEmpty && !rawPath.startsWith(pathPrefix)
          ? '$pathPrefix$rawPath'
          : rawPath;
      out.add(
        DiagnosticCardData(
          rule: dm.group(6)!,
          severity: dm.group(1)!,
          file: file,
          line: int.tryParse(dm.group(4)!) ?? 0,
          column: int.tryParse(dm.group(5)!) ?? 0,
          message: dm.group(2)!.trim(),
          reproCommand: reproCommand,
        ),
      );
      continue;
    }

    final rh = _rustErrorHeadRe.firstMatch(trimmed);
    if (rh != null) {
      pendingRustSeverity = rh.group(1);
      pendingRustRule = rh.group(2) ?? rh.group(1);
      pendingRustMsg = rh.group(3)!.trim();
      continue;
    }
    if (pendingRustMsg != null) {
      final loc = _rustSpanLocRe.firstMatch(trimmed);
      if (loc != null) {
        out.add(
          DiagnosticCardData(
            rule: pendingRustRule ?? 'rustc',
            severity: pendingRustSeverity ?? 'error',
            file: loc.group(1)!.trim().replaceAll('\\', '/'),
            line: int.tryParse(loc.group(2)!) ?? 0,
            column: int.tryParse(loc.group(3)!) ?? 0,
            message: pendingRustMsg,
            reproCommand: reproCommand,
          ),
        );
        pendingRustMsg = null;
      }
    }
  }
  return out;
}

/// Extracts a concise single-line summary detail from passing tool stdout.
String extractStepSuccessDetail(String rawOutput) {
  final lines = rawOutput.split('\n');
  var hasDenyOk = false;
  var docPassed = 0;
  for (final raw in lines.reversed) {
    final line = TerminalStyle.stripAnsi(raw).trim();
    if (line.isEmpty) continue;
    if (line.contains('No issues found')) return 'No issues found';
    if (line.contains('All tests passed')) return 'All tests passed';
    final nextestMatch = RegExp(
      r'Summary\s+\[[^\]]+\]\s+\d+\s+tests?\s+run:\s+(.+)$',
    ).firstMatch(line);
    if (nextestMatch != null) return nextestMatch.group(1)!.trim();
    final docMatch = RegExp(r'^test result:\s+ok\.\s+(\d+)\s+passed;')
        .firstMatch(line);
    if (docMatch != null) {
      docPassed += int.tryParse(docMatch.group(1)!) ?? 0;
      continue;
    }
    if (RegExp(r'^\d+\s+passed').hasMatch(line)) return line;
    if (line.contains('advisories ok') ||
        line.contains('bans ok') ||
        line.contains('licenses ok') ||
        line.contains('sources ok')) {
      hasDenyOk = true;
    }
  }
  if (hasDenyOk) return 'advisories, bans, licenses & sources clean';
  if (docPassed > 0) return '$docPassed doc tests passed';
  if (rawOutput.contains('Doc-tests ')) return 'doc tests passed';
  return '';
}

/// Runs an external command with quiet-on-green Bistre formatting, live TTY spinner,
/// structured Ariadne diagnostics on failure, and `BISTRE_VERBOSE=1` streaming escape hatch.
Future<int> runWrappedStep({
  required Directory repoRoot,
  required String title,
  required String executable,
  required List<String> args,
  String? workingDirectory,
  Map<String, String>? environment,
  String reproCommand = '',
  List<String> verboseExtraArgs = const <String>[],
  bool acquireLock = false,
  bool autoPrune = true,
  bool githubAnnotations = false,
  String? summaryFile,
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
    final sw = Stopwatch()..start();
    final workDir = workingDirectory ?? repoRoot.path;

    if (reporter.caps.verbose) {
      final fullArgs = <String>[...args, ...verboseExtraArgs];
      final proc = await Process.start(
        executable,
        fullArgs,
        workingDirectory: workDir,
        environment: environment,
        mode: ProcessStartMode.inheritStdio,
        runInShell: Platform.isWindows,
      );
      final code = await proc.exitCode;
      sw.stop();
      final status = code == 0 ? CheckStatus.pass : CheckStatus.fail;
      stdout.writeln(
        reporter.renderCheckRow(
          status,
          title,
          detail: code == 0 ? 'verbose' : 'exit $code',
          elapsedMs: sw.elapsedMilliseconds,
        ),
      );
      _maybeWriteStepSummary(
        summaryFile: summaryFile,
        reporter: reporter,
        title: title,
        passed: code == 0,
        detail: code == 0 ? 'passed (verbose)' : 'exit $code',
        elapsedMs: sw.elapsedMilliseconds,
        reproCommand: reproCommand,
      );
      _maybeAutoPrune(repoRoot, acquireLock: acquireLock, autoPrune: autoPrune);
      return code;
    }

    final proc = await Process.start(
      executable,
      args,
      workingDirectory: workDir,
      environment: environment,
      runInShell: Platform.isWindows,
    );
    final outFuture = proc.stdout.transform(utf8.decoder).join();
    final errFuture = proc.stderr.transform(utf8.decoder).join();

    Timer? spinnerTimer;
    var frameIdx = 0;
    if (showSpinner && reporter.caps.isTty) {
      spinnerTimer = Timer.periodic(const Duration(milliseconds: 120), (_) {
        final frame = reporter
            .glyphs
            .spinner[frameIdx++ % reporter.glyphs.spinner.length];
        final dur = TerminalStyle.formatDuration(sw.elapsedMilliseconds);
        stderr.write(
          '\r${reporter.style.paint(frame, BistrePalette.accent)}  '
          '${reporter.style.paint(title, BistrePalette.text)}  '
          '${reporter.style.paint(dur, BistrePalette.muted)}   ',
        );
      });
    }

    final int code;
    final String outText;
    final String errText;
    try {
      final streams = await Future.wait<String>(<Future<String>>[
        outFuture,
        errFuture,
      ]);
      outText = streams[0];
      errText = streams[1];
      code = await proc.exitCode;
    } finally {
      spinnerTimer?.cancel();
      if (showSpinner && reporter.caps.isTty) {
        stderr.write('\r\x1b[2K');
      }
    }
    sw.stop();

    final combined = '$outText\n$errText'.trim();
    if (code == 0) {
      final detail = extractStepSuccessDetail(combined);
      stdout.writeln(
        reporter.renderCheckRow(
          CheckStatus.pass,
          title,
          detail: detail,
          elapsedMs: sw.elapsedMilliseconds,
        ),
      );
      _maybeWriteStepSummary(
        summaryFile: summaryFile,
        reporter: reporter,
        title: title,
        passed: true,
        detail: detail,
        elapsedMs: sw.elapsedMilliseconds,
        reproCommand: reproCommand,
      );
      _maybeAutoPrune(repoRoot, acquireLock: acquireLock, autoPrune: autoPrune);
      return 0;
    }

    final pathPrefix = _relativeDirPrefix(repoRoot, workDir);
    final cards = parseToolDiagnostics(
      combined,
      reproCommand: reproCommand,
      pathPrefix: pathPrefix,
    );
    if (githubAnnotations) {
      for (final card in cards) {
        stdout.writeln(formatGithubAnnotation(card));
      }
    }
    stderr.writeln(
      reporter.renderCheckRow(
        CheckStatus.fail,
        title,
        detail: 'exit $code',
        elapsedMs: sw.elapsedMilliseconds,
      ),
    );
    if (cards.isNotEmpty) {
      const cap = BistreLayoutTokens.defaultMaxViolations;
      for (final card in cards.take(cap)) {
        stderr.writeln(
          renderDiagnosticCard(card, reporter.style, repoRoot: repoRoot),
        );
      }
      if (cards.length > cap) {
        stderr.writeln(
          reporter.style.paint(
            '... ${cards.length - cap} more diagnostic(s); set BISTRE_VERBOSE=1 to view all.',
            BistrePalette.muted,
          ),
        );
      }
    } else if (combined.isNotEmpty) {
      stderr.writeln(
        reporter.renderOutputFrame(
          title: '$title (exit $code)',
          body: combined,
          reproCommand: reproCommand,
        ),
      );
    }
    _maybeWriteStepSummary(
      summaryFile: summaryFile,
      reporter: reporter,
      title: title,
      passed: false,
      detail: 'exit $code',
      elapsedMs: sw.elapsedMilliseconds,
      violations: cards,
      reproCommand: reproCommand,
    );
    return code;
  } finally {
    lock?.release();
  }
}

/// CLI entrypoint for `bistre_guard step [--locked] [--no-prune] --title <label> ... (--|--cmd) <exe> [args...]`.
Future<int> runStepCli(Directory repoRoot, List<String> args) async {
  var acquireLock = false;
  var autoPrune = true;
  var title = '';
  var repro = '';
  var cwdRel = '';
  var githubAnnotations = false;
  String? summaryFile;
  bool? forceVerbose;
  final verboseExtras = <String>[];

  final dashSep = args.indexOf('--');
  final cmdSep = args.indexOf('--cmd');
  final sepIdx = dashSep != -1 ? dashSep : cmdSep;
  final optArgs = sepIdx == -1
      ? args.skip(1).toList()
      : args.sublist(1, sepIdx);
  final cmdArgs = sepIdx == -1 ? const <String>[] : args.sublist(sepIdx + 1);

  for (var i = 0; i < optArgs.length; i++) {
    final a = optArgs[i];
    if (a == '--locked') {
      acquireLock = true;
    } else if (a == '--no-prune') {
      autoPrune = false;
    } else if (a == '--github-annotations') {
      githubAnnotations = true;
    } else if (a == '--verbose') {
      forceVerbose = true;
    } else if (a == '--title' && i + 1 < optArgs.length) {
      title = optArgs[++i];
    } else if (a == '--repro' && i + 1 < optArgs.length) {
      repro = optArgs[++i];
    } else if (a == '--repro-recipe' && i + 1 < optArgs.length) {
      repro = 'just ${optArgs[++i]}';
    } else if (a == '--cwd' && i + 1 < optArgs.length) {
      cwdRel = optArgs[++i];
    } else if (a == '--summary-file' && i + 1 < optArgs.length) {
      summaryFile = optArgs[++i];
    } else if (a == '--verbose-arg' && i + 1 < optArgs.length) {
      verboseExtras.add(optArgs[++i]);
    } else if (a == '--verbose-args' && i + 1 < optArgs.length) {
      verboseExtras.addAll(
        optArgs[++i].split(',').where((part) => part.isNotEmpty),
      );
    }
  }

  if (cmdArgs.isEmpty) {
    stderr.writeln(
      'Usage: bistre_guard step [--locked] [--no-prune] --title <label> [--repro <cmd>] [--verbose-args <a,b>] -- <exe> [args...]',
    );
    return 64;
  }

  final executable = cmdArgs.first;
  final execArgs = cmdArgs.sublist(1);
  final resolvedTitle = title.isEmpty ? executable : title;
  final resolvedRepro = repro.isNotEmpty
      ? repro
      : '$executable ${execArgs.join(' ')}'.trim();
  final workDir = cwdRel.isEmpty
      ? repoRoot.path
      : Directory(cwdRel).isAbsolute
      ? cwdRel
      : '${repoRoot.path}/$cwdRel';

  return runWrappedStep(
    repoRoot: repoRoot,
    title: resolvedTitle,
    executable: executable,
    args: execArgs,
    workingDirectory: workDir,
    reproCommand: resolvedRepro,
    verboseExtraArgs: verboseExtras,
    acquireLock: acquireLock,
    autoPrune: autoPrune,
    githubAnnotations: githubAnnotations,
    summaryFile: summaryFile,
    forceVerbose: forceVerbose,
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

void _maybeWriteStepSummary({
  required String? summaryFile,
  required TerminalReporter reporter,
  required String title,
  required bool passed,
  required String detail,
  required int elapsedMs,
  List<DiagnosticCardData> violations = const <DiagnosticCardData>[],
  String reproCommand = '',
}) {
  if (summaryFile == null || summaryFile.isEmpty) return;
  writeMarkdownSummaryFile(
    summaryFile,
    reporter.renderSummaryMarkdown(
      title: title,
      passed: passed,
      rows: <CheckRowItem>[
        CheckRowItem(
          status: passed ? CheckStatus.pass : CheckStatus.fail,
          label: title,
          detail: detail,
          elapsedMs: elapsedMs,
        ),
      ],
      violations: violations,
      reproCommand: reproCommand,
    ),
  );
}

String _relativeDirPrefix(Directory repoRoot, String workDir) {
  final root = repoRoot.absolute.path.replaceAll('\\', '/');
  final work = Directory(workDir).absolute.path.replaceAll('\\', '/');
  if (work == root || !work.startsWith('$root/')) return '';
  final sub = work.substring(root.length + 1);
  return sub.endsWith('/') ? sub : '$sub/';
}

/// Builds `cargo nextest run` arguments for Phase 2 Rust checks.
///
/// Heavy integration test targets in `bistre-core` and `bistre-storage` are
/// gated behind the `heavy-tests` Cargo feature so fast runs (`just check-all` /
/// `pre-push`) never compile or link them, while `just check-full` enables them.
List<String> buildRustNextestArgs({
  required bool full,
  required List<String>? rustPackages,
}) {
  final scoped = rustPackages != null && rustPackages.isNotEmpty;
  final heavyFeatures = <String>[
    if (full && (!scoped || rustPackages.contains('bistre-core')))
      'bistre-core/heavy-tests',
    if (full && (!scoped || rustPackages.contains('bistre-storage')))
      'bistre-storage/heavy-tests',
  ];
  return <String>[
    'nextest',
    'run',
    '--locked',
    if (!full) ...<String>['--profile', 'fast'],
    if (heavyFeatures.isNotEmpty) ...<String>[
      '--features',
      heavyFeatures.join(','),
    ],
    if (scoped)
      for (final pkg in rustPackages) ...<String>['-p', pkg]
    else
      '--workspace',
  ];
}
