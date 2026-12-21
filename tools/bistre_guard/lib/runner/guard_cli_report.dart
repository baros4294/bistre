import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../dead_code_audit.dart';
import '../guard_violation.dart';

/// Aggregated report from the native `bistre-lint-ast` repository guard engine.
class GuardResult {
  GuardResult(
    this.errors, {
    List<GuardViolation>? violations,
    this.infos = const <String>[],
  }) : violations =
           violations ??
           <GuardViolation>[
             for (final err in errors) GuardViolation.fromLegacyError(err),
           ];

  final List<String> errors;
  final List<GuardViolation> violations;
  final List<String> infos;
  bool get isValid => errors.isEmpty && violations.isEmpty;
}

/// Resolves the `bistre-lint-ast` native binary, building release on demand if missing or stale.
File? resolveNativeGuardBinary(Directory repoRoot, {bool autoBuild = true}) {
  final ext = Platform.isWindows ? '.exe' : '';
  final releaseBin = File(
    '${repoRoot.path}/target/release/bistre-lint-ast$ext',
  );
  final debugBin = File('${repoRoot.path}/target/debug/bistre-lint-ast$ext');
  final crateDir = Directory('${repoRoot.path}/tools/bistre-lint-ast');
  if (!crateDir.existsSync()) return null;

  final newestSrcMtime = _newestGuardSourceMtime(crateDir);
  for (final candidate in <File>[releaseBin, debugBin]) {
    if (candidate.existsSync()) {
      final binMtime = candidate.statSync().modified;
      if (!binMtime.isBefore(newestSrcMtime)) {
        return candidate;
      }
    }
  }

  if (!autoBuild) {
    return releaseBin.existsSync()
        ? releaseBin
        : (debugBin.existsSync() ? debugBin : null);
  }

  final build = Process.runSync(
    'cargo',
    const <String>['build', '--locked', '--release', '-p', 'bistre-lint-ast'],
    workingDirectory: repoRoot.path,
    runInShell: Platform.isWindows,
  );
  if (build.exitCode == 0 && releaseBin.existsSync()) {
    return releaseBin;
  }
  return null;
}

DateTime _newestGuardSourceMtime(Directory dir) {
  var newest = DateTime.fromMillisecondsSinceEpoch(0);
  for (final entity in dir.listSync(recursive: true)) {
    if (entity is! File) continue;
    final p = entity.path;
    if (!p.endsWith('.rs') && !p.endsWith('Cargo.toml')) continue;
    final m = entity.statSync().modified;
    if (m.isAfter(newest)) newest = m;
  }
  return newest;
}

/// Delegates a static guard command directly to the native `bistre-lint-ast` binary,
/// inheriting stdio (preserving TTY interactivity for `--policy-rehash`).
Future<int> runNativeGuardDelegated(
  Directory repoRoot,
  List<String> nativeArgs,
) async {
  final bin = resolveNativeGuardBinary(repoRoot);
  if (bin == null) {
    stderr.writeln(
      'ERROR: native bistre-lint-ast binary is missing and could not be built; '
      'run `cargo build --locked --release -p bistre-lint-ast`.',
    );
    return 1;
  }
  final proc = await Process.start(
    bin.path,
    nativeArgs,
    workingDirectory: repoRoot.path,
    mode: ProcessStartMode.inheritStdio,
  );
  return proc.exitCode;
}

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
