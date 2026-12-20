import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../bistre_guard.dart';
import '../dead_code_audit.dart';
import '../guard_violation.dart';
import '../policy_lock.dart';
import '../sloc_report.dart';

/// Shared output and formatting flags parsed across `bistre_guard` CLI commands.
class CliOutputOptions {
  const CliOutputOptions({
    required this.jsonl,
    required this.json,
    required this.githubAnnotations,
    required this.summaryFile,
    required this.verbose,
  });

  final bool jsonl;
  final bool json;
  final bool githubAnnotations;
  final String? summaryFile;
  final bool verbose;

  factory CliOutputOptions.parse(List<String> args) {
    final fmtIdx = args.indexOf('--format');
    final jsonl =
        (fmtIdx != -1 &&
            fmtIdx + 1 < args.length &&
            args[fmtIdx + 1] == 'jsonl') ||
        args.contains('--format=jsonl');
    return CliOutputOptions(
      jsonl: jsonl,
      json: args.contains('--json'),
      githubAnnotations: args.contains('--github-annotations'),
      summaryFile: cliFlagValue(args, '--summary-file'),
      verbose: args.contains('--verbose'),
    );
  }

  TerminalReporter createReporter() =>
      TerminalReporter.auto(forceVerbose: verbose ? true : null);
}

/// Extracts `--flag <value>` or `--flag=<value>` from [args].
String? cliFlagValue(List<String> args, String flag) {
  final idx = args.indexOf(flag);
  if (idx != -1 && idx + 1 < args.length) return args[idx + 1];
  final prefix = '$flag=';
  for (final arg in args) {
    if (arg.startsWith(prefix)) return arg.substring(prefix.length);
  }
  return null;
}

/// Converts a [GuardViolation] into a [DiagnosticCardData] for Ariadne rendering.
DiagnosticCardData violationToCard(
  GuardViolation v, {
  String reproCommand = 'just guard',
}) => DiagnosticCardData(
  rule: v.rule,
  severity: v.severity,
  file: v.file,
  line: v.line,
  message: v.message,
  fixHint: v.fixHint,
  reproCommand: reproCommand,
);

/// Writes a Markdown summary file when [summaryPath] is non-empty.
void writeMarkdownSummaryFile(String? summaryPath, String markdown) {
  if (summaryPath == null || summaryPath.isEmpty) return;
  File(summaryPath)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(markdown);
}

/// Emits failure cards (plus optional JSONL, JSON, GitHub annotations, and Markdown summary).
void emitViolationReport({
  required Directory repoRoot,
  required String title,
  required String subtitle,
  required List<GuardViolation> violations,
  required CliOutputOptions options,
  required int elapsedMs,
  String reproCommand = 'just guard',
  String nextHint = 'Fix the reported violations and re-run `just guard`.',
}) {
  final cards = <DiagnosticCardData>[
    for (final v in violations) violationToCard(v, reproCommand: reproCommand),
  ];
  final reporter = options.createReporter();

  if (options.summaryFile != null) {
    writeMarkdownSummaryFile(
      options.summaryFile,
      reporter.renderSummaryMarkdown(
        title: title,
        passed: false,
        rows: <CheckRowItem>[
          CheckRowItem(
            status: CheckStatus.fail,
            label: title,
            detail: '${violations.length} violation(s)',
            elapsedMs: elapsedMs,
          ),
        ],
        violations: cards,
        reproCommand: reproCommand,
      ),
    );
  }
  if (options.githubAnnotations) {
    for (final card in cards) {
      stdout.writeln(formatGithubAnnotation(card));
    }
  }
  if (options.jsonl) {
    for (final v in violations) {
      stdout.writeln(v.toJsonLine());
    }
    return;
  }
  if (options.json) {
    stdout.writeln(
      jsonEncode(<String, Object?>{
        'passed': false,
        'elapsed_ms': elapsedMs,
        'violations': <Map<String, Object?>>[
          for (final v in violations) v.toJson(),
        ],
      }),
    );
    return;
  }

  stderr.writeln(
    reporter.renderBanner(
      title,
      subtitle: subtitle,
      meta: '${violations.length} violation(s)',
    ),
  );
  stderr.writeln();
  final cap = reporter.caps.verbose
      ? cards.length
      : BistreLayoutTokens.defaultMaxViolations;
  for (final card in cards.take(cap)) {
    stderr.writeln(
      renderDiagnosticCard(card, reporter.style, repoRoot: repoRoot),
    );
    stderr.writeln();
  }
  if (cards.length > cap) {
    stderr.writeln(
      reporter.style.paint(
        '... ${cards.length - cap} more violation(s); pass BISTRE_VERBOSE=1 or --format jsonl to inspect all.',
        BistrePalette.muted,
      ),
    );
    stderr.writeln();
  }
  stderr.writeln(
    reporter.renderVerdict(
      passed: false,
      title: '$title failed',
      summary: '${violations.length} repository violation(s) detected.',
      elapsedMs: elapsedMs,
      nextHint: nextHint,
    ),
  );
}

/// Formatted CLI handler for `bistre_guard` (default repository guards).
int runGuardsCli(Directory repoRoot, List<String> args) {
  final options = CliOutputOptions.parse(args);
  final checkFmt = args.contains('--with-fmt');
  final sw = Stopwatch()..start();
  final result = runRepoGuards(repoRoot);
  final violations = <GuardViolation>[...result.violations];
  if (checkFmt) {
    appendFormatCheckViolations(repoRoot, violations);
  }
  sw.stop();

  if (violations.isNotEmpty) {
    emitViolationReport(
      repoRoot: repoRoot,
      title: 'guard',
      subtitle:
          'Policy lock, AST hygiene, ratchets, shard coverage, i18n, docs & CI',
      violations: violations,
      options: options,
      elapsedMs: sw.elapsedMilliseconds,
    );
    return 1;
  }

  final reporter = options.createReporter();
  final rows = <CheckRowItem>[
    const CheckRowItem(
      status: CheckStatus.pass,
      label: 'policy-lock',
      detail: 'SHA-256 lockfile and numeric ratchets',
    ),
    const CheckRowItem(
      status: CheckStatus.pass,
      label: 'ast & static hygiene',
      detail: 'syn AST, error-handling, secrets, models',
    ),
    const CheckRowItem(
      status: CheckStatus.pass,
      label: 'sloc & ratchets',
      detail: 'file caps, subsystem totals, splinter floor',
    ),
    const CheckRowItem(
      status: CheckStatus.pass,
      label: 'test hygiene & shard coverage',
      detail: '4-shard coverage, density, bounds',
    ),
    const CheckRowItem(
      status: CheckStatus.pass,
      label: 'i18n catalogs & keys',
      detail: 'ICU catalogs, DiagnosticKey & assets',
    ),
    const CheckRowItem(
      status: CheckStatus.pass,
      label: 'docs, version & ci',
      detail: 'links, anchors, budgets, pinned workflows',
    ),
    if (checkFmt)
      const CheckRowItem(
        status: CheckStatus.pass,
        label: 'formatting',
        detail: 'rustfmt & dart format',
      ),
  ];

  if (options.summaryFile != null) {
    writeMarkdownSummaryFile(
      options.summaryFile,
      reporter.renderSummaryMarkdown(
        title: 'Bistre repository guards',
        passed: true,
        rows: rows,
        reproCommand: 'just guard',
      ),
    );
  }
  if (options.jsonl) return 0;
  if (options.json) {
    stdout.writeln(
      jsonEncode(<String, Object?>{
        'passed': true,
        'elapsed_ms': sw.elapsedMilliseconds,
        'violations': const <Object?>[],
        if (result.infos.isNotEmpty) 'infos': result.infos,
      }),
    );
    return 0;
  }

  stdout.writeln(
    reporter.renderBanner(
      'repository guards',
      meta: checkFmt ? 'with-fmt' : 'fast',
    ),
  );
  stdout.writeln();
  final labelWidth = rows.fold<int>(
    0,
    (maxLen, row) => row.label.length > maxLen ? row.label.length : maxLen,
  );
  for (final row in rows) {
    stdout.writeln(
      reporter.renderCheckRow(
        row.status,
        row.label,
        detail: row.detail,
        labelWidth: labelWidth,
      ),
    );
  }
  for (final info in result.infos) {
    stdout.writeln(
      reporter.style.paint(
        '  ${reporter.glyphs.warn}  $info',
        BistrePalette.muted,
      ),
    );
  }
  stdout.writeln();
  stdout.writeln(
    reporter.renderVerdict(
      passed: true,
      title: 'all repository guards passed',
      elapsedMs: sw.elapsedMilliseconds,
    ),
  );
  return 0;
}

/// Formatted CLI handler for `bistre_guard policy-verify`.
int runPolicyVerifyCli(Directory repoRoot, List<String> args) {
  final options = CliOutputOptions.parse(args);
  final sw = Stopwatch()..start();
  final errors = <String>[];
  checkPolicyLock(repoRoot, workspaceFiles(repoRoot), errors);
  sw.stop();
  if (errors.isNotEmpty) {
    final violations = <GuardViolation>[
      for (final err in errors) GuardViolation.fromLegacyError(err),
    ];
    emitViolationReport(
      repoRoot: repoRoot,
      title: 'policy-verify',
      subtitle: policyLockRelPath,
      violations: violations,
      options: options,
      elapsedMs: sw.elapsedMilliseconds,
      reproCommand: 'just policy-verify',
      nextHint: 'Revert unauthorized policy edits or run interactive `just policy-rehash`.',
    );
    return 1;
  }
  final reporter = options.createReporter();
  if (options.json) {
    stdout.writeln(
      jsonEncode(<String, Object?>{
        'passed': true,
        'elapsed_ms': sw.elapsedMilliseconds,
      }),
    );
    return 0;
  }
  if (!options.jsonl) {
    stdout.writeln(
      reporter.renderCheckRow(
        CheckStatus.pass,
        'policy-verify',
        detail: '$policyLockRelPath hashes and ratchets verified',
        elapsedMs: sw.elapsedMilliseconds,
      ),
    );
  }
  return 0;
}

/// Formatted CLI handler for `bistre_guard i18n-check`.
int runI18nCheckCli(Directory repoRoot, List<String> args) {
  final options = CliOutputOptions.parse(args);
  final sw = Stopwatch()..start();
  final errors = <String>[];
  checkI18nInGuard(repoRoot, errors);
  sw.stop();
  if (errors.isNotEmpty) {
    final violations = <GuardViolation>[
      for (final err in errors) GuardViolation.fromLegacyError(err),
    ];
    emitViolationReport(
      repoRoot: repoRoot,
      title: 'i18n-check',
      subtitle: 'ICU catalogs, Rust DiagnosticKey & generated Dart assets',
      violations: violations,
      options: options,
      elapsedMs: sw.elapsedMilliseconds,
      reproCommand: 'just i18n-check',
      nextHint:
          'Update l10n/catalog/*.bistre-l10n.json and run `just i18n-gen`.',
    );
    return 1;
  }
  final reporter = options.createReporter();
  if (options.json) {
    stdout.writeln(
      jsonEncode(<String, Object?>{
        'passed': true,
        'elapsed_ms': sw.elapsedMilliseconds,
      }),
    );
    return 0;
  }
  if (!options.jsonl) {
    stdout.writeln(
      reporter.renderCheckRow(
        CheckStatus.pass,
        'i18n-check',
        detail: 'ICU catalogs, DiagnosticKey & generated assets synced',
        elapsedMs: sw.elapsedMilliseconds,
      ),
    );
  }
  return 0;
}

/// Formatted CLI handler for `bistre_guard dead-code [--strict]`.
int runDeadCodeCli(Directory repoRoot, List<String> args) {
  final options = CliOutputOptions.parse(args);
  final strict = args.contains('--strict');
  final sw = Stopwatch()..start();
  final dead = scanDeadPublicSymbols(repoRoot);
  sw.stop();

  final reporter = options.createReporter();
  final violations = <GuardViolation>[
    for (final d in dead)
      GuardViolation(
        file: d.path,
        line: d.line,
        rule: d.kind,
        severity: strict ? 'error' : 'warning',
        message: '`${d.name}` has zero production callers.',
        fixHint: 'Remove the unused symbol/file/key or wire a real production caller.',
      ),
  ];

  if (dead.isEmpty) {
    if (options.json) {
      stdout.writeln(
        jsonEncode(<String, Object?>{
          'passed': true,
          'elapsed_ms': sw.elapsedMilliseconds,
          'dead_symbols': const <Object?>[],
        }),
      );
      return 0;
    }
    if (!options.jsonl) {
      stdout.writeln(
        reporter.renderCheckRow(
          CheckStatus.pass,
          'dead-code',
          detail: '0 unused public Rust, Dart, or L10nKey items',
          elapsedMs: sw.elapsedMilliseconds,
        ),
      );
    }
    return 0;
  }

  emitViolationReport(
    repoRoot: repoRoot,
    title: 'dead-code',
    subtitle: strict ? 'strict mode (fail on unused symbols)' : 'advisory scan',
    violations: violations,
    options: options,
    elapsedMs: sw.elapsedMilliseconds,
    reproCommand: 'just dead-code --strict',
    nextHint: 'Delete dead items or restore production callers.',
  );
  return strict ? 1 : 0;
}
