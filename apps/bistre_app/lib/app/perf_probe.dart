import 'dart:async';
import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart';

import '../features/shell/controller/folio_controller.dart';

/// Opt-in startup, idle, and live GPU streaming micro-profiler (`BISTRE_PERF_PROBE`).
///
/// Zero cost when disabled: never instantiated unless `BISTRE_PERF_PROBE` is set.
final class BistrePerfProbe {
  BistrePerfProbe({
    required this.bootClock,
    required this.write,
    required this.currentRssBytes,
    required this.streamProbeEnabled,
  });

  final Stopwatch bootClock;
  final void Function(String line) write;
  final int Function() currentRssBytes;
  final bool streamProbeEnabled;

  final List<int> _startupBuildUs = <int>[];
  final List<int> _startupRasterUs = <int>[];
  final List<int> _startupVsyncUs = <int>[];
  bool _recordingStartup = false;

  static const List<String> _streamBurstChunks = <String>[
    '# Streaming Performance Benchmark\n\n',
    'This passage exercises headings, **bold**, _italic_, and `inline_code` ',
    'while streaming incremental Markdown blocks at 120 Hz.\n\n',
    '| Metric | Target | Notes |\n',
    '| --- | --- | --- |\n',
    '| Frame build | <= 3.0 ms | Frozen prefix blocks |\n',
    '| Raster p95 | <= 6.0 ms | Zero saveLayer overhead |\n\n',
    '```rust\n',
    'pub fn dispatch_boot_snapshot(limit: usize) -> Result<usize, ()> {\n',
    '    let bounded = limit.min(256);\n',
    '    Ok(bounded)\n',
    '}\n',
    '```\n\n',
    'Inline check: `\$E = mc^2\$` and a closing summary sentence.\n\n',
  ];

  void attachStartupTimings() {
    if (_recordingStartup) return;
    _recordingStartup = true;
    WidgetsBinding.instance.addTimingsCallback(_onStartupTimings);
  }

  void _onStartupTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      _startupBuildUs.add(t.buildDuration.inMicroseconds);
      _startupRasterUs.add(t.rasterDuration.inMicroseconds);
      _startupVsyncUs.add(t.vsyncOverhead.inMicroseconds);
    }
  }

  void recordRunApp() {
    write('run_app_ms=${bootClock.elapsedMilliseconds}');
  }

  void recordFirstFrame() {
    final firstFrameMs = bootClock.elapsedMilliseconds;
    final rss = currentRssBytes();
    debugPrint('[BISTRE_PERF] first_frame_ms=$firstFrameMs rss_bytes=$rss');
    write('first_frame_ms=$firstFrameMs');
    write('first_frame_rss_bytes=$rss');
  }

  void recordL10nAndDir(int elapsedMs) {
    write('l10n_and_dir_ms=$elapsedMs');
  }

  void onChatReady(FolioController controller) {
    final s = controller.session;
    if (s.engineInitMs != null) write('engine_init_ms=${s.engineInitMs}');
    if (s.bootSnapshotMs != null) write('boot_snapshot_ms=${s.bootSnapshotMs}');
    if (s.threadActivateMs != null) {
      write('thread_activate_ms=${s.threadActivateMs}');
    }
    write('chat_count=${controller.threads.length}');
    write('chat_ready_ms=${bootClock.elapsedMilliseconds}');
    Timer(const Duration(milliseconds: 1200), () {
      _finishStartupCapture();
      if (streamProbeEnabled) {
        _runLiveStreamBurst(controller, onComplete: _sampleIdleWindow);
      } else {
        _sampleIdleWindow();
      }
    });
  }

  void _finishStartupCapture() {
    if (_recordingStartup) {
      _recordingStartup = false;
      WidgetsBinding.instance.removeTimingsCallback(_onStartupTimings);
    }
    write('startup_frames=${_startupBuildUs.length}');
    if (_startupBuildUs.isEmpty) return;
    final buildP95 = _percentileMs(_startupBuildUs, 0.95);
    final rasterP95 = _percentileMs(_startupRasterUs, 0.95);
    final vsyncP95 = _percentileMs(_startupVsyncUs, 0.95);
    write('startup_build_p95_ms=${buildP95.toStringAsFixed(2)}');
    write('startup_raster_p95_ms=${rasterP95.toStringAsFixed(2)}');
    write('startup_vsync_overhead_p95_ms=${vsyncP95.toStringAsFixed(2)}');
    write('build_p95_ms=${buildP95.toStringAsFixed(2)}');
    write('raster_p95_ms=${rasterP95.toStringAsFixed(2)}');
    write('vsync_overhead_p95_ms=${vsyncP95.toStringAsFixed(2)}');
  }

  void _runLiveStreamBurst(
    FolioController controller, {
    required VoidCallback onComplete,
  }) {
    final tid = controller.activeThread?.id ?? 'probe-thread';
    final buildUs = <int>[];
    final rasterUs = <int>[];
    void recordStreamTimings(List<FrameTiming> timings) {
      for (final t in timings) {
        buildUs.add(t.buildDuration.inMicroseconds);
        rasterUs.add(t.rasterDuration.inMicroseconds);
      }
    }

    WidgetsBinding.instance.addTimingsCallback(recordStreamTimings);
    controller.liveTurn.start(tid, 'probe-live-node');
    var step = 0;
    const totalSteps = 120;
    void tick() {
      if (controller.disposed) {
        WidgetsBinding.instance.removeTimingsCallback(recordStreamTimings);
        return;
      }
      if (step >= totalSteps) {
        controller.liveTurn.clear();
        Timer(const Duration(milliseconds: 200), () {
          WidgetsBinding.instance.removeTimingsCallback(recordStreamTimings);
          _emitStreamStats(buildUs, rasterUs);
          Timer(const Duration(milliseconds: 300), onComplete);
        });
        return;
      }
      controller.liveTurn.appendText(
        tid,
        _streamBurstChunks[step % _streamBurstChunks.length],
        nodeId: 'probe-live-node',
      );
      step++;
      WidgetsBinding.instance.addPostFrameCallback((_) => tick());
      WidgetsBinding.instance.scheduleFrame();
    }

    tick();
  }

  void _emitStreamStats(List<int> buildUs, List<int> rasterUs) {
    write('live_stream_frames=${buildUs.length}');
    if (buildUs.isEmpty) return;
    write(
      'live_stream_build_p50_ms=${_percentileMs(buildUs, 0.50).toStringAsFixed(2)}',
    );
    write(
      'live_stream_build_p95_ms=${_percentileMs(buildUs, 0.95).toStringAsFixed(2)}',
    );
    write(
      'live_stream_build_p99_ms=${_percentileMs(buildUs, 0.99).toStringAsFixed(2)}',
    );
    write(
      'live_stream_raster_p50_ms=${_percentileMs(rasterUs, 0.50).toStringAsFixed(2)}',
    );
    write(
      'live_stream_raster_p95_ms=${_percentileMs(rasterUs, 0.95).toStringAsFixed(2)}',
    );
    write(
      'live_stream_raster_p99_ms=${_percentileMs(rasterUs, 0.99).toStringAsFixed(2)}',
    );
  }

  void _sampleIdleWindow() {
    var idleFrames = 0;
    var first2s = 0;
    var last8s = 0;
    var lastFrameOffsetMs = 0;
    final idleClock = Stopwatch()..start();
    void countFrames(List<FrameTiming> timings) {
      final elapsedMs = idleClock.elapsedMilliseconds;
      idleFrames += timings.length;
      if (elapsedMs < 2000) {
        first2s += timings.length;
      } else {
        last8s += timings.length;
      }
      lastFrameOffsetMs = elapsedMs;
    }

    WidgetsBinding.instance.addTimingsCallback(countFrames);
    Timer(const Duration(seconds: 10), () {
      WidgetsBinding.instance.removeTimingsCallback(countFrames);
      final cache = PaintingBinding.instance.imageCache;
      write('idle_frames=$idleFrames');
      write('idle_frames_first_2s=$first2s');
      write('idle_frames_last_8s=$last8s');
      write('idle_last_frame_ms=$lastFrameOffsetMs');
      write('image_cache_bytes=${cache.currentSizeBytes}');
      write('image_cache_count=${cache.currentSize}');
      write('idle_rss_bytes=${currentRssBytes()}');
    });
  }

  static double _percentileMs(List<int> raw, double p) {
    final sorted = List<int>.of(raw)..sort();
    final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
    return sorted[idx] / 1000.0;
  }
}
