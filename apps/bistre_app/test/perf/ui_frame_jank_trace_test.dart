import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/gallery_harness.dart';
import 'ui_frame_jank_trace.dart';

/// Deterministic 3-scenario UI frame-jank trace (`just perf-ui`):
/// - Scenario A: Markdown/code-fence streaming with autoscroll
/// - Scenario B: 300-thread / heavy-message scroll fling
/// - Scenario C: Live viewport resize sweep (`1440x900` -> `720x900` -> `1440x900`)
void main() {
  test('missedVsyncsForFrameMs applies severity-weighted 16.67 ms formula with 0.01 ms epsilon', () {
    expect(missedVsyncsForFrameMs(0.0), 0);
    expect(missedVsyncsForFrameMs(8.0), 0);
    expect(missedVsyncsForFrameMs(16.67), 0);
    expect(missedVsyncsForFrameMs(16.70), 1);
    expect(missedVsyncsForFrameMs(33.34), 1);
    expect(missedVsyncsForFrameMs(33.36), 2);
    expect(missedVsyncsForFrameMs(50.05), 3);
  });

  test('ScenarioJankSummary excludes first 2 warmup frames and computes Dropped-Vsync Share', () {
    // First 2 frames are heavy shader/glyph warmup and must not pollute active jank or p99.
    final summary = ScenarioJankSummary.fromDurations(
      'streaming_autoscroll',
      <double>[
        65.0,
        42.0,
        6.0,
        7.0,
        16.67,
        16.70, // 1 missed vsync
        33.36, // 2 missed vsyncs
      ],
    );
    expect(summary.warmupFrames, 2);
    expect(summary.warmupMaxMs, 65.0);
    expect(summary.activeFrames, 5);
    expect(summary.missedVsyncs, 3);
    expect(summary.jankPct, closeTo((3 / (5 + 3)) * 100.0, 1e-6));
    expect(summary.p99Ms, 33.36);
    expect(summary.maxMs, 33.36);
  });

  test('UiFrameJankReport aggregates ui_frame_jank_pct, worst-scenario p99, and timing mode', () {
    final sA = ScenarioJankSummary.fromDurations(
      'streaming_autoscroll',
      <double>[30.0, 20.0, 5.0, 6.0, 7.0, 8.0],
    );
    final sB = ScenarioJankSummary.fromDurations(
      'scroll_fling_300_threads',
      <double>[40.0, 25.0, 6.0, 16.70, 7.0, 8.0],
    );
    final sC = ScenarioJankSummary.fromDurations(
      'viewport_resize_sweep',
      <double>[25.0, 18.0, 4.0, 5.0, 6.0, 7.5],
    );
    final report = UiFrameJankReport.fromScenarios(
      timingMode: PerfTimingMode.buildDuration,
      scenarios: <ScenarioJankSummary>[sA, sB, sC],
    );

    expect(report.activeFrames, 12);
    expect(report.missedVsyncs, 1);
    expect(report.warmupFrames, 6);
    expect(report.warmupMaxMs, 40.0);
    expect(report.uiFrameJankPct, closeTo((1 / 13) * 100.0, 1e-6));
    expect(report.worstScenarioId, 'scroll_fling_300_threads');
    expect(report.worstScenarioP99Ms, 16.70);
    expect(
      report.formatPerfLine(),
      allOf(
        contains('[BISTRE_PERF]'),
        contains('timing_mode=build'),
        contains('ui_frame_jank_pct='),
        contains('worst_scenario_p99_ms=16.70'),
      ),
    );
    expect(
      resolvePerfTimingMode(modeOverride: 'build'),
      PerfTimingMode.buildDuration,
    );
    expect(
      resolvePerfTimingMode(modeOverride: 'gpu'),
      PerfTimingMode.totalSpan,
    );
    expect(
      resolvePerfTimingMode(modeOverride: '', isHeadlessCi: true),
      PerfTimingMode.buildDuration,
    );
    expect(
      resolvePerfTimingMode(modeOverride: '', isHeadlessCi: false),
      PerfTimingMode.totalSpan,
    );
  });

  testWidgets(
    '3-scenario deterministic UI frame-jank trace exercises streaming, 300-thread fling, and resize sweep',
    (WidgetTester tester) async {
      final result = await runUiFrameJankTrace(
        tester,
        l10n: loadDiskCatalogs(),
        timingMode: PerfTimingMode.buildDuration,
        useFrameTimingsCallback: false,
      );
      final report = result.report;
      debugPrint(report.formatPerfLine());

      expect(tester.takeException(), isNull);
      expect(report.scenarios.length, 3);
      final streaming = report.scenario('streaming_autoscroll');
      final fling = report.scenario('scroll_fling_300_threads');
      expect(streaming.activeFrames, greaterThan(20));
      expect(fling.activeFrames, greaterThan(20));
      expect(
        report.scenario('viewport_resize_sweep').activeFrames,
        greaterThan(20),
      );
      expect(streaming.jankPct, lessThan(45.0));
      expect(streaming.p99Ms, lessThan(95.0));
      expect(fling.jankPct, lessThan(20.0));
      expect(fling.p99Ms, lessThan(55.0));
      expect(report.warmupFrames, kWarmupFrameCount * 3);
      expect(result.streamedChars, result.expectedStreamChars);
      expect(result.threadCount, 300);
      expect(result.sidebarScrollDelta, greaterThan(0.0));
      expect(result.feedScrollDelta, greaterThan(0.0));
      expect(result.minViewportWidth, 720.0);
      expect(result.finalViewportSize, const Size(1440, 900));
      expect(report.uiFrameJankPct, greaterThanOrEqualTo(0.0));
      expect(report.uiFrameJankPct, lessThanOrEqualTo(100.0));
      expect(report.worstScenarioP99Ms, greaterThan(0.0));
      final resizeSummary = report.scenario('viewport_resize_sweep');
      expect(resizeSummary.p99Ms, lessThan(160.0));
      expect(resizeSummary.jankPct, lessThan(85.0));
    },
    tags: const <String>['perf'],
  );
}
