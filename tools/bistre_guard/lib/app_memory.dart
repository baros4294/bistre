import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'perf_runner.dart';

/// App-owned idle memory budget (Spec 11 §1): the Dart main isolate's heap capacity plus
/// external memory, read over the VM service of a `--profile` AOT build after 10 s idle.
const int appOwnedBudgetBytes = 35 * 1024 * 1024;
const int appOwnedHardFailBytes = 50 * 1024 * 1024;
const double liveStreamFrameP99HardFailMs = 16.0;

/// Profile bundle produced by `flutter build <windows|linux> --profile`.
File desktopProfileApp(Directory repoRoot) => Platform.isWindows
    ? File(
        '${repoRoot.path}/apps/bistre_app/build/windows/x64/runner/Profile/bistre_app.exe',
      )
    : File(
        '${repoRoot.path}/apps/bistre_app/build/linux/x64/profile/bundle/bistre_app',
      );

/// Dart main-isolate VM Service `getMemoryUsage` snapshot.
class IsolateMemorySnapshot {
  const IsolateMemorySnapshot({
    required this.heapUsageBytes,
    required this.heapCapacityBytes,
    required this.externalUsageBytes,
  });

  final int heapUsageBytes;
  final int heapCapacityBytes;
  final int externalUsageBytes;

  int get ownedTotalBytes => heapCapacityBytes + externalUsageBytes;

  String describe() =>
      'heapUsed=${_mb(heapUsageBytes)}MB, '
      'heapCap=${_mb(heapCapacityBytes)}MB, '
      'external=${_mb(externalUsageBytes)}MB, '
      'owned=${_mb(ownedTotalBytes)}MB';

  static String _mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);
}

/// Formats Frame-1 vs 10s-idle Dart-vs-OS delta attribution for `--profile AOT` runs.
String formatMemoryDeltaAttribution({
  required IsolateMemorySnapshot? frame1Dart,
  required IsolateMemorySnapshot idleDart,
  required ProcessMemorySnapshot? frame1Os,
  required ProcessMemorySnapshot? idleOs,
}) {
  final buf = StringBuffer();
  if (frame1Dart != null) {
    buf.writeln(
      '[--profile AOT] frame-1 Dart isolate: ${frame1Dart.describe()}',
    );
  }
  buf.writeln('[--profile AOT] 10s-idle Dart isolate: ${idleDart.describe()}');
  if (frame1Os != null) {
    buf.writeln('[--profile AOT] frame-1 OS process: ${frame1Os.describe()}');
  }
  if (idleOs != null) {
    buf.writeln('[--profile AOT] 10s-idle OS process: ${idleOs.describe()}');
  }
  if (frame1Dart != null) {
    final dartDelta = idleDart.ownedTotalBytes - frame1Dart.ownedTotalBytes;
    buf.write(
      '[--profile AOT] frame-1 -> 10s delta: '
      'dart_owned=${_signedMb(dartDelta)}MB',
    );
    if (frame1Os != null && idleOs != null) {
      final wsDelta = idleOs.workingSetBytes - frame1Os.workingSetBytes;
      buf.write(', os_ws=${_signedMb(wsDelta)}MB');
      if (frame1Os.privateBytes != null && idleOs.privateBytes != null) {
        final privDelta = idleOs.privateBytes! - frame1Os.privateBytes!;
        final nonDartDelta = privDelta - dartDelta;
        buf.write(
          ', os_private=${_signedMb(privDelta)}MB, '
          'non_dart_private=${_signedMb(nonDartDelta)}MB',
        );
      }
    }
    buf.writeln();
  }
  return buf.toString().trimRight();
}

String _signedMb(int bytes) {
  final val = bytes / (1024 * 1024);
  final prefix = val >= 0 ? '+' : '';
  return '$prefix${val.toStringAsFixed(1)}';
}

/// Parses `live_stream_build_p50/p95/p99_ms` and `live_stream_raster_p50/p95/p99_ms` keys.
List<PerfMetric> parseLiveStreamProbeMetrics(Map<String, String> probe) {
  final out = <PerfMetric>[];
  const specs = <(String, String, double?, double?)>[
    ('live_stream_build_p50_ms', 'live_stream_build_p50', null, null),
    (
      'live_stream_build_p95_ms',
      'live_stream_build_p95',
      streamFrameP95BudgetMs,
      null,
    ),
    (
      'live_stream_build_p99_ms',
      'live_stream_build_p99',
      streamFrameP95Budget60HzMs,
      liveStreamFrameP99HardFailMs,
    ),
    ('live_stream_raster_p50_ms', 'live_stream_raster_p50', null, null),
    (
      'live_stream_raster_p95_ms',
      'live_stream_raster_p95',
      streamFrameP95BudgetMs,
      null,
    ),
    (
      'live_stream_raster_p99_ms',
      'live_stream_raster_p99',
      streamFrameP95Budget60HzMs,
      liveStreamFrameP99HardFailMs,
    ),
  ];
  for (final (key, label, budget, hardFail) in specs) {
    final val = double.tryParse(probe[key] ?? '');
    if (val != null) {
      out.add(
        PerfMetric(
          label,
          val,
          'ms',
          budget: budget,
          hardFail: hardFail,
          mode: PerfBuildMode.profileAot,
        ),
      );
    }
  }
  return out;
}

final RegExp _vmServiceUri = RegExp(r'(http://127\.0\.0\.1:\d+/[^\s/]+=/)');

/// Captures Frame-1 and 10s-idle Dart VM Service memory + OS Working Set/Private Bytes on the
/// `--profile` AOT desktop binary, and optionally runs the live streaming GPU probe.
Future<List<PerfMetric>> runAppOwnedMemory(
  Directory repoRoot, {
  bool includeLiveStreamProbe = true,
}) async {
  final app = desktopProfileApp(repoRoot);
  final daemon = File(
    '${repoRoot.path}/target/release/${Platform.isWindows ? 'bistre-daemon.exe' : 'bistre-daemon'}',
  );
  assertNotDebugBinary(app.path, requiredMode: PerfBuildMode.profileAot);
  assertNotDebugBinary(daemon.path, requiredMode: PerfBuildMode.releaseAot);
  if (!app.existsSync() || !daemon.existsSync()) {
    throw StateError(
      'app-owned memory needs `flutter build ${Platform.isWindows ? 'windows' : 'linux'} --profile` '
      'and `just build-desktop-rust --release`.',
    );
  }
  final scratch = Directory.systemTemp.createTempSync('bistre_app_mem_');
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

    final metrics = await _runTwoPointProfileMemoryPass(
      app: app,
      dataDir: dataDir,
      probeFile: File('${scratch.path}/probe.txt'),
    );
    if (includeLiveStreamProbe) {
      final streamMetrics = await _runLiveStreamProfilePass(
        app: app,
        dataDir: dataDir,
        probeFile: File('${scratch.path}/stream_probe.txt'),
      );
      metrics.addAll(streamMetrics);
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

Future<List<PerfMetric>> _runTwoPointProfileMemoryPass({
  required File app,
  required Directory dataDir,
  required File probeFile,
}) async {
  Process? proc;
  StreamSubscription<String>? stdoutSub;
  StreamSubscription<String>? stderrSub;
  try {
    proc = await Process.start(
      app.path,
      const <String>[],
      environment: <String, String>{
        'BISTRE_DATA_DIR': dataDir.path,
        'BISTRE_PERF_PROBE': probeFile.path,
      },
    );
    final uri = Completer<String>();
    void scan(String chunk) {
      final m = _vmServiceUri.firstMatch(chunk);
      if (m != null && !uri.isCompleted) uri.complete(m.group(1));
    }

    stdoutSub = proc.stdout.transform(utf8.decoder).listen(scan);
    stderrSub = proc.stderr.transform(utf8.decoder).listen(scan);
    final httpUri = await uri.future.timeout(
      const Duration(seconds: 40),
      onTimeout: () =>
          throw StateError('profile app printed no VM service URI'),
    );
    final wsUri = '${httpUri.replaceFirst('http', 'ws')}ws';

    // Frame-1 snapshot as soon as first_frame_ms lands in probeFile.
    IsolateMemorySnapshot? frame1Dart;
    ProcessMemorySnapshot? frame1Os;
    final frame1Deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(frame1Deadline)) {
      if (probeFile.existsSync() &&
          parseProbe(probeFile.readAsStringSync())
              .containsKey('first_frame_ms')) {
        frame1Dart = await _mainIsolateMemory(wsUri);
        frame1Os = captureProcessMemoryByPid(proc.pid);
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    // Wait for the 10 s idle checkpoint (or fall back to 12 s after VM service connect).
    final idleDeadline = DateTime.now().add(const Duration(seconds: 25));
    while (DateTime.now().isBefore(idleDeadline)) {
      if (probeFile.existsSync() &&
          parseProbe(probeFile.readAsStringSync())
              .containsKey('idle_rss_bytes')) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    final idleDart = await _mainIsolateMemory(wsUri);
    final idleOs = captureProcessMemoryByPid(proc.pid);
    final daemonOs = captureDaemonMemory(dataDir.path);
    stdout.writeln(
      formatMemoryDeltaAttribution(
        frame1Dart: frame1Dart,
        idleDart: idleDart,
        frame1Os: frame1Os,
        idleOs: idleOs,
      ),
    );
    if (daemonOs != null) {
      stdout.writeln(
        '[--profile AOT] 10s-idle bistre-daemon OS mem: ${daemonOs.describe()}',
      );
    }

    return <PerfMetric>[
      if (frame1Dart != null)
        PerfMetric(
          'gui_app_owned_memory_frame1 (Dart heap + external)',
          frame1Dart.ownedTotalBytes ~/ (1024 * 1024),
          'MB',
          mode: PerfBuildMode.profileAot,
        ),
      PerfMetric(
        'gui_app_owned_memory (Dart heap + external, 10s idle)',
        idleDart.ownedTotalBytes ~/ (1024 * 1024),
        'MB',
        budget: appOwnedBudgetBytes ~/ (1024 * 1024),
        hardFail: appOwnedHardFailBytes ~/ (1024 * 1024),
        mode: PerfBuildMode.profileAot,
      ),
      PerfMetric(
        'gui_dart_heap_usage_10s',
        idleDart.heapUsageBytes ~/ (1024 * 1024),
        'MB',
        mode: PerfBuildMode.profileAot,
      ),
      PerfMetric(
        'gui_dart_external_usage_10s',
        idleDart.externalUsageBytes ~/ (1024 * 1024),
        'MB',
        mode: PerfBuildMode.profileAot,
      ),
      if (idleOs?.privateBytes != null)
        PerfMetric(
          'gui_profile_os_private_10s',
          idleOs!.privateBytes! ~/ (1024 * 1024),
          'MB',
          mode: PerfBuildMode.profileAot,
        ),
    ];
  } finally {
    await stdoutSub?.cancel();
    await stderrSub?.cancel();
    proc?.kill();
    await proc?.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () => -1,
    );
  }
}

Future<List<PerfMetric>> _runLiveStreamProfilePass({
  required File app,
  required Directory dataDir,
  required File probeFile,
}) async {
  final proc = await Process.start(
    app.path,
    const <String>[],
    environment: <String, String>{
      'BISTRE_DATA_DIR': dataDir.path,
      'BISTRE_PERF_PROBE': probeFile.path,
      'BISTRE_PERF_STREAM_PROBE': '1',
      // Measure true GPU raster cost without 60 Hz swap-interval VBlank sleep inside eglSwapBuffers.
      'BISTRE_WIN_VSYNC': 'stable',
    },
  );
  unawaited(proc.stdout.drain<void>());
  unawaited(proc.stderr.drain<void>());
  var probe = const <String, String>{};
  final deadline = DateTime.now().add(const Duration(seconds: 40));
  try {
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (!probeFile.existsSync()) continue;
      probe = parseProbe(probeFile.readAsStringSync());
      if (probe.containsKey('live_stream_raster_p99_ms') ||
          probe.containsKey('live_stream_build_p99_ms')) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        probe = parseProbe(probeFile.readAsStringSync());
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
  final parsed = parseLiveStreamProbeMetrics(probe);
  if (parsed.isEmpty) {
    stderr.writeln(
      'note: BISTRE_PERF_STREAM_PROBE=1 emitted no live_stream_* keys within timeout; '
      'ensure main.dart stream-probe hook is compiled into the --profile bundle.',
    );
  } else {
    stdout.writeln(
      '[--profile AOT] live GPU stream probe: '
      'build(p50=${probe['live_stream_build_p50_ms']}ms, p95=${probe['live_stream_build_p95_ms']}ms, p99=${probe['live_stream_build_p99_ms']}ms) '
      'raster(p50=${probe['live_stream_raster_p50_ms']}ms, p95=${probe['live_stream_raster_p95_ms']}ms, p99=${probe['live_stream_raster_p99_ms']}ms)',
    );
  }
  return parsed;
}

/// Reads `heapUsage`, `heapCapacity`, and `externalUsage` of `main` isolate over VM service.
Future<IsolateMemorySnapshot> _mainIsolateMemory(String wsUri) async {
  final socket = await WebSocket.connect(wsUri);
  final pending = <String, Completer<Map<String, dynamic>>>{};
  var nextId = 0;
  final sub = socket.listen((raw) {
    final msg = jsonDecode(raw as String) as Map<String, dynamic>;
    pending.remove(msg['id'])?.complete(msg);
  });
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> params = const <String, Object?>{},
  ]) {
    final id = '${nextId++}';
    final done = Completer<Map<String, dynamic>>();
    pending[id] = done;
    socket.add(
      jsonEncode(<String, Object?>{
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    return done.future.timeout(const Duration(seconds: 20));
  }

  try {
    final vm = await call('getVM');
    final result =
        vm['result'] as Map<String, dynamic>? ??
        (throw StateError('getVM failed: ${vm['error']}'));
    final isolates = (result['isolates'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final main =
        isolates.where((i) => i['name'] == 'main').firstOrNull ??
        (throw StateError(
          'no main isolate in ${isolates.map((i) => i['name']).toList()}',
        ));
    final usage = await call('getMemoryUsage', <String, Object?>{
      'isolateId': main['id'],
    });
    final r =
        usage['result'] as Map<String, dynamic>? ??
        (throw StateError('getMemoryUsage failed: ${usage['error']}'));
    return IsolateMemorySnapshot(
      heapUsageBytes: (r['heapUsage'] as num).toInt(),
      heapCapacityBytes: (r['heapCapacity'] as num).toInt(),
      externalUsageBytes: (r['externalUsage'] as num).toInt(),
    );
  } finally {
    await sub.cancel();
    await socket.close();
  }
}
