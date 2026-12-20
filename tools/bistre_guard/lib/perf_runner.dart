import 'dart:io';

import 'runner/perf_process_metrics.dart';

export 'runner/perf_process_metrics.dart'
    show
        DesktopArtifactSizes,
        DesktopRunCapture,
        PerfBuildMode,
        ProcessMemorySnapshot,
        assertNotDebugBinary,
        captureDaemonMemory,
        captureProcessMemoryByPid,
        formatStartupMicroProfile,
        measureDesktopArtifacts,
        parseLinuxProcStatus,
        parseWindowsProcessMemoryJson,
        printRssByMapping,
        startupMicroProfileKeys;

/// Spec 11 budgets checked by `just perf` (`budget`, `hard fail`).
const int desktopFirstFrameBudgetMs = 400;
const int desktopFirstFrameHardFailMs = 600;
const int androidColdStartBudgetMs = 650;
const int androidColdStartHardFailMs = 900;
const int idleRssBudgetBytes = 120 * 1024 * 1024;
const int idleRssHardFailBytes = 160 * 1024 * 1024;
const int daemonIdleRssBudgetBytes = 24 * 1024 * 1024;
const int daemonIdleRssHardFailBytes = 32 * 1024 * 1024;
const int desktopDaemonBudgetKib = 14336;
const int desktopFfiLibBudgetKib = 2252;
const int desktopBundleBudgetMb = 33;
const double streamFrameP95BudgetMs = 7.5;
const double streamFrameP95Budget60HzMs = 12;

/// Synthetic chats seeded into the scratch data directory.
const int perfSyntheticChats = 300;

/// Android application id launched by `--android`.
const String androidApplicationId = 'dev.bistre.app';

/// One measured metric with its build-mode tag and budget verdict.
class PerfMetric {
  const PerfMetric(
    this.name,
    this.value,
    this.unit, {
    this.budget,
    this.hardFail,
    this.mode,
  });

  final String name;
  final num value;
  final String unit;
  final num? budget;
  final num? hardFail;
  final PerfBuildMode? mode;

  bool get overBudget => budget != null && value > budget!;
  bool get failed => hardFail != null && value > hardFail!;

  String get taggedName => mode == null ? name : '${mode!.tag} $name';

  String describe() {
    final status = failed
        ? 'FAIL'
        : overBudget
        ? 'OVER'
        : 'OK  ';
    final b = budget == null ? '' : ' (budget $budget$unit)';
    return '$status $taggedName: $value$unit$b';
  }
}

/// Parses `key=value` pairs from probe text (`[BISTRE_PERF] a=1 b=2` or one pair per line).
Map<String, String> parseProbe(String text) {
  final out = <String, String>{};
  for (final m in RegExp(r'([a-z0-9_]+)=([0-9.]+)').allMatches(text)) {
    out[m.group(1)!] = m.group(2)!;
  }
  return out;
}

/// Median of a non-empty list.
num median(List<num> values) {
  final sorted = <num>[...values]..sort();
  return sorted[sorted.length ~/ 2];
}

/// Parses `TotalTime` from `am start -W` output.
int? parseAmStartTotalTime(String output) => int.tryParse(
  RegExp(r'TotalTime:\s*(\d+)').firstMatch(output)?.group(1) ?? '',
);

/// Parses `VmRSS: <kb> kB` from Linux `/proc/<pid>/status` into bytes.
int? parseProcVmRssBytes(String statusText) =>
    parseLinuxProcStatus(statusText)?.workingSetBytes;

/// Parses a Windows `WorkingSetSize` integer (bytes) from CIM/PowerShell stdout.
int? parseWindowsWorkingSetBytes(String output) {
  for (final line in output.split('\n')) {
    final v = int.tryParse(line.trim());
    if (v != null && v > 0) return v;
  }
  return null;
}

/// Captures resident memory (bytes) of the live `bistre-daemon` serving [dataDirPath].
int? captureDaemonRssBytes(String dataDirPath) =>
    captureDaemonMemory(dataDirPath)?.workingSetBytes;

/// Parses `TOTAL PSS` (KB) from `dumpsys meminfo` output.
int? parseDumpsysTotalPssKb(String output) {
  final m =
      RegExp(r'TOTAL PSS:\s*(\d+)').firstMatch(output) ??
      RegExp(r'^\s*TOTAL\s+(\d+)', multiLine: true).firstMatch(output);
  return int.tryParse(m?.group(1) ?? '');
}

/// Runs the Layer 1 Dart VM streaming frame probe test and returns its tagged metrics.
Future<List<PerfMetric>> runStreamingProbe(Directory repoRoot) async {
  final result = await Process.run(
    'flutter',
    const <String>['test', 'test/perf/streaming_frame_probe_test.dart'],
    workingDirectory: '${repoRoot.path}/apps/bistre_app',
    runInShell: Platform.isWindows,
  );
  final probe = parseProbe(
    '${result.stdout}'
        .split('\n')
        .where((l) => l.contains('[BISTRE_PERF]'))
        .join(' '),
  );
  final p50 = double.tryParse(probe['stream_frame_p50_ms'] ?? '');
  final p95 = double.tryParse(probe['stream_frame_p95_ms'] ?? '');
  if (result.exitCode != 0 || p50 == null || p95 == null) {
    throw StateError(
      'streaming probe failed:\n${result.stdout}\n${result.stderr}',
    );
  }
  final a11yP95 = double.tryParse(probe['stream_a11y_frame_p95_ms'] ?? '');
  return <PerfMetric>[
    PerfMetric(
      'stream_frame_p50 (UI thread)',
      p50,
      'ms',
      mode: PerfBuildMode.layer1DartVm,
    ),
    PerfMetric(
      'stream_frame_p95 vs 60 Hz (UI thread)',
      p95,
      'ms',
      budget: streamFrameP95Budget60HzMs,
      mode: PerfBuildMode.layer1DartVm,
    ),
    PerfMetric(
      'stream_frame_p95 vs 120 Hz (UI thread)',
      p95,
      'ms',
      budget: streamFrameP95BudgetMs,
      mode: PerfBuildMode.layer1DartVm,
    ),
    if (a11yP95 != null)
      PerfMetric(
        'stream_frame_p95 with screen reader',
        a11yP95,
        'ms',
        budget: streamFrameP95Budget60HzMs,
        mode: PerfBuildMode.layer1DartVm,
      ),
  ];
}

String _exe(String base) => Platform.isWindows ? '$base.exe' : base;

/// Release desktop app binary built by `flutter build windows|linux --release`.
File desktopReleaseApp(Directory repoRoot) => Platform.isWindows
    ? File(
        '${repoRoot.path}/apps/bistre_app/build/windows/x64/runner/Release/bistre_app.exe',
      )
    : File(
        '${repoRoot.path}/apps/bistre_app/build/linux/x64/release/bundle/bistre_app',
      );

/// Seeds a scratch data dir with synthetic chats via the release daemon, launches the `--release`
/// AOT app three times (median first frame / chat ready), attributes micro-profile phases & OS
/// Working Set + Private Bytes, and optionally runs a `BISTRE_IMPELLER=off` Skia comparison pass.
Future<List<PerfMetric>> runDesktopColdStart(
  Directory repoRoot, {
  bool rssHardFail = true,
  bool compareSkia = false,
}) async {
  final daemon = File(
    '${repoRoot.path}/target/release/${_exe('bistre-daemon')}',
  );
  final app = desktopReleaseApp(repoRoot);
  assertNotDebugBinary(daemon.path, requiredMode: PerfBuildMode.releaseAot);
  assertNotDebugBinary(app.path, requiredMode: PerfBuildMode.releaseAot);
  if (!daemon.existsSync() || !app.existsSync()) {
    throw StateError(
      'missing --release AOT binaries (${daemon.path}, ${app.path}); build once with '
      '`just build-desktop-rust --release` and `flutter build ${Platform.isWindows ? 'windows' : 'linux'} --release`.',
    );
  }
  final artifacts = measureDesktopArtifacts(repoRoot);
  if (artifacts != null) {
    stdout.writeln(
      '[--release AOT] artifacts: bistre-daemon=${artifacts.daemonBytes} B '
      '(${(artifacts.daemonBytes / (1024 * 1024)).toStringAsFixed(2)} MiB), '
      'bistre_ffi=${artifacts.ffiLibBytes ?? 0} B, '
      'release_bundle=${artifacts.releaseBundleBytes} B '
      '(${(artifacts.releaseBundleBytes / (1024 * 1024)).toStringAsFixed(2)} MiB)',
    );
  }
  final scratch = Directory.systemTemp.createTempSync('bistre_perf_');
  try {
    final dataDir = Directory('${scratch.path}/data')..createSync();
    final seed = await Process.run(daemon.path, <String>[
      '--seed-synthetic',
      '$perfSyntheticChats',
      '--data-dir',
      dataDir.path,
    ]);
    if (seed.exitCode != 0) {
      throw StateError('synthetic seed failed: ${seed.stderr}');
    }
    final firstFrames = <num>[];
    final chatReady = <num>[];
    DesktopRunCapture? run0;
    for (var run = 0; run < 3; run++) {
      final cap = await runSingleReleasePass(
        app: app,
        dataDir: dataDir,
        probeFile: File('${scratch.path}/probe_$run.txt'),
        captureIdle: run == 0,
        parseProbeFn: parseProbe,
      );
      final ff = int.tryParse(cap.probe['first_frame_ms'] ?? '');
      final cr = int.tryParse(cap.probe['chat_ready_ms'] ?? '');
      if (ff == null || cr == null) {
        throw StateError('app probe incomplete on run $run: ${cap.probe}');
      }
      firstFrames.add(ff);
      chatReady.add(cr);
      if (run == 0) {
        run0 = cap;
        printReleaseAttribution('Impeller', cap, dataDir);
      }
    }

    final metrics = _buildReleaseMetrics(
      firstFrames: firstFrames,
      chatReady: chatReady,
      run0: run0!,
      artifacts: artifacts,
      rssHardFail: rssHardFail,
    );

    if (compareSkia) {
      final skiaCap = await runSingleReleasePass(
        app: app,
        dataDir: dataDir,
        probeFile: File('${scratch.path}/probe_skia.txt'),
        captureIdle: true,
        parseProbeFn: parseProbe,
        extraEnv: const <String, String>{'BISTRE_IMPELLER': 'off'},
      );
      printReleaseAttribution('Skia (BISTRE_IMPELLER=off)', skiaCap, dataDir);
      final skiaFf = int.tryParse(skiaCap.probe['first_frame_ms'] ?? '');
      final skiaWs =
          skiaCap.appIdleMem?.workingSetBytes ??
          int.tryParse(skiaCap.probe['idle_rss_bytes'] ?? '');
      final skiaPriv = skiaCap.appIdleMem?.privateBytes;
      if (skiaFf != null) {
        metrics.add(
          PerfMetric(
            'desktop_skia_first_frame',
            skiaFf,
            'ms',
            mode: PerfBuildMode.releaseAot,
          ),
        );
      }
      if (skiaWs != null) {
        metrics.add(
          PerfMetric(
            'desktop_skia_idle_ws_after_10s',
            skiaWs ~/ (1024 * 1024),
            'MB',
            mode: PerfBuildMode.releaseAot,
          ),
        );
      }
      if (skiaPriv != null) {
        metrics.add(
          PerfMetric(
            'desktop_skia_idle_private_after_10s',
            skiaPriv ~/ (1024 * 1024),
            'MB',
            mode: PerfBuildMode.releaseAot,
          ),
        );
      }
    }
    return metrics;
  } finally {
    try {
      await Process.run(daemon.path, <String>[
        '--stop',
        '--data-dir',
        '${scratch.path}/data',
      ]);
    } on ProcessException {
      stderr.writeln('note: could not invoke bistre-daemon --stop');
    }
    try {
      scratch.deleteSync(recursive: true);
    } on FileSystemException {
      stderr.writeln('note: could not remove ${scratch.path}');
    }
  }
}

List<PerfMetric> _buildReleaseMetrics({
  required List<num> firstFrames,
  required List<num> chatReady,
  required DesktopRunCapture run0,
  required DesktopArtifactSizes? artifacts,
  required bool rssHardFail,
}) {
  final idleRss =
      run0.appIdleMem?.workingSetBytes ??
      int.tryParse(run0.probe['idle_rss_bytes'] ?? '');
  final idlePrivate = run0.appIdleMem?.privateBytes;
  final daemonWs = run0.daemonIdleMem?.workingSetBytes;
  final daemonPrivate = run0.daemonIdleMem?.privateBytes;
  final idleFrames = int.tryParse(run0.probe['idle_frames'] ?? '');
  final idleFramesLast8s = int.tryParse(
    run0.probe['idle_frames_last_8s'] ?? '',
  );
  return <PerfMetric>[
    PerfMetric(
      'desktop_first_frame (median of 3)',
      median(firstFrames),
      'ms',
      budget: desktopFirstFrameBudgetMs,
      hardFail: desktopFirstFrameHardFailMs,
      mode: PerfBuildMode.releaseAot,
    ),
    PerfMetric(
      'desktop_chat_ready_$perfSyntheticChats (median of 3)',
      median(chatReady),
      'ms',
      mode: PerfBuildMode.releaseAot,
    ),
    if (idleFrames != null)
      PerfMetric(
        'desktop_idle_frames_10s',
        idleFrames,
        ' frames',
        budget: 24,
        hardFail: 60,
        mode: PerfBuildMode.releaseAot,
      ),
    if (idleFramesLast8s != null)
      PerfMetric(
        'desktop_idle_frames_last_8s (settled)',
        idleFramesLast8s,
        ' frames',
        budget: 2,
        hardFail: 12,
        mode: PerfBuildMode.releaseAot,
      ),
    if (idleRss != null)
      PerfMetric(
        'desktop_idle_rss_after_10s',
        idleRss ~/ (1024 * 1024),
        'MB',
        budget: idleRssBudgetBytes ~/ (1024 * 1024),
        hardFail: rssHardFail ? idleRssHardFailBytes ~/ (1024 * 1024) : null,
        mode: PerfBuildMode.releaseAot,
      ),
    if (idlePrivate != null)
      PerfMetric(
        'desktop_idle_private_after_10s',
        idlePrivate ~/ (1024 * 1024),
        'MB',
        mode: PerfBuildMode.releaseAot,
      ),
    if (daemonWs != null)
      PerfMetric(
        'daemon_idle_rss_after_10s',
        daemonWs ~/ (1024 * 1024),
        'MB',
        budget: daemonIdleRssBudgetBytes ~/ (1024 * 1024),
        hardFail: rssHardFail
            ? daemonIdleRssHardFailBytes ~/ (1024 * 1024)
            : null,
        mode: PerfBuildMode.releaseAot,
      ),
    if (daemonPrivate != null)
      PerfMetric(
        'daemon_idle_private_after_10s',
        daemonPrivate ~/ (1024 * 1024),
        'MB',
        mode: PerfBuildMode.releaseAot,
      ),
    if (artifacts != null) ...<PerfMetric>[
      PerfMetric(
        'binary_bistre_daemon',
        artifacts.daemonBytes ~/ 1024,
        'KiB',
        budget: desktopDaemonBudgetKib,
        hardFail: 16384,
        mode: PerfBuildMode.releaseAot,
      ),
      if (artifacts.ffiLibBytes != null)
        PerfMetric(
          'binary_bistre_ffi',
          artifacts.ffiLibBytes! ~/ 1024,
          'KiB',
          budget: desktopFfiLibBudgetKib,
          hardFail: 2560,
          mode: PerfBuildMode.releaseAot,
        ),
      PerfMetric(
        'release_bundle_size',
        artifacts.releaseBundleBytes ~/ (1024 * 1024),
        'MB',
        budget: desktopBundleBudgetMb,
        mode: PerfBuildMode.releaseAot,
      ),
    ],
  ];
}

/// Android cold start (`am start -W`) and PSS (`dumpsys meminfo`) on an installed APK.
Future<List<PerfMetric>> runAndroidProbe({
  String packageName = androidApplicationId,
}) async {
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
  if (start.exitCode != 0 || total == null) {
    throw StateError('adb am start failed: ${start.stdout}${start.stderr}');
  }
  await Future<void>.delayed(const Duration(seconds: 10));
  final mem = await Process.run('adb', <String>[
    'shell',
    'dumpsys',
    'meminfo',
    packageName,
  ]);
  final pssKb = parseDumpsysTotalPssKb('${mem.stdout}');
  return <PerfMetric>[
    PerfMetric(
      'android_cold_start_total_time',
      total,
      'ms',
      budget: androidColdStartBudgetMs,
      hardFail: androidColdStartHardFailMs,
      mode: PerfBuildMode.releaseAot,
    ),
    if (pssKb != null)
      PerfMetric(
        'android_total_pss_after_10s',
        pssKb ~/ 1024,
        'MB',
        budget: 110,
        mode: PerfBuildMode.releaseAot,
      ),
  ];
}
