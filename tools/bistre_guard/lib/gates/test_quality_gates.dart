import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../dead_code_audit.dart' show isExactGeneratedFile;
import '../guard_violation.dart';

/// Maximum execution time permitted for any single logical Flutter test file (10.0s).
const int maxFlutterTestSuiteRuntimeMs = 10000;

/// Maximum allowed net test assertion count drop across changed test files (10%).
const double maxAssertionDropPercent = 10.0;

/// Canonical 4 parallel Flutter test shard entrypoints.
const List<String> flutterTestShardRelPaths = <String>[
  'apps/bistre_app/test/shards/shard_1_test.dart',
  'apps/bistre_app/test/shards/shard_2_test.dart',
  'apps/bistre_app/test/shards/shard_3_test.dart',
  'apps/bistre_app/test/shards/shard_4_test.dart',
];

/// Counts static test assertion calls (`expect*`, `verify`, `assert*!`, `prop_assert*!`).
int countAssertionsInTestSource(String content, {required bool isRust}) {
  if (isRust) {
    return RegExp(r'\b(?:prop_)?assert(?:_eq|_ne|_matches)?\s*!')
        .allMatches(content)
        .length;
  }
  return RegExp(r'\b(?:expect|expectLater|verify|expectMatchesGoldenFile)\s*\(')
      .allMatches(content)
      .length;
}

/// Result of comparing total test assertion counts between two git commits.
class AssertionDeltaReport {
  const AssertionDeltaReport({
    required this.baseCount,
    required this.headCount,
    required this.changedTestFiles,
  });

  final int baseCount;
  final int headCount;
  final int changedTestFiles;

  double get dropPercent => baseCount == 0 || headCount >= baseCount
      ? 0.0
      : ((baseCount - headCount) * 100.0) / baseCount;

  bool get exceedsDropBudget => dropPercent > maxAssertionDropPercent;
}

/// Computes net assertion count delta across test files changed between [baseSha] and [headSha].
AssertionDeltaReport computeGitAssertionDelta(
  Directory repoRoot, {
  required String baseSha,
  required String headSha,
}) {
  final diffRes = Process.runSync('git', <String>[
    'diff',
    '--name-only',
    '-z',
    '$baseSha...$headSha',
  ], workingDirectory: repoRoot.path);
  if (diffRes.exitCode != 0) {
    throw StateError('git diff failed: ${diffRes.stderr}');
  }
  final changed =
      (diffRes.stdout as String)
          .split('\u0000')
          .where((p) => p.isNotEmpty && _isCountedTestFile(p))
          .toList()
        ..sort();
  var baseTotal = 0;
  var headTotal = 0;
  for (final rel in changed) {
    final isRust = rel.endsWith('.rs');
    final baseText = _gitShowText(repoRoot, baseSha, rel);
    final headText = _gitShowText(repoRoot, headSha, rel);
    if (baseText != null) {
      baseTotal += countAssertionsInTestSource(baseText, isRust: isRust);
    }
    if (headText != null) {
      headTotal += countAssertionsInTestSource(headText, isRust: isRust);
    }
  }
  return AssertionDeltaReport(
    baseCount: baseTotal,
    headCount: headTotal,
    changedTestFiles: changed.length,
  );
}

/// CLI handler for `bistre_guard assertion-delta`.
int runAssertionDeltaCli(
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

bool _isCountedTestFile(String rel) {
  if (isExactGeneratedFile(rel)) return false;
  if (rel.startsWith('apps/bistre_app/test/') && rel.endsWith('_test.dart')) {
    return true;
  }
  if (rel.startsWith('tools/') &&
      (rel.endsWith('_test.dart') || rel.endsWith('.rs'))) {
    return true;
  }
  return rel.startsWith('crates/') && rel.endsWith('.rs');
}

String? _gitShowText(Directory repoRoot, String sha, String rel) {
  final res = Process.runSync('git', <String>[
    'show',
    '$sha:$rel',
  ], workingDirectory: repoRoot.path);
  if (res.exitCode != 0) return null;
  return res.stdout as String;
}

/// Measured per-suite execution runtimes and violations from `flutter test --reporter json`.
class FlutterTestRuntimeReport {
  const FlutterTestRuntimeReport({
    required this.suiteDurationsMs,
    required this.violations,
  });

  final Map<String, int> suiteDurationsMs;
  final List<String> violations;

  bool get isValid => violations.isEmpty;
}

/// Parses `flutter test --reporter json` NDJSON output and enforces a per-logical-file
/// runtime budget (<= [maxSuiteRuntimeMs]) across both single-isolate (`all_tests_runner.dart`)
/// and multi-isolate test runs.
FlutterTestRuntimeReport checkFlutterTestSuiteRuntimes(
  String jsonLines, {
  int maxSuiteRuntimeMs = maxFlutterTestSuiteRuntimeMs,
}) {
  final suites = <int, String>{};
  final groupNames = <int, String>{};
  final testStartMs = <int, int>{};
  final testLogicalFile = <int, String>{};
  final durationsMs = <String, int>{};

  for (final rawLine in jsonLines.split('\n')) {
    final ev = _decodeJsonEvent(rawLine);
    if (ev == null) continue;
    _accumulateRuntimeEvent(
      ev,
      suites: suites,
      groupNames: groupNames,
      testStartMs: testStartMs,
      testLogicalFile: testLogicalFile,
      durationsMs: durationsMs,
    );
  }

  final sorted = <String, int>{
    for (final key in (durationsMs.keys.toList()..sort()))
      key: durationsMs[key]!,
  };
  final violations = <String>[];
  if (sorted.isEmpty) {
    violations.add(
      '[test-runtime] flutter test JSON report recorded 0 executed test suites.',
    );
  } else {
    final capSec = (maxSuiteRuntimeMs / 1000.0).toStringAsFixed(1);
    for (final entry in sorted.entries) {
      if (entry.value > maxSuiteRuntimeMs) {
        final durSec = (entry.value / 1000.0).toStringAsFixed(2);
        violations.add(
          '[test-runtime] ${entry.key}:1 took ${durSec}s (> ${capSec}s budget).',
        );
      }
    }
  }
  return FlutterTestRuntimeReport(
    suiteDurationsMs: sorted,
    violations: violations,
  );
}

Map<String, dynamic>? _decodeJsonEvent(String rawLine) {
  final trimmed = rawLine.trim();
  if (!trimmed.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(trimmed);
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

void _accumulateRuntimeEvent(
  Map<String, dynamic> ev, {
  required Map<int, String> suites,
  required Map<int, String> groupNames,
  required Map<int, int> testStartMs,
  required Map<int, String> testLogicalFile,
  required Map<String, int> durationsMs,
}) {
  switch (ev['type']) {
    case 'suite':
      _recordSuiteEvent(ev['suite'], suites);
    case 'group':
      _recordGroupEvent(ev['group'], groupNames);
    case 'testStart':
      _recordTestStart(
        ev,
        suites: suites,
        groupNames: groupNames,
        testStartMs: testStartMs,
        testLogicalFile: testLogicalFile,
      );
    case 'testDone':
      _recordTestDone(
        ev,
        testStartMs: testStartMs,
        testLogicalFile: testLogicalFile,
        durationsMs: durationsMs,
      );
  }
}

void _recordSuiteEvent(Object? raw, Map<int, String> suites) {
  if (raw is! Map<String, dynamic>) return;
  final id = raw['id'];
  final path = raw['path'];
  if (id is int && path is String) {
    suites[id] = path.replaceAll('\\', '/');
  }
}

void _recordGroupEvent(Object? raw, Map<int, String> groupNames) {
  if (raw is! Map<String, dynamic>) return;
  final id = raw['id'];
  final name = raw['name'];
  if (id is int && name is String) {
    groupNames[id] = name;
  }
}

void _recordTestStart(
  Map<String, dynamic> ev, {
  required Map<int, String> suites,
  required Map<int, String> groupNames,
  required Map<int, int> testStartMs,
  required Map<int, String> testLogicalFile,
}) {
  final test = ev['test'];
  final time = ev['time'];
  if (test is! Map<String, dynamic> || time is! int) return;
  final id = test['id'];
  final rawName = test['name'];
  final name = rawName is String ? rawName : '';
  if (id is! int ||
      name.startsWith('loading ') ||
      name == '(setUpAll)' ||
      name == '(tearDownAll)') {
    return;
  }
  final logical = _resolveLogicalSuitePath(test, suites, groupNames);
  if (logical.isEmpty) return;
  testStartMs[id] = time;
  testLogicalFile[id] = logical;
}

void _recordTestDone(
  Map<String, dynamic> ev, {
  required Map<int, int> testStartMs,
  required Map<int, String> testLogicalFile,
  required Map<String, int> durationsMs,
}) {
  if (ev['hidden'] == true) return;
  final id = ev['testID'];
  final time = ev['time'];
  if (id is! int || time is! int) return;
  final start = testStartMs[id];
  final logical = testLogicalFile[id];
  if (start == null || logical == null) return;
  final delta = time > start ? time - start : 0;
  durationsMs[logical] = (durationsMs[logical] ?? 0) + delta;
}

String _resolveLogicalSuitePath(
  Map<String, dynamic> test,
  Map<int, String> suites,
  Map<int, String> groupNames,
) {
  final rawGroupIds = test['groupIDs'];
  if (rawGroupIds is List<dynamic>) {
    for (final item in rawGroupIds) {
      if (item is int) {
        final name = groupNames[item];
        if (name != null && name.endsWith('_test.dart')) {
          return name.replaceAll('\\', '/');
        }
      }
    }
  }
  final suiteId = test['suiteID'];
  return suiteId is int ? (suites[suiteId] ?? '') : '';
}

/// CLI entrypoint for `bistre_guard check-test-runtimes <report.json> [--max-seconds <N>]`.
int runCheckTestRuntimesCli(List<String> args) {
  String? reportPath;
  var maxMs = maxFlutterTestSuiteRuntimeMs;
  for (var i = 1; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--max-seconds' && i + 1 < args.length) {
      final parsed = double.tryParse(args[++i]);
      if (parsed == null || parsed <= 0) {
        stderr.writeln('ERROR: --max-seconds must be a positive number.');
        return 64;
      }
      maxMs = (parsed * 1000).round();
    } else if (!arg.startsWith('--') && reportPath == null) {
      reportPath = arg;
    }
  }
  if (reportPath == null) {
    stderr.writeln(
      'Usage: bistre_guard check-test-runtimes <report.json> [--max-seconds <N>]',
    );
    return 64;
  }
  final file = File(reportPath);
  if (!file.existsSync()) {
    stderr.writeln('ERROR: test runtime JSON report not found: $reportPath');
    return 1;
  }
  final report = checkFlutterTestSuiteRuntimes(
    file.readAsStringSync(),
    maxSuiteRuntimeMs: maxMs,
  );
  final reporter = TerminalReporter.auto();
  if (!report.isValid) {
    for (final v in report.violations) {
      stderr.writeln(
        renderDiagnosticCard(
          DiagnosticCardData(
            rule: 'test-runtime',
            message: v.replaceFirst(RegExp(r'^\[test-runtime\]\s*'), ''),
            fixHint:
                'Keep every logical Flutter test suite <= ${(maxMs / 1000.0).toStringAsFixed(1)}s.',
            reproCommand: 'just test-flutter',
          ),
          reporter.style,
        ),
      );
    }
    return 1;
  }
  final outliers = <(String, int)>[
    for (final e in report.suiteDurationsMs.entries) (e.key, e.value),
  ];
  stdout.writeln(
    reporter.renderCheckRow(
      CheckStatus.pass,
      'flutter-test-runtimes',
      detail:
          '${report.suiteDurationsMs.length} suites <= ${(maxMs / 1000.0).toStringAsFixed(1)}s',
    ),
  );
  if (outliers.isNotEmpty) {
    stdout.writeln(reporter.renderSlowOutliers(outliers, limit: 3));
  }
  return 0;
}
