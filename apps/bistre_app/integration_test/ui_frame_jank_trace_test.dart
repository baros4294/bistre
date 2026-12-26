import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/perf/ui_frame_jank_trace.dart';

/// Profile-mode 3-scenario deterministic UI frame-jank trace (`flutter drive --profile`):
/// - Scenario A: Markdown/code-fence streaming with autoscroll
/// - Scenario B: 300-thread / heavy-message scroll fling
/// - Scenario C: Live viewport resize sweep (`1440x900` -> `720x900` -> `1440x900`)
///
/// Uses `FrameTiming.buildDuration` (`<= 8.0 ms` worst-scenario p99 gate) on headless CI
/// (where rasterization is software/no-GPU) and `FrameTiming.totalSpan` on GPU runs.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('3-scenario deterministic UI frame-jank trace (profile)', (
    WidgetTester tester,
  ) async {
    final timingMode = resolvePerfTimingMode();
    final l10n = await BistreLocalizationController.loadBundled();

    late UiFrameJankTraceResult result;
    await binding.traceAction(() async {
      result = await runUiFrameJankTrace(
        tester,
        l10n: l10n,
        timingMode: timingMode,
        useFrameTimingsCallback: true,
      );
    });

    final report = result.report;
    debugPrint(report.formatPerfLine());

    // Merge, never replace: traceAction stored the timeline under 'timeline'.
    binding.reportData = <String, dynamic>{
      ...?binding.reportData,
      ...report.toJson(),
    };

    expect(
      report.activeFrames,
      greaterThan(0),
      reason: 'no active frame timings were reported',
    );
    expect(result.streamedChars, result.expectedStreamChars);
    expect(result.threadCount, 300);
    expect(result.minViewportWidth, 720.0);
    expect(result.finalViewportSize, const Size(1440, 900));
    expect(
      report.worstScenarioP99Ms,
      lessThanOrEqualTo(timingMode.p99GateMs),
      reason:
          'worst_scenario_p99_ms (${report.worstScenarioP99Ms.toStringAsFixed(2)} ms in '
          '${report.worstScenarioId}) exceeded ${timingMode.p99GateMs} ms '
          '(${timingMode.wireName} mode)',
    );
  });
}
