import 'dart:async';
import 'dart:io';

/// Spec 11 budgets checked by `just perf` (`budget`, `hard fail`).
const int desktopFirstFrameBudgetMs = 400;
const int desktopFirstFrameHardFailMs = 600;
const int androidColdStartBudgetMs = 650;
const int androidColdStartHardFailMs = 900;
const int idleRssBudgetBytes = 120 * 1024 * 1024;
const int idleRssHardFailBytes = 160 * 1024 * 1024;
const int daemonIdleRssBudgetBytes = 30 * 1024 * 1024;
const int daemonIdleRssHardFailBytes = 45 * 1024 * 1024;
const double streamFrameP95BudgetMs = 7.5;
const double streamFrameP95Budget60HzMs = 12;

/// Synthetic chats seeded into the scratch data directory.
const int perfSyntheticChats = 300;

/// Android application id launched by `--android`.
const String androidApplicationId = 'dev.bistre.app';

/// One measured metric with its budget verdict.
class PerfMetric {
  const PerfMetric(
    this.name,
    this.value,
    this.unit, {
    this.budget,
    this.hardFail,
  });

  final String name;
  final num value;
  final String unit;
  final num? budget;
  final num? hardFail;

  bool get overBudget => budget != null && value > budget!;
  bool get failed => hardFail != null && value > hardFail!;

  String describe() {
    final status = failed
        ? 'FAIL'
        : overBudget
        ? 'OVER'
        : 'OK  ';
    final b = budget == null ? '' : ' (budget $budget$unit)';
    return '$status $name: $value$unit$b';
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
  final sorted = [...values]..sort();
  return sorted[sorted.length ~/ 2];
}

/// Parses `TotalTime` from `am start -W` output.
int? parseAmStartTotalTime(String output) => int.tryParse(
  RegExp(r'TotalTime:\s*(\d+)').firstMatch(output)?.group(1) ?? '',
);

/// Parses `VmRSS: <kb> kB` from Linux `/proc/<pid>/status` into bytes.
int? parseProcVmRssBytes(String statusText) {
  final m = RegExp(
    r'^VmRSS:\s*(\d+)\s*kB',
    multiLine: true,
  ).firstMatch(statusText);
  final kb = int.tryParse(m?.group(1) ?? '');
  return kb == null ? null : kb * 1024;
}

/// Parses a Windows `WorkingSetSize` integer (bytes) from CIM/PowerShell stdout.
int? parseWindowsWorkingSetBytes(String output) {
  for (final line in output.split('\n')) {
    final v = int.tryParse(line.trim());
    if (v != null && v > 0) return v;
  }
  return null;
}

/// Captures resident memory (bytes) of the live `bistre-daemon` serving [dataDirPath].
int? captureDaemonRssBytes(String dataDirPath) {
  final needle = dataDirPath.toLowerCase().replaceAll('\\', '/');
  if (Platform.isLinux) {
    final proc = Directory('/proc');
    if (!proc.existsSync()) return null;
    for (final entry in proc.listSync().whereType<Directory>()) {
      final pidName = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (!RegExp(r'^\d+$').hasMatch(pidName)) continue;
      try {
        final cmdBytes = File('${entry.path}/cmdline').readAsBytesSync();
        final cmd = String.fromCharCodes(cmdBytes).replaceAll('\u0000', ' ');
        if (!cmd.contains('bistre-daemon') ||
            !cmd.toLowerCase().replaceAll('\\', '/').contains(needle)) {
          continue;
        }
        return parseProcVmRssBytes(
          File('${entry.path}/status').readAsStringSync(),
        );
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }
  if (Platform.isWindows) {
    final escaped = dataDirPath.replaceAll("'", "''");
    final cmd =
        "(Get-CimInstance Win32_Process -Filter \"Name='bistre-daemon.exe'\" | "
        "Where-Object { \$_.CommandLine -like '*$escaped*' } | "
        'Select-Object -First 1 -ExpandProperty WorkingSetSize)';
    ProcessResult res;
    try {
      res = Process.runSync('pwsh', <String>[
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        cmd,
      ]);
    } on ProcessException {
      res = Process.runSync('powershell.exe', <String>[
        '-NoLogo',
        '-NoProfile',
        '-Command',
        cmd,
      ]);
    }
    if (res.exitCode != 0) return null;
    return parseWindowsWorkingSetBytes('${res.stdout}');
  }
  return null;
}

/// Parses `TOTAL PSS` (KB) from `dumpsys meminfo` output.
int? parseDumpsysTotalPssKb(String output) {
  final m =
      RegExp(r'TOTAL PSS:\s*(\d+)').firstMatch(output) ??
      RegExp(r'^\s*TOTAL\s+(\d+)', multiLine: true).firstMatch(output);
  return int.tryParse(m?.group(1) ?? '');
}

/// Runs the streaming frame probe test and returns its metrics.
Future<List<PerfMetric>> runStreamingProbe(Directory repoRoot) async {
  final result = await Process.run(
    'flutter',
    <String>['test', 'test/perf/streaming_frame_probe_test.dart'],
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
    PerfMetric('stream_frame_p50 (UI thread, debug test VM)', p50, 'ms'),
    PerfMetric(
      'stream_frame_p95 vs 60 Hz (UI thread, debug test VM)',
      p95,
      'ms',
      budget: streamFrameP95Budget60HzMs,
    ),
    PerfMetric(
      'stream_frame_p95 vs 120 Hz (UI thread, debug test VM)',
      p95,
      'ms',
      budget: streamFrameP95BudgetMs,
    ),
    if (a11yP95 != null)
      PerfMetric(
        'stream_frame_p95 with screen reader (debug test VM)',
        a11yP95,
        'ms',
        budget: streamFrameP95Budget60HzMs,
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

/// Seeds a scratch data dir with synthetic chats via the release daemon, launches the release
/// app three times against it (median first frame / chat ready), and reads idle RSS once.
Future<List<PerfMetric>> runDesktopColdStart(
  Directory repoRoot, {
  bool rssHardFail = true,
}) async {
  final daemon = File(
    '${repoRoot.path}/target/release/${_exe('bistre-daemon')}',
  );
  final app = desktopReleaseApp(repoRoot);
  if (!daemon.existsSync() || !app.existsSync()) {
    throw StateError(
      'missing release binaries (${daemon.path}, ${app.path}); build once with '
      '`cargo build --release -p bistre-daemon` and `flutter build ${Platform.isWindows ? 'windows' : 'linux'} --release`.',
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
    num? idleRss;
    int? daemonIdleRss;
    int? idleFrames;
    for (var run = 0; run < 3; run++) {
      final probeFile = File('${scratch.path}/probe_$run.txt');
      final proc = await Process.start(
        app.path,
        const <String>[],
        environment: <String, String>{
          'BISTRE_DATA_DIR': dataDir.path,
          'BISTRE_PERF_PROBE': probeFile.path,
        },
      );
      unawaited(proc.stdout.drain<void>());
      unawaited(proc.stderr.drain<void>());
      final waitFor = run == 0 ? 'idle_rss_bytes' : 'chat_ready_ms';
      final deadline = DateTime.now().add(const Duration(seconds: 40));
      Map<String, String> probe = const <String, String>{};
      try {
        while (DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          if (probeFile.existsSync()) {
            probe = parseProbe(probeFile.readAsStringSync());
            if (probe.containsKey(waitFor)) {
              if (run == 0) {
                // Give trailing frame-timing lines written right after idle_rss_bytes a beat to flush.
                await Future<void>.delayed(const Duration(milliseconds: 100));
                probe = parseProbe(probeFile.readAsStringSync());
              }
              break;
            }
          }
        }
        if (run == 0) {
          stdout.writeln(
            'rss at first frame: ${probe['first_frame_rss_bytes']} bytes; after 10 s idle: ${probe['idle_rss_bytes']} bytes',
          );
          stdout.writeln('frames while idle: ${probe['idle_frames']}');
          if (probe.containsKey('vsync_overhead_p95_ms') ||
              probe.containsKey('build_p95_ms') ||
              probe.containsKey('raster_p95_ms')) {
            stdout.writeln(
              'startup frame timings: build_p95=${probe['build_p95_ms']}ms '
              'raster_p95=${probe['raster_p95_ms']}ms '
              'vsync_overhead_p95=${probe['vsync_overhead_p95_ms']}ms',
            );
          }
          if (Platform.isLinux) printRssByMapping(proc.pid);
          daemonIdleRss = captureDaemonRssBytes(dataDir.path);
          if (daemonIdleRss != null) {
            stdout.writeln('daemon idle rss after 10 s: $daemonIdleRss bytes');
          }
          stdout.writeln(
            'data dir: ${dataDir.listSync().map((e) => '${e.uri.pathSegments.where((s) => s.isNotEmpty).last}=${e.statSync().size}').join(', ')}',
          );
        }
      } finally {
        proc.kill();
        await proc.exitCode.timeout(
          const Duration(seconds: 10),
          onTimeout: () => -1,
        );
      }
      final ff = int.tryParse(probe['first_frame_ms'] ?? '');
      final cr = int.tryParse(probe['chat_ready_ms'] ?? '');
      if (ff == null || cr == null) {
        throw StateError('app probe incomplete on run $run: $probe');
      }
      firstFrames.add(ff);
      chatReady.add(cr);
      if (run == 0) {
        idleRss = int.tryParse(probe['idle_rss_bytes'] ?? '');
        idleFrames = int.tryParse(probe['idle_frames'] ?? '');
      }
    }
    return <PerfMetric>[
      PerfMetric(
        'desktop_first_frame (median of 3)',
        median(firstFrames),
        'ms',
        budget: desktopFirstFrameBudgetMs,
        hardFail: desktopFirstFrameHardFailMs,
      ),
      PerfMetric(
        'desktop_chat_ready_$perfSyntheticChats (median of 3)',
        median(chatReady),
        'ms',
      ),
      if (idleFrames != null)
        PerfMetric(
          'desktop_idle_frames_10s',
          idleFrames,
          ' frames',
          // Focused composer caret blinks at 2 Hz (~20 frames / 10 s); > 60 flags runaway tickers.
          budget: 24,
          hardFail: 60,
        ),
      if (idleRss != null)
        PerfMetric(
          'desktop_idle_rss_after_10s',
          idleRss ~/ (1024 * 1024),
          'MB',
          budget: idleRssBudgetBytes ~/ (1024 * 1024),
          hardFail: rssHardFail ? idleRssHardFailBytes ~/ (1024 * 1024) : null,
        ),
      if (daemonIdleRss != null)
        PerfMetric(
          'daemon_idle_rss_after_10s',
          daemonIdleRss ~/ (1024 * 1024),
          'MB',
          budget: daemonIdleRssBudgetBytes ~/ (1024 * 1024),
          hardFail: rssHardFail
              ? daemonIdleRssHardFailBytes ~/ (1024 * 1024)
              : null,
        ),
    ];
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

/// Prints the ten largest resident mappings of [pid] (`/proc/<pid>/smaps`, Rss summed per
/// pathname; anonymous memory as `[anon]`) so an RSS budget failure names its owner.
void printRssByMapping(int pid) {
  final List<String> lines;
  try {
    lines = File('/proc/$pid/smaps').readAsLinesSync();
  } on FileSystemException catch (e) {
    stderr.writeln('note: smaps unavailable for $pid: ${e.message}');
    return;
  }
  final header = RegExp(r'^[0-9a-f]+-[0-9a-f]+ \S+ \S+ \S+ \S+\s*(.*)$');
  final kb = <String, int>{};
  var current = '[anon]';
  for (final line in lines) {
    final h = header.firstMatch(line);
    if (h != null) {
      final name = h.group(1)!.trim();
      current = name.isEmpty ? '[anon]' : name;
      continue;
    }
    if (line.startsWith('Rss:')) {
      final v = int.tryParse(line.split(RegExp(r'\s+'))[1]);
      if (v != null) kb[current] = (kb[current] ?? 0) + v;
    }
  }
  final top = kb.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  stdout.writeln('RSS by mapping (top 10 of ${kb.length}):');
  for (final e in top.take(10)) {
    stdout.writeln(
      '  ${(e.value / 1024).toStringAsFixed(1).padLeft(7)} MB  ${e.key}',
    );
  }
  // Threads by name: each allocating thread gets its own glibc malloc arena (`[anon]`).
  final byName = <String, int>{};
  try {
    for (final t in Directory('/proc/$pid/task').listSync()) {
      final comm = File('${t.path}/comm').readAsStringSync().trim();
      final key = comm.replaceAll(RegExp(r'[0-9]+$'), '#');
      byName[key] = (byName[key] ?? 0) + 1;
    }
    final status = File('/proc/$pid/status')
        .readAsLinesSync()
        .where(
          (l) =>
              RegExp(r'^(VmRSS|RssAnon|RssFile|RssShmem|Threads):').hasMatch(l),
        )
        .map((l) => l.replaceAll(RegExp(r'\s+'), ' '));
    stdout.writeln('status: ${status.join('; ')}');
  } on FileSystemException catch (e) {
    stderr.writeln('note: task list unavailable for $pid: ${e.message}');
  }
  final threads = byName.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  stdout.writeln(
    'threads: ${threads.map((e) => '${e.key}x${e.value}').join(', ')}',
  );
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
    ),
    if (pssKb != null)
      PerfMetric(
        'android_total_pss_after_10s',
        pssKb ~/ 1024,
        'MB',
        budget: 110,
      ),
  ];
}
