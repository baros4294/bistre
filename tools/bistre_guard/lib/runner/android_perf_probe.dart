import 'dart:io';

import '../perf_runner.dart' show PerfMetric, median;
import 'perf_process_metrics.dart' show PerfBuildMode;

/// Spec 11 Android cold-start and 10 s idle PSS budgets (`budget`, `hard fail`).
const int androidColdStartBudgetMs = 650;
const int androidColdStartHardFailMs = 900;
const int androidTotalPssBudgetMb = 65;
const int androidTotalPssHardFailMb = 85;

/// Android application id launched by `--android`.
const String androidApplicationId = 'dev.bistre.app';

/// Parses `TotalTime` from `am start -W` output.
int? parseAmStartTotalTime(String output) => int.tryParse(
  RegExp(r'TotalTime:\s*(\d+)').firstMatch(output)?.group(1) ?? '',
);

/// Parses `TOTAL PSS` (KB) from `dumpsys meminfo` output.
int? parseDumpsysTotalPssKb(String output) {
  final m =
      RegExp(r'TOTAL PSS:\s*(\d+)').firstMatch(output) ??
      RegExp(r'^\s*TOTAL\s+(\d+)', multiLine: true).firstMatch(output);
  return int.tryParse(m?.group(1) ?? '');
}

/// Formats a machine-readable attribution line for Android cold start and `TOTAL PSS`.
String formatAndroidPerfSummary({
  required List<int> coldStartRunsMs,
  required int medianColdStartMs,
  required int totalPssKb,
}) {
  final pssMib = (totalPssKb / 1024).toStringAsFixed(2);
  return '[--release AOT] android_perf: runs_ms=[${coldStartRunsMs.join(',')}] '
      'median_total_time_ms=$medianColdStartMs '
      'total_pss_kb=$totalPssKb total_pss_mib=$pssMib';
}

/// Builds Spec 11 Android metrics from measured cold-start `TotalTime` (ms) and `TOTAL PSS` (KB).
List<PerfMetric> buildAndroidPerfMetrics({
  required int coldStartMs,
  required int totalPssKb,
  bool hardFail = true,
}) => <PerfMetric>[
  PerfMetric(
    'android_cold_start_total_time',
    coldStartMs,
    'ms',
    budget: androidColdStartBudgetMs,
    hardFail: hardFail ? androidColdStartHardFailMs : null,
    mode: PerfBuildMode.releaseAot,
  ),
  PerfMetric(
    'android_total_pss_after_10s',
    (totalPssKb / 1024).round(),
    'MB',
    budget: androidTotalPssBudgetMb,
    hardFail: hardFail ? androidTotalPssHardFailMb : null,
    mode: PerfBuildMode.releaseAot,
  ),
];

/// Android cold start (`am start -W`) and PSS (`dumpsys meminfo`) on an installed APK.
Future<List<PerfMetric>> runAndroidProbe({
  String packageName = androidApplicationId,
  bool hardFail = true,
  int runs = 3,
  Duration settleDelay = const Duration(seconds: 10),
}) async {
  final runCount = runs < 1 ? 1 : runs;
  final totals = <int>[];
  for (var i = 0; i < runCount; i++) {
    final start = await Process.run('adb', <String>[
      'shell',
      'am',
      'start',
      '-W',
      '-S',
      '-n',
      '$packageName/dev.bistre.bistre_app.MainActivity',
    ]);
    final total = parseAmStartTotalTime('${start.stdout}');
    if (start.exitCode != 0 || total == null || total <= 0) {
      throw StateError(
        'adb am start failed on run ${i + 1}/$runCount: ${start.stdout}${start.stderr}',
      );
    }
    totals.add(total);
  }
  await Future<void>.delayed(settleDelay);
  final mem = await Process.run('adb', <String>[
    'shell',
    'dumpsys',
    'meminfo',
    packageName,
  ]);
  final pssKb = parseDumpsysTotalPssKb('${mem.stdout}');
  if (mem.exitCode != 0 || pssKb == null || pssKb <= 0) {
    throw StateError(
      'adb dumpsys meminfo failed or missing TOTAL PSS: ${mem.stdout}${mem.stderr}',
    );
  }
  final medianMs = median(totals).round();
  stdout.writeln(
    formatAndroidPerfSummary(
      coldStartRunsMs: totals,
      medianColdStartMs: medianMs,
      totalPssKb: pssKb,
    ),
  );
  return buildAndroidPerfMetrics(
    coldStartMs: medianMs,
    totalPssKb: pssKb,
    hardFail: hardFail,
  );
}
