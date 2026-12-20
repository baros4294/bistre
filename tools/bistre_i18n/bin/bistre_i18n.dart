import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/bistre_i18n.dart';
import 'package:bistre_i18n/cli_ui.dart';

void main(List<String> args) {
  final cmd = args.isEmpty || args.first.startsWith('--')
      ? 'check'
      : args.first;
  final repoRoot = _findRepoRoot(Directory.current);
  final catalogDir = Directory('${repoRoot.path}/l10n/catalog');
  final rustProtocol = File(
    '${repoRoot.path}/crates/bistre-protocol/src/lib.rs',
  );
  final dartOut = File(
    '${repoRoot.path}/apps/bistre_app/lib/l10n/l10n_keys.g.dart',
  );
  final assetOut = Directory('${repoRoot.path}/apps/bistre_app/assets/l10n');

  switch (cmd) {
    case 'check':
      exitCode = _runCheck(
        repoRoot: repoRoot,
        catalogDir: catalogDir,
        rustProtocol: rustProtocol,
        dartOut: dartOut,
        assetOut: assetOut,
        args: args,
      );
    case 'gen':
      exitCode = _runGen(
        catalogDir: catalogDir,
        dartOut: dartOut,
        assetOut: assetOut,
        args: args,
      );
    default:
      stderr.writeln(
        'Usage: dart run bistre_i18n <check|gen> [--json] [--format jsonl] '
        '[--github-annotations] [--summary-file <path>] [--verbose]',
      );
      exitCode = 2;
  }
}

int _runCheck({
  required Directory repoRoot,
  required Directory catalogDir,
  required File rustProtocol,
  required File dartOut,
  required Directory assetOut,
  required List<String> args,
}) {
  final sw = Stopwatch()..start();
  final jsonl = _hasFlagPair(args, '--format', 'jsonl');
  final asJson = args.contains('--json');
  final ghAnn = args.contains('--github-annotations');
  final summaryPath = _flagValue(args, '--summary-file');
  final verbose = args.contains('--verbose');

  final res = validateCatalogDirectory(
    catalogDir,
    rustProtocolFile: rustProtocol,
    dartOutFile: dartOut,
    assetOutDir: assetOut,
  );
  sw.stop();

  final cards = <DiagnosticCardData>[
    for (final err in res.errors) _parseI18nError(err, repoRoot),
  ];
  final reporter = TerminalReporter.auto(forceVerbose: verbose ? true : null);

  if (summaryPath != null && summaryPath.isNotEmpty) {
    final md = reporter.renderSummaryMarkdown(
      title: 'Bistre i18n check',
      passed: res.isValid,
      rows: <CheckRowItem>[
        CheckRowItem(
          status: res.isValid ? CheckStatus.pass : CheckStatus.fail,
          label: 'ICU catalogs & Rust DiagnosticKey parity',
          detail: res.isValid
              ? 'All catalogs synchronized'
              : '${cards.length} error(s)',
          elapsedMs: sw.elapsedMilliseconds,
        ),
      ],
      violations: cards,
      reproCommand: 'just i18n-check',
    );
    File(summaryPath)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(md);
  }

  if (ghAnn) {
    for (final c in cards) {
      stdout.writeln(formatGithubAnnotation(c));
    }
  }

  if (jsonl) {
    for (final c in cards) {
      stdout.writeln(jsonEncode(c.toJson()));
    }
    return res.isValid ? 0 : 1;
  }

  if (asJson) {
    stdout.writeln(
      jsonEncode(<String, Object?>{
        'passed': res.isValid,
        'elapsed_ms': sw.elapsedMilliseconds,
        'violations': <Map<String, Object?>>[for (final c in cards) c.toJson()],
      }),
    );
    return res.isValid ? 0 : 1;
  }

  if (!res.isValid) {
    stderr.writeln(
      reporter.renderBanner(
        'i18n check',
        subtitle:
            'ICU catalogs, Rust DiagnosticKey parity, and generated assets',
        meta: '${cards.length} error(s)',
      ),
    );
    final limit = reporter.caps.verbose
        ? cards.length
        : BistreLayoutTokens.defaultMaxViolations;
    for (final card in cards.take(limit)) {
      stderr.writeln(
        renderDiagnosticCard(card, reporter.style, repoRoot: repoRoot),
      );
    }
    if (cards.length > limit) {
      stderr.writeln(
        reporter.style.paint(
          '... ${cards.length - limit} more error(s); set BISTRE_VERBOSE=1 to list all.',
          BistrePalette.muted,
        ),
      );
    }
    stderr.writeln(
      reporter.renderVerdict(
        passed: false,
        title: 'i18n validation failed',
        summary: '${cards.length} catalog or parity violation(s) found.',
        elapsedMs: sw.elapsedMilliseconds,
        nextHint:
            'Update l10n/catalog/*.bistre-l10n.json and run `just i18n-gen`.',
      ),
    );
    return 1;
  }

  final catalogCount = catalogDir.existsSync()
      ? catalogDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.bistre-l10n.json'))
            .length
      : 0;
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'i18n-check',
      detail: '$catalogCount catalogs, DiagnosticKey parity & assets synced',
      elapsedMs: sw.elapsedMilliseconds,
    ),
  );
  return 0;
}

int _runGen({
  required Directory catalogDir,
  required File dartOut,
  required Directory assetOut,
  required List<String> args,
}) {
  final sw = Stopwatch()..start();
  generateL10nArtifacts(
    catalogDir: catalogDir,
    dartOutFile: dartOut,
    assetOutDir: assetOut,
  );
  sw.stop();
  final reporter = TerminalReporter.auto(
    forceVerbose: args.contains('--verbose') ? true : null,
  );
  if (args.contains('--json')) {
    stdout.writeln(
      jsonEncode(<String, Object?>{
        'generated': true,
        'elapsed_ms': sw.elapsedMilliseconds,
        'dart_out': 'apps/bistre_app/lib/l10n/l10n_keys.g.dart',
        'asset_out': 'apps/bistre_app/assets/l10n',
      }),
    );
    return 0;
  }
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'i18n-gen',
      detail: 'apps/bistre_app/lib/l10n/l10n_keys.g.dart + assets/l10n',
      elapsedMs: sw.elapsedMilliseconds,
    ),
  );
  return 0;
}

DiagnosticCardData _parseI18nError(String raw, Directory repoRoot) {
  final rustMatch = RegExp(r'^\[rust-parity\]\s*(.*)$').firstMatch(raw);
  if (rustMatch != null) {
    final msg = rustMatch.group(1)!;
    final key = RegExp(r'"(diag\.[a-z0-9_.]+)"').firstMatch(msg)?.group(1);
    final line = key == null
        ? 1
        : _findNeedleLine(
            File('${repoRoot.path}/crates/bistre-protocol/src/lib.rs'),
            key,
          );
    return DiagnosticCardData(
      rule: 'rust-parity',
      file: 'crates/bistre-protocol/src/lib.rs',
      line: line,
      message: msg,
      fixHint: 'Add the missing diagnostic key to `l10n/catalog/*.bistre-l10n.json` and run `just i18n-gen`.',
      reproCommand: 'just i18n-check',
    );
  }
  final localeKeyMatch = RegExp(
    r'^\[([a-z]{2}(?:-[A-Za-z0-9]+)?)\](?:\[([^\]]+)\])?\s*(.*)$',
  ).firstMatch(raw);
  if (localeKeyMatch != null) {
    final locale = localeKeyMatch.group(1)!;
    final key = localeKeyMatch.group(2);
    final msg = localeKeyMatch.group(3)!;
    final rel = 'l10n/catalog/$locale.bistre-l10n.json';
    final needle =
        key ?? RegExp(r':\s*([a-z0-9_.-]+)$').firstMatch(msg)?.group(1);
    final line = needle == null
        ? 1
        : _findNeedleLine(File('${repoRoot.path}/$rel'), '"$needle"');
    return DiagnosticCardData(
      rule: 'i18n',
      file: rel,
      line: line,
      message: key == null ? msg : 'Key `$key`: $msg',
      fixHint:
          'Fix the catalog entry in `$rel` to match `en.bistre-l10n.json`, then run `just i18n-gen`.',
      reproCommand: 'just i18n-check',
    );
  }
  return DiagnosticCardData(
    rule: 'i18n',
    file: 'l10n/catalog/en.bistre-l10n.json',
    line: 1,
    message: raw,
    fixHint:
        'Update `l10n/catalog/*.bistre-l10n.json` and run `just i18n-gen`.',
    reproCommand: 'just i18n-check',
  );
}

int _findNeedleLine(File file, String needle) {
  if (!file.existsSync()) return 1;
  try {
    final lines = file.readAsLinesSync();
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].contains(needle)) return i + 1;
    }
  } on FileSystemException {
    // Missing or unreadable file falls back to line 1.
    return 1;
  }
  return 1;
}

bool _hasFlagPair(List<String> args, String flag, String value) {
  final idx = args.indexOf(flag);
  return (idx != -1 && idx + 1 < args.length && args[idx + 1] == value) ||
      args.contains('$flag=$value');
}

String? _flagValue(List<String> args, String flag) {
  final idx = args.indexOf(flag);
  if (idx != -1 && idx + 1 < args.length) return args[idx + 1];
  final prefix = '$flag=';
  for (final a in args) {
    if (a.startsWith(prefix)) return a.substring(prefix.length);
  }
  return null;
}

Directory _findRepoRoot(Directory start) {
  var dir = start.absolute;
  while (true) {
    if (Directory('${dir.path}/l10n/catalog').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      return start.absolute;
    }
    dir = parent;
  }
}
