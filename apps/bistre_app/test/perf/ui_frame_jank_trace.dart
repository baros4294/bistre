import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show FrameTiming;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';

/// Nominal 60 Hz display vsync interval in milliseconds.
const double kFrameBudgetMs = 16.67;

/// Tolerance subtracted before computing missed vsyncs so exact 16.67 ms frames count as 0.
const double kFrameEpsilonMs = 0.01;

/// Initial shader/glyph warmup frames excluded from active jank and percentile calculations.
const int kWarmupFrameCount = 2;

/// Headless CI worst-scenario `buildDuration` p99 gate (software rasterization has no GPU).
const double kHeadlessBuildP99GateMs = 8.0;

/// GPU worst-scenario `totalSpan` p99 gate (60 Hz frame budget).
const double kGpuTotalP99GateMs = 16.67;

/// Which `FrameTiming` metric is evaluated for jank and p99 gates.
enum PerfTimingMode {
  /// UI-thread build duration (`FrameTiming.buildDuration`), used on headless CI.
  buildDuration('build', kHeadlessBuildP99GateMs),

  /// End-to-end frame span (`FrameTiming.totalSpan`), used on GPU runs.
  totalSpan('total', kGpuTotalP99GateMs);

  const PerfTimingMode(this.wireName, this.p99GateMs);

  final String wireName;
  final double p99GateMs;

  double extractMs(FrameTiming timing) => switch (this) {
    PerfTimingMode.buildDuration =>
      timing.buildDuration.inMicroseconds / 1000.0,
    PerfTimingMode.totalSpan => timing.totalSpan.inMicroseconds / 1000.0,
  };
}

/// Resolves whether to measure `buildDuration` (headless CI) or `totalSpan` (GPU).
PerfTimingMode resolvePerfTimingMode({
  String? modeOverride,
  bool? isHeadlessCi,
}) {
  final defined = const String.fromEnvironment('BISTRE_PERF_TIMING_MODE')
      .trim();
  final env = Platform.environment['BISTRE_PERF_TIMING_MODE']?.trim() ?? '';
  final raw = (modeOverride ?? (defined.isNotEmpty ? defined : env))
      .trim()
      .toLowerCase();
  if (raw == 'build' || raw == 'headless') {
    return PerfTimingMode.buildDuration;
  }
  if (raw == 'total' || raw == 'gpu') {
    return PerfTimingMode.totalSpan;
  }
  final headless =
      isHeadlessCi ??
      (const bool.fromEnvironment('BISTRE_HEADLESS_CI') ||
          Platform.environment['BISTRE_HEADLESS_CI'] == '1' ||
          Platform.environment['CI'] == 'true');
  return headless ? PerfTimingMode.buildDuration : PerfTimingMode.totalSpan;
}

/// Severity-weighted missed vsync count for a single active frame duration in milliseconds:
/// `missed_vsyncs = floor(max(0, t - 0.01) / 16.67)`.
int missedVsyncsForFrameMs(double durationMs) {
  final effective = math.max(0.0, durationMs - kFrameEpsilonMs);
  return (effective / kFrameBudgetMs).floor();
}

/// Severity-weighted Dropped-Vsync Share percentage across active frames:
/// `ui_frame_jank_pct = (sum(missed_vsyncs) / (active_frames + sum(missed_vsyncs))) * 100`.
double computeDroppedVsyncSharePct({
  required int activeFrames,
  required int totalMissedVsyncs,
}) {
  if (activeFrames <= 0 || totalMissedVsyncs <= 0) return 0.0;
  return (totalMissedVsyncs / (activeFrames + totalMissedVsyncs)) * 100.0;
}

double _percentileMs(List<double> values, double pct) {
  if (values.isEmpty) return 0.0;
  final sorted = List<double>.of(values)..sort();
  return sorted[((sorted.length - 1) * pct).round()];
}

/// Summary of one scripted scenario's active frames and excluded warmup frames.
class ScenarioJankSummary {
  const ScenarioJankSummary({
    required this.id,
    required this.warmupFrames,
    required this.warmupMaxMs,
    required this.activeFrames,
    required this.missedVsyncs,
    required this.jankPct,
    required this.p50Ms,
    required this.p95Ms,
    required this.p99Ms,
    required this.maxMs,
  });

  factory ScenarioJankSummary.fromDurations(
    String id,
    List<double> frameDurationsMs, {
    int warmupCount = kWarmupFrameCount,
  }) {
    final split = math.min(warmupCount, frameDurationsMs.length);
    final warmup = frameDurationsMs.sublist(0, split);
    final active = frameDurationsMs.sublist(split);
    final warmupMax = warmup.isEmpty ? 0.0 : warmup.reduce(math.max);
    var missed = 0;
    for (final ms in active) {
      missed += missedVsyncsForFrameMs(ms);
    }
    return ScenarioJankSummary(
      id: id,
      warmupFrames: warmup.length,
      warmupMaxMs: warmupMax,
      activeFrames: active.length,
      missedVsyncs: missed,
      jankPct: computeDroppedVsyncSharePct(
        activeFrames: active.length,
        totalMissedVsyncs: missed,
      ),
      p50Ms: _percentileMs(active, 0.50),
      p95Ms: _percentileMs(active, 0.95),
      p99Ms: _percentileMs(active, 0.99),
      maxMs: _percentileMs(active, 1.00),
    );
  }

  final String id;
  final int warmupFrames;
  final double warmupMaxMs;
  final int activeFrames;
  final int missedVsyncs;
  final double jankPct;
  final double p50Ms;
  final double p95Ms;
  final double p99Ms;
  final double maxMs;

  Map<String, Object> toJson() => <String, Object>{
    'id': id,
    'warmup_frames': warmupFrames,
    'warmup_max_ms': warmupMaxMs,
    'active_frames': activeFrames,
    'missed_vsyncs': missedVsyncs,
    'jank_pct': jankPct,
    'p50_ms': p50Ms,
    'p95_ms': p95Ms,
    'p99_ms': p99Ms,
    'max_ms': maxMs,
  };
}

/// Combined 3-scenario UI frame-jank trace report.
class UiFrameJankReport {
  const UiFrameJankReport({
    required this.timingMode,
    required this.scenarios,
    required this.activeFrames,
    required this.missedVsyncs,
    required this.warmupFrames,
    required this.warmupMaxMs,
    required this.uiFrameJankPct,
    required this.worstScenarioId,
    required this.worstScenarioP99Ms,
  });

  factory UiFrameJankReport.fromScenarios({
    required PerfTimingMode timingMode,
    required List<ScenarioJankSummary> scenarios,
  }) {
    var active = 0;
    var missed = 0;
    var warmup = 0;
    var warmupMax = 0.0;
    var worstId = 'none';
    var worstP99 = 0.0;
    for (final s in scenarios) {
      active += s.activeFrames;
      missed += s.missedVsyncs;
      warmup += s.warmupFrames;
      if (s.warmupMaxMs > warmupMax) warmupMax = s.warmupMaxMs;
      if (s.p99Ms >= worstP99) {
        worstP99 = s.p99Ms;
        worstId = s.id;
      }
    }
    return UiFrameJankReport(
      timingMode: timingMode,
      scenarios: List<ScenarioJankSummary>.unmodifiable(scenarios),
      activeFrames: active,
      missedVsyncs: missed,
      warmupFrames: warmup,
      warmupMaxMs: warmupMax,
      uiFrameJankPct: computeDroppedVsyncSharePct(
        activeFrames: active,
        totalMissedVsyncs: missed,
      ),
      worstScenarioId: worstId,
      worstScenarioP99Ms: worstP99,
    );
  }

  final PerfTimingMode timingMode;
  final List<ScenarioJankSummary> scenarios;
  final int activeFrames;
  final int missedVsyncs;
  final int warmupFrames;
  final double warmupMaxMs;
  final double uiFrameJankPct;
  final String worstScenarioId;
  final double worstScenarioP99Ms;

  ScenarioJankSummary scenario(String id) =>
      scenarios.firstWhere((s) => s.id == id);

  /// Emits a machine-readable `[BISTRE_PERF]` summary line.
  String formatPerfLine() {
    final buf = StringBuffer(
      '[BISTRE_PERF] '
      'timing_mode=${timingMode.wireName} '
      'ui_frame_jank_pct=${uiFrameJankPct.toStringAsFixed(2)} '
      'worst_scenario_p99_ms=${worstScenarioP99Ms.toStringAsFixed(2)} '
      'worst_scenario=$worstScenarioId '
      'active_frames=$activeFrames '
      'missed_vsyncs=$missedVsyncs '
      'warmup_frames=$warmupFrames '
      'warmup_max_ms=${warmupMaxMs.toStringAsFixed(2)}',
    );
    for (final s in scenarios) {
      buf
        ..write(' ${s.id}_p99_ms=${s.p99Ms.toStringAsFixed(2)}')
        ..write(' ${s.id}_jank_pct=${s.jankPct.toStringAsFixed(2)}');
    }
    return buf.toString();
  }

  Map<String, Object> toJson() => <String, Object>{
    'timing_mode': timingMode.wireName,
    'ui_frame_jank_pct': uiFrameJankPct,
    'worst_scenario_id': worstScenarioId,
    'worst_scenario_p99_ms': worstScenarioP99Ms,
    'p99_gate_ms': timingMode.p99GateMs,
    'active_frames': activeFrames,
    'missed_vsyncs': missedVsyncs,
    'warmup_frames': warmupFrames,
    'warmup_max_ms': warmupMaxMs,
    'scenarios': <String, Object>{for (final s in scenarios) s.id: s.toJson()},
  };
}

/// Deterministic trace execution results including structural sanity signals.
class UiFrameJankTraceResult {
  const UiFrameJankTraceResult({
    required this.report,
    required this.streamedChars,
    required this.expectedStreamChars,
    required this.threadCount,
    required this.sidebarScrollDelta,
    required this.feedScrollDelta,
    required this.minViewportWidth,
    required this.finalViewportSize,
  });

  final UiFrameJankReport report;
  final int streamedChars;
  final int expectedStreamChars;
  final int threadCount;
  final double sidebarScrollDelta;
  final double feedScrollDelta;
  final double minViewportWidth;
  final Size finalViewportSize;
}

const Size _kWideViewport = Size(1440, 900);
const Size _kNarrowViewport = Size(720, 900);

/// Runs the 3-scenario deterministic scripted UI frame-jank trace against `BistreApp`:
/// - Scenario A (`streaming_autoscroll`): Markdown/code-fence streaming with autoscroll
/// - Scenario B (`scroll_fling_300_threads`): 300-thread sidebar + heavy-message scroll fling
/// - Scenario C (`viewport_resize_sweep`): Live viewport resize sweep (`1440x900` -> `720x900` -> `1440x900`)
Future<UiFrameJankTraceResult> runUiFrameJankTrace(
  WidgetTester tester, {
  required BistreLocalizationController l10n,
  required PerfTimingMode timingMode,
  required bool useFrameTimingsCallback,
}) async {
  final syncTestView = tester.binding is AutomatedTestWidgetsFlutterBinding;
  if (syncTestView) {
    tester.view.physicalSize = _kWideViewport;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  final gw = _seedTraceGateway();
  final ctrl = FolioController(
    gateway: gw,
    defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
    onLocaleSynced: l10n.setLocale,
    isDevEnvironment: true,
  );
  await ctrl.lifecycleController.bootstrap('memory');
  final viewportSize = ValueNotifier<Size>(_kWideViewport);

  await tester.pumpWidget(
    _ResizableViewportHost(
      viewportSize: viewportSize,
      child: BistreApp(l10nController: l10n, folioController: ctrl),
    ),
  );
  await tester.pumpAndSettle();
  if (!ctrl.sidebarOpen) {
    ctrl.toggleSidebar();
    await tester.pumpAndSettle();
  }

  final threadId = ctrl.activeThread!.id;
  final streamPayload = _buildMixedMarkdownStream();

  // Scenario A: Markdown/code-fence streaming with autoscroll.
  final scenarioA = await _recordScenario(
    tester,
    id: 'streaming_autoscroll',
    timingMode: timingMode,
    useFrameTimingsCallback: useFrameTimingsCallback,
    setup: () async {
      gw.emit(RunStartedEvent(threadId: threadId, nodeId: 'trace-stream'));
      await tester.pump();
    },
    action: (pumpFrame) async {
      const chunkChars = 360;
      for (var i = 0; i < streamPayload.length; i += chunkChars) {
        final end = math.min(i + chunkChars, streamPayload.length);
        gw.emit(
          DeltaBatchEvent(
            threadId: threadId,
            nodeId: 'trace-stream',
            textDelta: streamPayload.substring(i, end),
          ),
        );
        await pumpFrame();
      }
      // Pump trailing catch-up frames while reading pacer and autoscroll finish.
      for (
        var i = 0;
        i < 48 && (ctrl.liveTurn.value?.textLength ?? 0) < streamPayload.length;
        i++
      ) {
        await pumpFrame();
      }
    },
  );
  final streamedChars = ctrl.liveTurn.value?.textLength ?? 0;
  gw.emit(
    RunFinishedEvent(
      threadId: threadId,
      nodeId: 'trace-stream',
      cancelled: false,
    ),
  );
  await tester.pumpAndSettle();

  // Scenario B: 300-thread sidebar + heavy-message feed scroll fling.
  final heavyThreadId = gw.threads.first.id;
  var sidebarScrollDelta = 0.0;
  var feedScrollDelta = 0.0;
  final scenarioB = await _recordScenario(
    tester,
    id: 'scroll_fling_300_threads',
    timingMode: timingMode,
    useFrameTimingsCallback: useFrameTimingsCallback,
    setup: () async {
      if (ctrl.activeThread?.id != heavyThreadId) {
        await ctrl.selectThread(heavyThreadId);
        await tester.pumpAndSettle();
      }
    },
    action: (pumpFrame) async {
      bool isVerticalScrollable(Widget w) =>
          w is Scrollable &&
          (w.axisDirection == AxisDirection.down ||
              w.axisDirection == AxisDirection.up);
      sidebarScrollDelta = await _flingScrollable(
        tester,
        find
            .descendant(
              of: find.byType(FolioSidebar),
              matching: find.byWidgetPredicate(isVerticalScrollable),
            )
            .first,
        dyPerStep: -90.0,
        pumpFrame: pumpFrame,
      );
      feedScrollDelta = await _flingScrollable(
        tester,
        find
            .descendant(
              of: find.byType(FolioMessageFeed),
              matching: find.byWidgetPredicate(isVerticalScrollable),
            )
            .first,
        dyPerStep: 110.0,
        pumpFrame: pumpFrame,
      );
    },
  );
  await tester.pumpAndSettle();

  // Scenario C: Live viewport resize sweep (1440x900 -> 720x900 -> 1440x900).
  var minWidth = _kWideViewport.width;
  final scenarioC = await _recordScenario(
    tester,
    id: 'viewport_resize_sweep',
    timingMode: timingMode,
    useFrameTimingsCallback: useFrameTimingsCallback,
    setup: () async {
      if (ctrl.activeThread?.id != threadId) {
        await ctrl.selectThread(threadId);
        await tester.pumpAndSettle();
      }
    },
    action: (pumpFrame) async {
      const stepsHalf = 24;
      const deltaW = (1440.0 - 720.0) / stepsHalf;
      for (var step = 1; step <= stepsHalf; step++) {
        final w = _kWideViewport.width - deltaW * step;
        if (w < minWidth) minWidth = w;
        final next = Size(w, _kWideViewport.height);
        viewportSize.value = next;
        if (syncTestView) tester.view.physicalSize = next;
        await pumpFrame();
      }
      for (var step = 1; step <= stepsHalf; step++) {
        final w = _kNarrowViewport.width + deltaW * step;
        final next = Size(w, _kWideViewport.height);
        viewportSize.value = next;
        if (syncTestView) tester.view.physicalSize = next;
        await pumpFrame();
      }
    },
  );
  final finalSize = viewportSize.value;
  final threadCount = ctrl.threads.length;

  await tester.pumpAndSettle();
  viewportSize.dispose();
  ctrl.dispose();
  await gw.shutdown();

  final report = UiFrameJankReport.fromScenarios(
    timingMode: timingMode,
    scenarios: <ScenarioJankSummary>[scenarioA, scenarioB, scenarioC],
  );
  return UiFrameJankTraceResult(
    report: report,
    streamedChars: streamedChars,
    expectedStreamChars: streamPayload.length,
    threadCount: threadCount,
    sidebarScrollDelta: sidebarScrollDelta,
    feedScrollDelta: feedScrollDelta,
    minViewportWidth: minWidth,
    finalViewportSize: finalSize,
  );
}

Future<ScenarioJankSummary> _recordScenario(
  WidgetTester tester, {
  required String id,
  required PerfTimingMode timingMode,
  required bool useFrameTimingsCallback,
  Future<void> Function()? setup,
  required Future<void> Function(Future<void> Function() pumpFrame) action,
}) async {
  if (setup != null) await setup();

  final collectedTimings = <FrameTiming>[];
  final wallClockMs = <double>[];
  final watch = Stopwatch();

  void onTimings(List<FrameTiming> batch) => collectedTimings.addAll(batch);
  if (useFrameTimingsCallback) {
    WidgetsBinding.instance.addTimingsCallback(onTimings);
  }

  Future<void> pumpFrame() async {
    watch
      ..reset()
      ..start();
    await tester.pump(const Duration(milliseconds: 16));
    watch.stop();
    if (!useFrameTimingsCallback) {
      wallClockMs.add(watch.elapsedMicroseconds / 1000.0);
    }
  }

  try {
    await action(pumpFrame);
    if (useFrameTimingsCallback) {
      // Flush the last active frame's FrameTiming callback without adding idle sleeps.
      await tester.pump(const Duration(milliseconds: 16));
    }
  } finally {
    if (useFrameTimingsCallback) {
      WidgetsBinding.instance.removeTimingsCallback(onTimings);
    }
  }

  final durationsMs = useFrameTimingsCallback
      ? <double>[for (final t in collectedTimings) timingMode.extractMs(t)]
      : wallClockMs;
  return ScenarioJankSummary.fromDurations(id, durationsMs);
}

Future<double> _flingScrollable(
  WidgetTester tester,
  Finder scrollableFinder, {
  required double dyPerStep,
  required Future<void> Function() pumpFrame,
}) async {
  final state = tester.state<ScrollableState>(scrollableFinder);
  final initialOffset = state.position.pixels;
  final center = tester.getCenter(scrollableFinder);
  var maxDelta = 0.0;

  void recordDelta() {
    final delta = (state.position.pixels - initialOffset).abs();
    if (delta > maxDelta) maxDelta = delta;
  }

  // Forward drag + ballistic coast.
  final forward = await tester.startGesture(center);
  for (var i = 0; i < 6; i++) {
    await forward.moveBy(Offset(0, dyPerStep));
    await pumpFrame();
    recordDelta();
  }
  await forward.up();
  for (var i = 0; i < 14; i++) {
    await pumpFrame();
    recordDelta();
  }

  // Reverse drag + ballistic coast.
  final reverse = await tester.startGesture(center);
  for (var i = 0; i < 6; i++) {
    await reverse.moveBy(Offset(0, -dyPerStep));
    await pumpFrame();
    recordDelta();
  }
  await reverse.up();
  for (var i = 0; i < 14; i++) {
    await pumpFrame();
    recordDelta();
  }

  return maxDelta;
}

GalleryGateway _seedTraceGateway() {
  final gw = GalleryGateway(connected: true);
  final baseMs = galleryClock().millisecondsSinceEpoch;
  final activeId = gw.threads.first.id;

  // Populate the active thread with heavy rich markdown messages so both streaming autoscroll
  // and heavy-message feed fling exercise real multi-block layout and sliver recycling.
  String? parentId;
  for (final existing in gw.nodes) {
    if (existing.threadId == activeId) parentId = existing.id;
  }
  for (var i = 0; i < 18; i++) {
    final role = i.isEven ? 'user' : 'assistant';
    final nodeId = 'trace-heavy-$i';
    gw.addSeedNode(
      EngineNode(
        id: nodeId,
        threadId: activeId,
        parentId: parentId,
        role: role,
        content: role == 'user'
            ? 'Review checkpoint batch #$i across storage, layout, and streaming frames.'
            : _buildHeavyAssistantMessage(i),
        createdAtMs: baseMs - (18 - i) * 60000,
      ),
    );
    parentId = nodeId;
  }

  // Seed up to 300 threads spanning Today, Yesterday, Previous 7 days, and Older buckets.
  final needed = 300 - gw.threads.length;
  for (var i = 0; i < needed; i++) {
    final ageHours = i < 30
        ? i
        : i < 80
        ? 24 + (i % 24)
        : i < 180
        ? 72 + (i % 96)
        : 240 + (i * 12);
    gw.threads.add(
      EngineThread(
        id: 'trace-thread-$i',
        workspaceId: 'ws-default',
        title: 'Architecture thread #$i: frame scheduling and layout cache',
        topic: i % 5 == 0 ? 'performance' : '',
        mode: 'act',
        isPinned: i < 4,
        createdAtMs: baseMs - (ageHours + 2) * 3600000,
        updatedAtMs: baseMs - ageHours * 3600000,
      ),
    );
  }

  return gw;
}

String _buildHeavyAssistantMessage(int index) =>
    '### Checkpoint $index Summary\n\n'
    'Measured active frame pacing across markdown blocks, inline spans, and fenced code cards.\n\n'
    '- Isolated `RepaintBoundary` layers avoid full-viewport repaints.\n'
    '- Prefix rope chunks stay immutable while the streaming tail advances.\n\n'
    '| Stage | Target | Budget |\n'
    '| --- | --- | --- |\n'
    '| UI Build | Headless CI | <= 8.0 ms |\n'
    '| Total Span | GPU 60 Hz | <= 16.67 ms |\n\n'
    '```rust\n'
    'pub fn evaluate_frame_batch_$index(samples: &[f64]) -> f64 {\n'
    '    let missed: u64 = samples.iter().map(|&t| ((t - 0.01).max(0.0) / 16.67).floor() as u64).sum();\n'
    '    let active = samples.len() as f64;\n'
    '    (missed as f64 / (active + missed as f64)) * 100.0\n'
    '}\n'
    '```\n';

String _buildMixedMarkdownStream() {
  final buf = StringBuffer(
    '## Streaming Trace Report\n\n'
    'Evaluating live markdown parsing, syntax highlighting, and feed autoscroll.\n\n',
  );
  for (var section = 0; section < 6; section++) {
    buf
      ..writeln('### Pass $section')
      ..writeln(
        'Each 16 ms batch appends prose and fenced code without flattening the rope.\n',
      )
      ..writeln('```rust')
      ..writeln('fn trace_pass_$section(frames: usize) -> usize {');
    for (var line = 0; line < 28; line++) {
      buf.writeln(
        '    let step_${section}_$line = compute_vsync_budget(frames, $line);',
      );
    }
    buf
      ..writeln('    frames')
      ..writeln('}')
      ..writeln('```\n');
  }
  buf.writeln('Trace stream complete.');
  return buf.toString();
}

class _ResizableViewportHost extends StatelessWidget {
  const _ResizableViewportHost({
    required this.viewportSize,
    required this.child,
  });

  final ValueNotifier<Size> viewportSize;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Size>(
    valueListenable: viewportSize,
    builder: (context, size, app) {
      final base =
          MediaQuery.maybeOf(context) ??
          MediaQueryData.fromView(View.of(context));
      return Align(
        alignment: Alignment.topLeft,
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: size.width,
          maxWidth: size.width,
          minHeight: size.height,
          maxHeight: size.height,
          child: MediaQuery(
            data: base.copyWith(size: size),
            child: app!,
          ),
        ),
      );
    },
    child: child,
  );
}
