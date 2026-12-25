import 'package:bistre_guard/app_memory.dart';
import 'package:bistre_guard/perf_runner.dart';
import 'package:test/test.dart';

void main() {
  test(
    'parses probe lines, adb output, medians, mode tags, and budget verdicts',
    () {
      expect(
        parseProbe(
          '[BISTRE_PERF] stream_frames=180 stream_frame_p95_ms=6.25\nchat_ready_ms=512',
        ),
        <String, String>{
          'stream_frames': '180',
          'stream_frame_p95_ms': '6.25',
          'chat_ready_ms': '512',
        },
      );
      expect(
        parseAmStartTotalTime('Status: ok\nTotalTime: 612\nWaitTime: 640'),
        612,
      );
      expect(
        parseDumpsysTotalPssKb('  TOTAL PSS:   98304   TOTAL RSS: 150000'),
        98304,
      );
      expect(parseDumpsysTotalPssKb('        TOTAL    97000    80000'), 97000);
      expect(median(<num>[420, 380, 390]), 390);

      const ok = PerfMetric(
        'first',
        380,
        'ms',
        budget: 400,
        hardFail: 600,
        mode: PerfBuildMode.releaseAot,
      );
      const over = PerfMetric('first', 450, 'ms', budget: 400, hardFail: 600);
      const fail = PerfMetric('first', 650, 'ms', budget: 400, hardFail: 600);
      expect(ok.overBudget || ok.failed, isFalse);
      expect(ok.describe(), contains('[--release AOT]'));
      expect(over.overBudget && !over.failed, isTrue);
      expect(fail.failed, isTrue);
      expect(fail.describe(), startsWith('FAIL'));
    },
  );

  test('refuses --debug binaries and mismatched build modes strictly', () {
    expect(
      () => assertNotDebugBinary(
        r'C:\repo\target\debug\bistre-daemon.exe',
        requiredMode: PerfBuildMode.releaseAot,
      ),
      throwsStateError,
    );
    expect(
      () => assertNotDebugBinary(
        'apps/bistre_app/build/windows/x64/runner/Debug/bistre_app.exe',
        requiredMode: PerfBuildMode.profileAot,
      ),
      throwsStateError,
    );
    expect(
      () => assertNotDebugBinary(
        'apps/bistre_app/build/windows/x64/runner/Release/bistre_app.exe',
        requiredMode: PerfBuildMode.profileAot,
      ),
      throwsStateError,
    );
    expect(
      () => assertNotDebugBinary(
        'apps/bistre_app/build/windows/x64/runner/Release/bistre_app.exe',
        requiredMode: PerfBuildMode.releaseAot,
      ),
      returnsNormally,
    );
    expect(
      () => assertNotDebugBinary(
        'apps/bistre_app/build/windows/x64/runner/Profile/bistre_app.exe',
        requiredMode: PerfBuildMode.profileAot,
      ),
      returnsNormally,
    );
  });

  test('parses Linux /proc status and Windows Win32_Process WS + Private Bytes + Threads', () {
    expect(daemonIdleRssBudgetBytes, 24 * 1024 * 1024);
    expect(daemonIdleRssHardFailBytes, 32 * 1024 * 1024);

    final linux = parseLinuxProcStatus(
      'Name:\tbistre-daemon\nVmRSS:\t   18432 kB\nRssAnon:\t    9216 kB\nThreads:\t6\n',
    );
    expect(linux, isNotNull);
    expect(linux!.workingSetBytes, 18432 * 1024);
    expect(linux.privateBytes, 9216 * 1024);
    expect(linux.threadCount, 6);
    expect(parseProcVmRssBytes('Name:\tbistre-daemon\n'), isNull);

    final win = parseWindowsProcessMemoryJson(
      '{"WorkingSetSize":25165824,"PrivatePageCount":14680064,"PageFileUsage":14336,"ThreadCount":5}',
    );
    expect(win, isNotNull);
    expect(win!.workingSetBytes, 25165824);
    expect(win.privateBytes, 14680064);
    expect(win.threadCount, 5);

    final winFallback = parseWindowsProcessMemoryJson(
      '[{"WorkingSetSize":20971520,"PageFileUsage":10240,"ThreadCount":3}]',
    );
    expect(winFallback!.privateBytes, 10240 * 1024);
    expect(parseWindowsWorkingSetBytes('\n24576000\n'), 24576000);
    expect(parseWindowsWorkingSetBytes('   \n0\n'), isNull);
  });

  test('formats startup micro-profile phases, Dart-vs-OS delta attribution, and live GPU stream probe metrics', () {
    final probe = parseProbe(
      'run_app_ms=18\nfirst_frame_ms=145\nl10n_and_dir_ms=12\n'
      'engine_init_ms=34\nboot_snapshot_ms=42\nthread_activate_ms=9\n'
      'chat_ready_ms=210\nstartup_build_p95_ms=4.10\nstartup_raster_p95_ms=5.20\n'
      'idle_frames=0\nimage_cache_bytes=204800\n'
      'live_stream_build_p50_ms=1.80\nlive_stream_build_p95_ms=4.20\nlive_stream_build_p99_ms=6.50\n'
      'live_stream_raster_p50_ms=2.10\nlive_stream_raster_p95_ms=5.40\nlive_stream_raster_p99_ms=8.10\n',
    );
    final summary = formatStartupMicroProfile(probe);
    expect(summary, contains('run_app_ms=18'));
    expect(summary, contains('boot_snapshot_ms=42'));
    expect(summary, contains('image_cache_bytes=204800'));

    final streamMetrics = parseLiveStreamProbeMetrics(probe);
    expect(streamMetrics, hasLength(6));
    expect(
      streamMetrics.every((m) => m.mode == PerfBuildMode.profileAot),
      isTrue,
    );
    expect(streamMetrics.any((m) => m.failed), isFalse);

    final attribution = formatMemoryDeltaAttribution(
      frame1Dart: const IsolateMemorySnapshot(
        heapUsageBytes: 12 * 1024 * 1024,
        heapCapacityBytes: 20 * 1024 * 1024,
        externalUsageBytes: 4 * 1024 * 1024,
      ),
      idleDart: const IsolateMemorySnapshot(
        heapUsageBytes: 14 * 1024 * 1024,
        heapCapacityBytes: 22 * 1024 * 1024,
        externalUsageBytes: 6 * 1024 * 1024,
      ),
      frame1Os: const ProcessMemorySnapshot(
        workingSetBytes: 90 * 1024 * 1024,
        privateBytes: 60 * 1024 * 1024,
        threadCount: 14,
      ),
      idleOs: const ProcessMemorySnapshot(
        workingSetBytes: 110 * 1024 * 1024,
        privateBytes: 74 * 1024 * 1024,
        threadCount: 15,
      ),
    );
    expect(attribution, contains('dart_owned=+4.0MB'));
    expect(attribution, contains('os_ws=+20.0MB'));
    expect(attribution, contains('os_private=+14.0MB'));
    expect(attribution, contains('non_dart_private=+10.0MB'));
  });

  test('builds Android perf metrics with strict and report-only modes and formats summary', () {
    final strictMetrics = buildAndroidPerfMetrics(
      coldStartMs: 950,
      totalPssKb: 98304,
    );
    expect(strictMetrics, hasLength(2));
    expect(strictMetrics.first.overBudget, isTrue);
    expect(strictMetrics.first.failed, isTrue);
    expect(strictMetrics.last.value, 96);
    expect(strictMetrics.last.overBudget, isTrue);
    expect(strictMetrics.last.failed, isTrue);

    final underBudget = buildAndroidPerfMetrics(
      coldStartMs: 520,
      totalPssKb: 65536,
    );
    expect(underBudget.first.overBudget, isFalse);
    expect(underBudget.last.value, 64);
    expect(underBudget.last.overBudget, isFalse);
    expect(underBudget.last.failed, isFalse);

    final reportOnly = buildAndroidPerfMetrics(
      coldStartMs: 1250,
      totalPssKb: 118784,
      hardFail: false,
    );
    expect(reportOnly.first.overBudget, isTrue);
    expect(reportOnly.first.failed, isFalse);
    expect(reportOnly.last.value, 116);
    expect(reportOnly.last.overBudget, isTrue);
    expect(reportOnly.last.failed, isFalse);

    final line = formatAndroidPerfSummary(
      coldStartRunsMs: const <int>[820, 740, 760],
      medianColdStartMs: 760,
      totalPssKb: 98304,
    );
    expect(line, contains('runs_ms=[820,740,760]'));
    expect(line, contains('median_total_time_ms=760'));
    expect(line, contains('total_pss_kb=98304'));
    expect(line, contains('total_pss_mib=96.00'));
  });

  test('parses Linux smaps_rollup breakdown and enforces tightened desktop idle ratchets', () {
    const sample =
        '55d200000000-7fff00000000 ---p 00000000 00:00 0 [rollup]\n'
        'Rss:              112640 kB\n'
        'Pss:               86016 kB\n'
        'Shared_Clean:      30720 kB\n'
        'Shared_Dirty:       2048 kB\n'
        'Private_Clean:     10240 kB\n'
        'Private_Dirty:     69632 kB\n'
        'Anonymous:         65536 kB\n';
    final rollup = parseLinuxSmapsRollup(sample);
    expect(rollup, isNotNull);
    expect(rollup!.rssBytes, 112640 * 1024);
    expect(rollup.pssBytes, 86016 * 1024);
    expect(rollup.privateTotalBytes, (10240 + 69632) * 1024);
    expect(rollup.sharedTotalBytes, (30720 + 2048) * 1024);
    expect(rollup.anonymousBytes, 65536 * 1024);
    expect(parseLinuxSmapsRollup('Name: empty\n'), isNull);

    expect(windowsIdleRssBudgetBytes, 75 * 1024 * 1024);
    expect(linuxIdleRssBudgetBytes, 120 * 1024 * 1024);
    expect(windowsIdleThreadsBudget, 22);
    expect(linuxIdleThreadsBudget, 26);
    expect(daemonIdleThreadsBudget, 6);
  });

  test('locks tightened desktop daemon and FFI binary size budgets', () {
    expect(desktopDaemonBudgetKib, 13312);
    expect(desktopDaemonHardFailKib, 14848);
    expect(desktopFfiLibBudgetKib, 2048);
    expect(desktopFfiLibHardFailKib, 2355);
    expect(desktopBundleBudgetMb, 33);
  });
}
