import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Strict build-mode provenance attached to every `just perf` metric.
enum PerfBuildMode {
  releaseAot('[--release AOT]'),
  profileAot('[--profile AOT]'),
  layer1DartVm('[Layer 1 Dart VM]');

  const PerfBuildMode(this.tag);
  final String tag;
}

/// Refuses `--debug` binaries for cold-start, RAM, raster, or binary-size attribution.
void assertNotDebugBinary(
  String binaryPath, {
  required PerfBuildMode requiredMode,
}) {
  final normalized = binaryPath.replaceAll('\\', '/').toLowerCase();
  final segments = normalized.split('/');
  if (segments.contains('debug')) {
    throw StateError(
      'Refusing --debug binary "$binaryPath" for ${requiredMode.tag}; '
      'rebuild in ${requiredMode == PerfBuildMode.profileAot ? '--profile' : '--release'} mode.',
    );
  }
  if (requiredMode == PerfBuildMode.releaseAot &&
      !segments.contains('release') &&
      !segments.contains('release-daemon')) {
    throw StateError(
      'Binary "$binaryPath" is not a --release AOT artifact for ${requiredMode.tag}.',
    );
  }
  if (requiredMode == PerfBuildMode.profileAot &&
      !segments.contains('profile')) {
    throw StateError(
      'Binary "$binaryPath" is not a --profile AOT artifact for ${requiredMode.tag}.',
    );
  }
}

/// Process memory & thread snapshot across Windows (WS + Private Bytes) and Linux (VmRSS + RssAnon).
class ProcessMemorySnapshot {
  const ProcessMemorySnapshot({
    required this.workingSetBytes,
    this.privateBytes,
    this.threadCount,
  });

  final int workingSetBytes;
  final int? privateBytes;
  final int? threadCount;

  String describe() {
    final wsMb = (workingSetBytes / (1024 * 1024)).toStringAsFixed(1);
    final privPart = privateBytes == null
        ? ''
        : ', private=${(privateBytes! / (1024 * 1024)).toStringAsFixed(1)}MB ($privateBytes B)';
    final threadPart = threadCount == null ? '' : ', threads=$threadCount';
    return 'ws=${wsMb}MB ($workingSetBytes B)$privPart$threadPart';
  }
}

/// Exact release desktop binary and bundle sizes for Spec 11 attribution.
class DesktopArtifactSizes {
  const DesktopArtifactSizes({
    required this.daemonBytes,
    required this.ffiLibBytes,
    required this.releaseBundleBytes,
  });

  final int daemonBytes;
  final int? ffiLibBytes;
  final int releaseBundleBytes;
}

/// Parses Linux `/proc/<pid>/status` into Working Set (`VmRSS`), Private (`RssAnon`), and `Threads`.
ProcessMemorySnapshot? parseLinuxProcStatus(String statusText) {
  final rssKb = int.tryParse(
    RegExp(
          r'^VmRSS:\s*(\d+)\s*kB',
          multiLine: true,
        ).firstMatch(statusText)?.group(1) ??
        '',
  );
  if (rssKb == null || rssKb <= 0) return null;
  final anonKb = int.tryParse(
    RegExp(
          r'^RssAnon:\s*(\d+)\s*kB',
          multiLine: true,
        ).firstMatch(statusText)?.group(1) ??
        '',
  );
  final threads = int.tryParse(
    RegExp(
          r'^Threads:\s*(\d+)',
          multiLine: true,
        ).firstMatch(statusText)?.group(1) ??
        '',
  );
  return ProcessMemorySnapshot(
    workingSetBytes: rssKb * 1024,
    privateBytes: anonKb == null ? null : anonKb * 1024,
    threadCount: threads,
  );
}

/// Parses Windows CIM JSON (`WorkingSetSize`, `PrivatePageCount`, `PageFileUsage`, `ThreadCount`).
ProcessMemorySnapshot? parseWindowsProcessMemoryJson(String output) {
  final trimmed = output.trim();
  if (trimmed.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(trimmed);
  } on FormatException {
    return null;
  }
  final Map<String, dynamic>? obj = switch (decoded) {
    final Map<String, dynamic> map => map,
    final List<dynamic> list
        when list.isNotEmpty && list.first is Map<String, dynamic> =>
      list.first as Map<String, dynamic>,
    _ => null,
  };
  if (obj == null) return null;
  final ws = _asPositiveInt(obj['WorkingSetSize']);
  if (ws == null) return null;
  // Win32_Process.PrivatePageCount is exact bytes; PageFileUsage is KiB on Win32_Process.
  final privDirect = _asPositiveInt(obj['PrivatePageCount']);
  final pageFileKb = _asPositiveInt(obj['PageFileUsage']);
  final privBytes =
      privDirect ?? (pageFileKb == null ? null : pageFileKb * 1024);
  final threads = _asPositiveInt(obj['ThreadCount']);
  return ProcessMemorySnapshot(
    workingSetBytes: ws,
    privateBytes: privBytes,
    threadCount: threads,
  );
}

int? _asPositiveInt(Object? raw) {
  if (raw is int && raw > 0) return raw;
  if (raw is num && raw > 0) return raw.toInt();
  if (raw is String) {
    final parsed = int.tryParse(raw.trim());
    if (parsed != null && parsed > 0) return parsed;
  }
  return null;
}

ProcessResult _runPowerShell(String command) {
  try {
    return Process.runSync('pwsh', <String>[
      '-NoLogo',
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      command,
    ]);
  } on ProcessException {
    return Process.runSync('powershell.exe', <String>[
      '-NoLogo',
      '-NoProfile',
      '-Command',
      command,
    ]);
  }
}

/// Captures live Working Set, Private Bytes, and thread count for process [pid].
ProcessMemorySnapshot? captureProcessMemoryByPid(int pid) {
  if (Platform.isLinux) {
    try {
      return parseLinuxProcStatus(File('/proc/$pid/status').readAsStringSync());
    } on FileSystemException {
      return null;
    }
  }
  if (Platform.isWindows) {
    final cmd =
        'Get-CimInstance Win32_Process -Filter "ProcessId=$pid" | '
        'Select-Object -First 1 WorkingSetSize,PrivatePageCount,PageFileUsage,ThreadCount | '
        'ConvertTo-Json -Compress';
    final res = _runPowerShell(cmd);
    if (res.exitCode != 0) return null;
    return parseWindowsProcessMemoryJson('${res.stdout}');
  }
  return null;
}

/// Captures Working Set, Private Bytes, and thread count of `bistre-daemon` serving [dataDirPath].
ProcessMemorySnapshot? captureDaemonMemory(String dataDirPath) {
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
        return parseLinuxProcStatus(
          File('${entry.path}/status').readAsStringSync(),
        );
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }
  if (Platform.isWindows) {
    final normalized = dataDirPath.replaceAll('/', '\\');
    final escaped = normalized.replaceAll("'", "''");
    final cmd =
        "Get-CimInstance Win32_Process -Filter \"Name='bistre-daemon.exe'\" | "
        "Where-Object { \$_.CommandLine -like '*$escaped*' } | "
        'Select-Object -First 1 WorkingSetSize,PrivatePageCount,PageFileUsage,ThreadCount | '
        'ConvertTo-Json -Compress';
    final res = _runPowerShell(cmd);
    if (res.exitCode != 0) return null;
    return parseWindowsProcessMemoryJson('${res.stdout}');
  }
  return null;
}

/// Computes exact byte sizes of release desktop artifacts (`bistre-daemon`, `bistre_ffi`, bundle).
DesktopArtifactSizes? measureDesktopArtifacts(Directory repoRoot) {
  final daemon = File(
    '${repoRoot.path}/target/release/${Platform.isWindows ? 'bistre-daemon.exe' : 'bistre-daemon'}',
  );
  final ffiLib = File(
    '${repoRoot.path}/target/release/${Platform.isWindows ? 'bistre_ffi.dll' : 'libbistre_ffi.so'}',
  );
  final bundleDir = Directory(
    Platform.isWindows
        ? '${repoRoot.path}/apps/bistre_app/build/windows/x64/runner/Release'
        : '${repoRoot.path}/apps/bistre_app/build/linux/x64/release/bundle',
  );
  if (!daemon.existsSync() || !bundleDir.existsSync()) return null;
  var bundleBytes = 0;
  for (final entity in bundleDir.listSync(recursive: true)) {
    if (entity is File) {
      bundleBytes += entity.lengthSync();
    }
  }
  return DesktopArtifactSizes(
    daemonBytes: daemon.lengthSync(),
    ffiLibBytes: ffiLib.existsSync() ? ffiLib.lengthSync() : null,
    releaseBundleBytes: bundleBytes,
  );
}

/// Ordered startup micro-profile phase keys emitted by `main.dart` under `BISTRE_PERF_PROBE`.
const List<String> startupMicroProfileKeys = <String>[
  'run_app_ms',
  'first_frame_ms',
  'l10n_and_dir_ms',
  'engine_init_ms',
  'boot_snapshot_ms',
  'thread_activate_ms',
  'chat_ready_ms',
  'startup_build_p95_ms',
  'startup_raster_p95_ms',
  'build_p95_ms',
  'raster_p95_ms',
  'vsync_overhead_p95_ms',
  'idle_frames',
  'idle_frames_first_2s',
  'idle_frames_last_8s',
  'idle_last_frame_ms',
  'image_cache_bytes',
];

/// Formats present micro-profile phase keys in canonical boot order for stdout attribution.
String formatStartupMicroProfile(Map<String, String> probe) {
  final parts = <String>[
    for (final key in startupMicroProfileKeys)
      if (probe.containsKey(key)) '$key=${probe[key]}',
  ];
  return parts.join(' ');
}

/// Captured probe output and OS memory snapshots from one desktop `--release` run.
class DesktopRunCapture {
  const DesktopRunCapture({
    required this.probe,
    this.appFrame1Mem,
    this.appIdleMem,
    this.daemonIdleMem,
  });

  final Map<String, String> probe;
  final ProcessMemorySnapshot? appFrame1Mem;
  final ProcessMemorySnapshot? appIdleMem;
  final ProcessMemorySnapshot? daemonIdleMem;
}

/// Launches one `--release` desktop app pass, waits for first frame / idle RSS, and captures
/// OS Working Set + Private Bytes + thread count for both `bistre_app` and `bistre-daemon`.
Future<DesktopRunCapture> runSingleReleasePass({
  required File app,
  required Directory dataDir,
  required File probeFile,
  required bool captureIdle,
  required Map<String, String> Function(String) parseProbeFn,
  Map<String, String> extraEnv = const <String, String>{},
}) async {
  final proc = await Process.start(
    app.path,
    const <String>[],
    environment: <String, String>{
      'BISTRE_DATA_DIR': dataDir.path,
      'BISTRE_PERF_PROBE': probeFile.path,
      ...extraEnv,
    },
  );
  unawaited(proc.stdout.drain<void>());
  unawaited(proc.stderr.drain<void>());
  final waitFor = captureIdle ? 'idle_rss_bytes' : 'chat_ready_ms';
  final deadline = DateTime.now().add(const Duration(seconds: 40));
  var probe = const <String, String>{};
  ProcessMemorySnapshot? appFrame1Mem;
  ProcessMemorySnapshot? appIdleMem;
  ProcessMemorySnapshot? daemonIdleMem;
  try {
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (!probeFile.existsSync()) continue;
      probe = parseProbeFn(probeFile.readAsStringSync());
      if (captureIdle &&
          appFrame1Mem == null &&
          probe.containsKey('first_frame_ms')) {
        appFrame1Mem = captureProcessMemoryByPid(proc.pid);
      }
      if (probe.containsKey(waitFor)) {
        if (captureIdle) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          probe = parseProbeFn(probeFile.readAsStringSync());
          appIdleMem = captureProcessMemoryByPid(proc.pid);
          if (Platform.isLinux) printRssByMapping(proc.pid);
          daemonIdleMem = captureDaemonMemory(dataDir.path);
        }
        break;
      }
    }
  } finally {
    proc.kill();
    await proc.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () => -1,
    );
  }
  return DesktopRunCapture(
    probe: probe,
    appFrame1Mem: appFrame1Mem,
    appIdleMem: appIdleMem,
    daemonIdleMem: daemonIdleMem,
  );
}

/// Prints micro-profile phase breakdown and frame-1 / 10s-idle OS memory attribution.
void printReleaseAttribution(
  String rendererLabel,
  DesktopRunCapture cap,
  Directory dataDir,
) {
  final probe = cap.probe;
  final phases = formatStartupMicroProfile(probe);
  if (phases.isNotEmpty) {
    stdout.writeln('[$rendererLabel] startup micro-profile: $phases');
  }
  stdout.writeln(
    '[$rendererLabel] rss at first frame: ${probe['first_frame_rss_bytes']} bytes; '
    'after 10 s idle: ${probe['idle_rss_bytes']} bytes',
  );
  if (cap.appFrame1Mem != null) {
    stdout.writeln(
      '[$rendererLabel] bistre_app frame-1 OS mem: ${cap.appFrame1Mem!.describe()}',
    );
  }
  if (cap.appIdleMem != null) {
    stdout.writeln(
      '[$rendererLabel] bistre_app 10s-idle OS mem: ${cap.appIdleMem!.describe()}',
    );
  }
  if (cap.daemonIdleMem != null) {
    stdout.writeln(
      '[$rendererLabel] bistre-daemon 10s-idle OS mem: ${cap.daemonIdleMem!.describe()}',
    );
  }
  stdout.writeln(
    'data dir: ${dataDir.listSync().map((e) => '${e.uri.pathSegments.where((s) => s.isNotEmpty).last}=${e.statSync().size}').join(', ')}',
  );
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
