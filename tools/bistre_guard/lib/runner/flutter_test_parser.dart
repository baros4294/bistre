import 'dart:convert';
import 'dart:io';

import 'package:bistre_i18n/cli_ui.dart';

import '../gates/test_quality_gates.dart' show maxFlutterTestSuiteRuntimeMs;

/// One failed Flutter test extracted from `flutter test --reporter json`.
class FlutterTestFailure {
  const FlutterTestFailure({
    required this.testName,
    required this.suitePath,
    required this.errorMessage,
    required this.stackTrace,
    required this.file,
    required this.line,
    required this.column,
  });

  final String testName;
  final String suitePath;
  final String errorMessage;
  final String stackTrace;
  final String file;
  final int line;
  final int column;

  String get reproCommand {
    final target = suitePath.startsWith('test/')
        ? suitePath
        : 'test/$suitePath';
    return 'flutter test $target';
  }
}

/// Aggregated result of streaming a `flutter test --reporter json` invocation.
class FlutterTestStreamSummary {
  const FlutterTestStreamSummary({
    required this.passedCount,
    required this.failedCount,
    required this.skippedCount,
    required this.shardCount,
    required this.suiteDurationsMs,
    required this.failures,
  });

  final int passedCount;
  final int failedCount;
  final int skippedCount;
  final int shardCount;
  final Map<String, int> suiteDurationsMs;
  final List<FlutterTestFailure> failures;

  int get logicalSuiteCount => suiteDurationsMs.length;
  bool get allPassed => failedCount == 0 && failures.isEmpty;
}

/// Incremental parser for `flutter test --reporter json` NDJSON streams.
class FlutterJsonStreamParser {
  final Map<int, String> _suites = <int, String>{};
  final Map<int, String> _groupNames = <int, String>{};
  final Map<int, _ActiveTest> _activeTests = <int, _ActiveTest>{};
  final Map<String, int> _suiteDurationsMs = <String, int>{};
  final List<FlutterTestFailure> _failures = <FlutterTestFailure>[];

  int _passedCount = 0;
  int _failedCount = 0;
  int _skippedCount = 0;

  int get passedCount => _passedCount;
  int get failedCount => _failedCount;
  int get skippedCount => _skippedCount;
  int get shardCount => _suites.length;

  /// Consumes one NDJSON line. Returns true if the line was a recognized JSON event.
  bool addLine(String rawLine) {
    final trimmed = rawLine.trim();
    if (!trimmed.startsWith('{')) return false;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return false;
    }
    if (decoded is! Map<String, dynamic>) return false;

    switch (decoded['type']) {
      case 'suite':
        final suite = decoded['suite'];
        if (suite is Map<String, dynamic>) {
          final id = suite['id'];
          final path = suite['path'];
          if (id is int && path is String) {
            _suites[id] = path.replaceAll('\\', '/');
          }
        }
      case 'group':
        final grp = decoded['group'];
        if (grp is Map<String, dynamic>) {
          final id = grp['id'];
          final name = grp['name'];
          if (id is int && name is String) {
            _groupNames[id] = name;
          }
        }
      case 'testStart':
        _onTestStart(decoded);
      case 'error':
        _onError(decoded);
      case 'testDone':
        _onTestDone(decoded);
    }
    return true;
  }

  /// Finalizes the accumulated stream state into an immutable [FlutterTestStreamSummary].
  FlutterTestStreamSummary finish() {
    final sortedDurations = <String, int>{
      for (final key in (_suiteDurationsMs.keys.toList()..sort()))
        key: _suiteDurationsMs[key]!,
    };
    return FlutterTestStreamSummary(
      passedCount: _passedCount,
      failedCount: _failedCount,
      skippedCount: _skippedCount,
      shardCount: _suites.length,
      suiteDurationsMs: sortedDurations,
      failures: List<FlutterTestFailure>.unmodifiable(_failures),
    );
  }

  void _onTestStart(Map<String, dynamic> ev) {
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
    final logical = _resolveLogicalSuite(test);
    _activeTests[id] = _ActiveTest(
      name: name,
      logicalSuite: logical,
      startMs: time,
    );
  }

  void _onError(Map<String, dynamic> ev) {
    final id = ev['testID'];
    if (id is! int) return;
    final active = _activeTests[id];
    final errorMsg = (ev['error'] as String? ?? '').trim();
    final stack = (ev['stackTrace'] as String? ?? '').trim();
    final loc = extractDartStackLocation(stack);
    final suitePath = active?.logicalSuite ?? loc.$1;
    final resolvedFile = loc.$1.isNotEmpty
        ? loc.$1
        : (suitePath.isNotEmpty ? 'apps/bistre_app/test/$suitePath' : '');
    _failures.add(
      FlutterTestFailure(
        testName: active?.name ?? 'test #$id',
        suitePath: suitePath,
        errorMessage: errorMsg.isEmpty ? 'Test failed with error' : errorMsg,
        stackTrace: stack,
        file: resolvedFile,
        line: loc.$2,
        column: loc.$3,
      ),
    );
  }

  void _onTestDone(Map<String, dynamic> ev) {
    if (ev['hidden'] == true) return;
    final id = ev['testID'];
    final time = ev['time'];
    if (id is! int) return;
    final active = _activeTests[id];
    if (active == null) return;

    final skipped = ev['skipped'] == true;
    final result = ev['result'] as String? ?? '';
    if (skipped) {
      _skippedCount++;
    } else if (result == 'success') {
      _passedCount++;
    } else {
      _failedCount++;
    }

    if (time is int && active.logicalSuite.isNotEmpty && !skipped) {
      final delta = time > active.startMs ? time - active.startMs : 0;
      _suiteDurationsMs[active.logicalSuite] =
          (_suiteDurationsMs[active.logicalSuite] ?? 0) + delta;
    }
  }

  String _resolveLogicalSuite(Map<String, dynamic> test) {
    final rawGroupIds = test['groupIDs'];
    if (rawGroupIds is List<dynamic>) {
      for (final item in rawGroupIds) {
        if (item is int) {
          final name = _groupNames[item];
          if (name != null && name.endsWith('_test.dart')) {
            return name.replaceAll('\\', '/');
          }
        }
      }
    }
    final suiteId = test['suiteID'];
    return suiteId is int ? (_suites[suiteId] ?? '') : '';
  }
}

class _ActiveTest {
  const _ActiveTest({
    required this.name,
    required this.logicalSuite,
    required this.startMs,
  });

  final String name;
  final String logicalSuite;
  final int startMs;
}

final RegExp _testStackFrameRe = RegExp(
  r'(?:apps/bistre_app/)?(test/[^\s:()]+\.dart):(\d+):(\d+)',
);
final RegExp _pkgStackFrameRe = RegExp(
  r'package:bistre_app/([^\s:()]+\.dart):(\d+):(\d+)',
);

/// Extracts the primary `(repoRelativeFile, line, column)` location from a Dart stack trace.
(String file, int line, int column) extractDartStackLocation(
  String stackTrace,
) {
  final normalized = stackTrace.replaceAll('\\', '/');
  final testMatch = _testStackFrameRe.firstMatch(normalized);
  if (testMatch != null) {
    return (
      'apps/bistre_app/${testMatch.group(1)!}',
      int.tryParse(testMatch.group(2)!) ?? 0,
      int.tryParse(testMatch.group(3)!) ?? 0,
    );
  }
  final pkgMatch = _pkgStackFrameRe.firstMatch(normalized);
  if (pkgMatch != null) {
    return (
      'apps/bistre_app/lib/${pkgMatch.group(1)!}',
      int.tryParse(pkgMatch.group(2)!) ?? 0,
      int.tryParse(pkgMatch.group(3)!) ?? 0,
    );
  }
  return ('', 0, 0);
}

/// Converts a [FlutterTestFailure] into a [DiagnosticCardData] for Ariadne rendering.
DiagnosticCardData flutterFailureToCard(FlutterTestFailure f) =>
    DiagnosticCardData(
      rule: 'flutter-test',
      file: f.file,
      line: f.line,
      column: f.column,
      message: '${f.testName}\n${f.errorMessage}',
      fixHint:
          'Inspect the failing assertion and re-run the focused suite locally.',
      reproCommand: f.reproCommand,
    );

/// Renders the closing Bistre report for a sharded Flutter test run.
String renderFlutterTestReport(
  FlutterTestStreamSummary summary,
  TerminalReporter reporter, {
  required Directory repoRoot,
  required int elapsedMs,
  int maxSuiteRuntimeMs = maxFlutterTestSuiteRuntimeMs,
  List<String> runtimeViolations = const <String>[],
  List<String> runtimeWarnings = const <String>[],
}) {
  final buf = StringBuffer();
  final passed = summary.allPassed && runtimeViolations.isEmpty;
  final skipPart = summary.skippedCount > 0
      ? ', ${summary.skippedCount} skipped'
      : '';
  final counts =
      '${summary.passedCount} passed$skipPart across '
      '${summary.logicalSuiteCount} suites / ${summary.shardCount} shards';

  if (passed) {
    buf.writeln(
      reporter.renderCheckRow(
        CheckStatus.pass,
        'flutter-tests',
        detail: counts,
        elapsedMs: elapsedMs,
      ),
    );
    final outliers = <(String, int)>[
      for (final e in summary.suiteDurationsMs.entries) (e.key, e.value),
    ];
    if (outliers.isNotEmpty) {
      buf
        ..writeln()
        ..writeln(reporter.renderSlowOutliers(outliers, limit: 3));
    }
    if (runtimeWarnings.isNotEmpty) {
      buf.writeln();
      for (final w in runtimeWarnings) {
        final clean = w.replaceFirst(RegExp(r'^\[test-runtime\]\s*'), '');
        buf.writeln(
          reporter.style.paint(
            '  ${reporter.glyphs.warn}  $clean (parallel contention; CI enforces <= ${(maxSuiteRuntimeMs / 1000.0).toStringAsFixed(1)}s)',
            BistrePalette.warning,
          ),
        );
      }
    }
    buf
      ..writeln()
      ..write(
        reporter.renderVerdict(
          passed: true,
          title: 'flutter test shards passed',
          summary: counts,
          elapsedMs: elapsedMs,
        ),
      );
    return buf.toString();
  }

  buf
    ..writeln(
      reporter.renderBanner(
        'flutter test shards',
        subtitle: counts,
        meta:
            '${summary.failures.length + runtimeViolations.length} failure(s)',
      ),
    )
    ..writeln();
  for (final failure in summary.failures) {
    buf
      ..writeln(
        renderDiagnosticCard(
          flutterFailureToCard(failure),
          reporter.style,
          repoRoot: repoRoot,
        ),
      )
      ..writeln();
  }
  for (final rt in runtimeViolations) {
    buf
      ..writeln(
        renderDiagnosticCard(
          DiagnosticCardData(
            rule: 'test-runtime',
            message: rt.replaceFirst(RegExp(r'^\[test-runtime\]\s*'), ''),
            fixHint:
                'Keep every logical Flutter test suite <= ${(maxSuiteRuntimeMs / 1000.0).toStringAsFixed(1)}s.',
            reproCommand: 'just test-flutter',
          ),
          reporter.style,
          repoRoot: repoRoot,
        ),
      )
      ..writeln();
  }
  buf.write(
    reporter.renderVerdict(
      passed: false,
      title: 'flutter test shards failed',
      summary:
          '${summary.failedCount} failed, ${summary.passedCount} passed$skipPart'
          '${runtimeViolations.isEmpty ? '' : '; ${runtimeViolations.length} runtime budget breach(es)'}.',
      elapsedMs: elapsedMs,
      nextHint: summary.failures.isNotEmpty
          ? summary.failures.first.reproCommand
          : 'just test-flutter',
    ),
  );
  return buf.toString();
}
