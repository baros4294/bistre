import 'dart:convert';
import 'dart:io';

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

/// Specialized Flutter test files excluded from `all_tests_runner.dart` because each
/// runs under its own dedicated entrypoint (`gallery`, `ffi`, `perf`).
const Set<String> allTestsRunnerExcludedSuites = <String>{
  'apps/bistre_app/test/gallery_test.dart',
  'apps/bistre_app/test/ffi_roundtrip_test.dart',
  'apps/bistre_app/test/perf/streaming_frame_probe_test.dart',
};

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

/// Verifies every non-excluded `apps/bistre_app/test/**/*_test.dart` suite is wired
/// into `apps/bistre_app/test/all_tests_runner.dart` when the runner exists.
void checkAllTestsRunnerCoverage(
  Directory root,
  List<String> files,
  List<String> errors,
) {
  if (!files.contains(allTestsRunnerRelPath)) return;
  final runnerText = readCachedTextOrNull(root, allTestsRunnerRelPath);
  if (runnerText == null) return;

  const prefix = 'apps/bistre_app/test/';
  for (final rel in files) {
    if (!rel.startsWith(prefix) || !rel.endsWith('_test.dart')) continue;
    if (allTestsRunnerExcludedSuites.contains(rel)) continue;
    final suiteRel = rel.substring(prefix.length);
    if (!runnerText.contains("'$suiteRel'") &&
        !runnerText.contains('"$suiteRel"')) {
      errors.add(
        '[test-hygiene] $allTestsRunnerRelPath:1 does not register `$suiteRel`; wire it into the single-isolate runner.',
      );
    }
  }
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
  if (!report.isValid) {
    for (final v in report.violations) {
      stderr.writeln('TEST RUNTIME ERROR: $v');
    }
    return 1;
  }
  MapEntry<String, int>? slowest;
  for (final e in report.suiteDurationsMs.entries) {
    if (slowest == null || e.value > slowest.value) slowest = e;
  }
  final slowestSummary = slowest == null
      ? ''
      : ' (slowest: ${slowest.key} ${(slowest.value / 1000.0).toStringAsFixed(2)}s)';
  stdout.writeln(
    'OK: all ${report.suiteDurationsMs.length} Flutter test suite(s) stayed within '
    '<= ${(maxMs / 1000.0).toStringAsFixed(1)}s budget$slowestSummary.',
  );
  return 0;
}
