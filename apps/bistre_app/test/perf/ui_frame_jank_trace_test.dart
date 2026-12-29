import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:flutter/gestures.dart';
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
    'desktop smooth wheel burst progresses monotonically on every 16 ms VSYNC frame with single scroll lifecycle and zero rebuild churn',
    (WidgetTester tester) async {
      final sc = ScrollController();
      addTearDown(sc.dispose);
      var scrollStarts = 0;
      var scrollEnds = 0;
      var hostBuilds = 0;
      var itemBuilds = 0;
      final mouse = TestPointer(1, PointerDeviceKind.mouse);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(size: Size(1200, 720)),
            child: Builder(
              builder: (_) {
                hostBuilds++;
                return ScrollConfiguration(
                  behavior: const BistreScrollBehavior(),
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (n) {
                      if (n is ScrollStartNotification) scrollStarts++;
                      if (n is ScrollEndNotification) scrollEnds++;
                      return false;
                    },
                    child: ListView.builder(
                      controller: sc,
                      itemCount: 300,
                      itemExtent: 44,
                      itemBuilder: (_, i) {
                        itemBuilds++;
                        return SizedBox(height: 44, child: Text('row-$i'));
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );

      final center = tester.getCenter(find.byType(ListView));
      mouse.hover(center);
      itemBuilds = 0;
      var prevOffset = sc.offset;
      var stalledBurstFrames = 0;
      var regressedCoastFrames = 0;
      var maxOffset = 0.0;

      for (var i = 0; i < 10; i++) {
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, 120)));
        await tester.pump(const Duration(milliseconds: 16));
        if (sc.offset <= prevOffset) stalledBurstFrames++;
        if (sc.offset > maxOffset) maxOffset = sc.offset;
        prevOffset = sc.offset;
      }

      for (var i = 0; i < 36; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (sc.offset < prevOffset) regressedCoastFrames++;
        if (sc.offset > maxOffset) maxOffset = sc.offset;
        prevOffset = sc.offset;
      }
      await tester.pumpAndSettle();

      expect(stalledBurstFrames, 0);
      expect(regressedCoastFrames, 0);
      expect(scrollStarts, 1);
      expect(scrollEnds, 1);
      expect(hostBuilds, 1);
      expect(itemBuilds, lessThanOrEqualTo(36));
      expect(maxOffset, lessThanOrEqualTo(1200.5));
      expect(sc.offset, closeTo(1200.0, 1.0));
    },
  );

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
      expect(streaming.jankPct, lessThan(35.0));
      expect(streaming.p99Ms, lessThan(72.0));
      expect(fling.jankPct, lessThan(16.0));
      expect(fling.p99Ms, lessThan(48.0));
      expect(report.warmupFrames, kWarmupFrameCount * 3);
      expect(result.streamedChars, result.expectedStreamChars);
      expect(result.threadCount, 300);
      expect(result.sidebarScrollDelta, greaterThan(0.0));
      expect(result.feedScrollDelta, greaterThan(0.0));
      expect(result.minViewportWidth, 720.0);
      expect(result.finalViewportSize, const Size(1440, 900));
      expect(report.uiFrameJankPct, greaterThanOrEqualTo(0.0));
      expect(report.uiFrameJankPct, lessThan(24.0));
      expect(report.worstScenarioP99Ms, greaterThan(0.0));
      final resizeSummary = report.scenario('viewport_resize_sweep');
      expect(resizeSummary.p99Ms, lessThan(40.0));
      expect(resizeSummary.jankPct, lessThan(20.0));
    },
    tags: const <String>['perf'],
  );
}
