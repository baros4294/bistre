import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../sloc_and_splinter_gates.dart'
    show countAssertionsInTestSource, countExecutableSloc;
import '../static_gates.dart' show readCachedTextOrNull;

/// Maximum execution time permitted for any single logical Flutter test file (10.0s).
const int maxFlutterTestSuiteRuntimeMs = 10000;

/// Minimum assertions per 100 executable SLOC for Flutter domain `*_test.dart` files.
const int minFlutterTestAssertionsPer100Sloc = 3;

/// Minimum executable SLOC before file-level assertion density applies.
const int minSlocForAssertionDensityCheck = 60;

/// Single-isolate Flutter domain test entrypoint.
const String allTestsRunnerRelPath =
    'apps/bistre_app/test/all_tests_runner.dart';

/// Specialized Flutter test files exempted from file-level assertion density checks
/// because their assertions live in golden/perf harness helpers.
const Set<String> _assertionDensityExemptTests = <String>{
  'apps/bistre_app/test/gallery_test.dart',
  'apps/bistre_app/test/perf/streaming_frame_probe_test.dart',
};

/// Canonical 4 parallel Flutter test shard entrypoints.
const List<String> flutterTestShardRelPaths = <String>[
  'apps/bistre_app/test/shards/shard_1_test.dart',
  'apps/bistre_app/test/shards/shard_2_test.dart',
  'apps/bistre_app/test/shards/shard_3_test.dart',
  'apps/bistre_app/test/shards/shard_4_test.dart',
];

/// Only the gallery suite is excluded from the 4 parallel Flutter test shards.
const Set<String> flutterShardExcludedSuites = <String>{
  'apps/bistre_app/test/gallery_test.dart',
};

/// Returns true for Flutter parallel shard wrapper entrypoints under `test/shards/`.
bool isFlutterShardEntrypoint(String rel) =>
    rel.startsWith('apps/bistre_app/test/shards/') &&
    rel.endsWith('_test.dart');

/// Legacy alias kept for compatibility with callers inspecting excluded suites.
const Set<String> allTestsRunnerExcludedSuites = flutterShardExcludedSuites;

final RegExp _dartTestCallRe = RegExp(r'(?:^|[^\w.])(?:test|testWidgets)\s*\(');

/// Enforces file-level assertion-bearing test density on Flutter `*_test.dart` suites
/// so bloated assertion-starved test files cannot slip past per-file SLOC bounds.
void checkFlutterTestAssertionDensity(
  String rel,
  String content,
  void Function(String rel, String rule, String msg) record,
) {
  if (!rel.startsWith('apps/bistre_app/test/') ||
      !rel.endsWith('_test.dart') ||
      isFlutterShardEntrypoint(rel) ||
      _assertionDensityExemptTests.contains(rel)) {
    return;
  }
  final sloc = countExecutableSloc(content, isRust: false);
  if (sloc < minSlocForAssertionDensityCheck) return;
  if (!_dartTestCallRe.hasMatch(content)) return;

  final asserts = countAssertionsInTestSource(content, isRust: false);
  if (asserts * 100 < sloc * minFlutterTestAssertionsPer100Sloc) {
    final density = (asserts * 100.0) / sloc;
    record(
      rel,
      'test-density',
      '[test-density] $rel:1 has $asserts assertion(s) across $sloc SLOC '
          '(${density.toStringAsFixed(1)}/100 SLOC < $minFlutterTestAssertionsPer100Sloc/100 SLOC floor).',
    );
  }
}

final RegExp _shardSuiteEntryRe = RegExp(
  r'''ShardSuite\s*\(\s*['"]([^'"]+_test\.dart)['"]\s*,([^)]*)\)''',
);
final RegExp _ffiTagArgRe = RegExp(
  r'''tags\s*:\s*(?:const\s+)?(?:<String>\s*)?\[[^\]]*['"]ffi['"][^\]]*\]''',
);

/// Verifies 100% recursive parity between every non-gallery `apps/bistre_app/test/**/*_test.dart`
/// suite and the 4 parallel shard files (`shard_{1..4}_test.dart`): zero missing suites,
/// zero duplicate registrations, zero orphan entries, and required `'ffi'` tag on `ffi_roundtrip_test.dart`.
void checkFlutterTestShardsCoverage(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  final hasShardsOrRunner = files.any(
    (rel) =>
        rel == allTestsRunnerRelPath ||
        rel.startsWith('apps/bistre_app/test/shards/'),
  );
  if (!hasShardsOrRunner) return;

  const prefix = 'apps/bistre_app/test/';
  final trackedSet = files.toSet();
  final firstShardBySuite = <String, String>{};

  for (final shardRel in flutterTestShardRelPaths) {
    final text = trackedSet.contains(shardRel)
        ? readCachedTextOrNull(root, shardRel)
        : null;
    if (text == null || text.trim().isEmpty) {
      errors.add(
        '[test-shard-parity] $shardRel:1 missing or empty required Flutter test shard entrypoint.',
      );
      continue;
    }
    final matches = _shardSuiteEntryRe.allMatches(text).toList();
    if (matches.isEmpty) {
      errors.add(
        '[test-shard-parity] $shardRel:1 registers 0 suites; distribute non-gallery suites across all 4 shards.',
      );
      continue;
    }
    for (final m in matches) {
      final suiteRel = m.group(1)!;
      final restArgs = m.group(2)!;
      final fullRel = '$prefix$suiteRel';
      final previousShard = firstShardBySuite[suiteRel];
      if (previousShard != null) {
        errors.add(
          '[test-shard-parity] $shardRel:1 registers duplicate suite `$suiteRel` (already in $previousShard).',
        );
      } else {
        firstShardBySuite[suiteRel] = shardRel;
      }
      if (!trackedSet.contains(fullRel) ||
          flutterShardExcludedSuites.contains(fullRel) ||
          isFlutterShardEntrypoint(fullRel)) {
        errors.add(
          '[test-shard-parity] $shardRel:1 registers nonexistent or excluded suite `$suiteRel`; prune stale shard entry.',
        );
      }
      if (suiteRel == 'ffi_roundtrip_test.dart' &&
          !_ffiTagArgRe.hasMatch(restArgs)) {
        errors.add(
          "[test-shard-parity] $shardRel:1 registers `ffi_roundtrip_test.dart` without required `tags: <String>['ffi']`.",
        );
      }
    }
  }

  for (final rel in files) {
    if (!rel.startsWith(prefix) || !rel.endsWith('_test.dart')) continue;
    if (flutterShardExcludedSuites.contains(rel) ||
        isFlutterShardEntrypoint(rel)) {
      continue;
    }
    final suiteRel = rel.substring(prefix.length);
    if (!firstShardBySuite.containsKey(suiteRel)) {
      errors.add(
        '[test-shard-parity] apps/bistre_app/test/shards:1 does not register `$suiteRel` in any shard_{1..4}_test.dart.',
      );
    }
  }
}

/// Forwarding alias retained for callers invoking the legacy runner-coverage helper.
void checkAllTestsRunnerCoverage(
  Directory root,
  List<String> files,
  List<String> errors,
) => checkFlutterTestShardsCoverage(root, files, errors);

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
