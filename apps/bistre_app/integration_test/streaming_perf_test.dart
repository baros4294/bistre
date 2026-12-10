import 'dart:ui' show FrameTiming;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/bistre_controls.dart';
import 'package:bistre_app/features/chat/thinking_control.dart';
import 'package:bistre_app/features/settings/appearance_settings_view.dart';
import 'package:bistre_app/features/shell/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/main.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/gallery_harness.dart';

double _percentileMs(Iterable<Duration> values, double pct) {
  final sorted = values.map((d) => d.inMicroseconds).toList()..sort();
  if (sorted.isEmpty) return 0.0;
  return sorted[((sorted.length - 1) * pct).round()] / 1000.0;
}

Map<String, Object> _summarizeTimings(
  List<FrameTiming> timings,
) => <String, Object>{
  'frames': timings.length,
  'build_p50_ms': _percentileMs(timings.map((t) => t.buildDuration), 0.50),
  'build_p95_ms': _percentileMs(timings.map((t) => t.buildDuration), 0.95),
  'build_p99_ms': _percentileMs(timings.map((t) => t.buildDuration), 0.99),
  'raster_p50_ms': _percentileMs(timings.map((t) => t.rasterDuration), 0.50),
  'raster_p95_ms': _percentileMs(timings.map((t) => t.rasterDuration), 0.95),
  'raster_p99_ms': _percentileMs(timings.map((t) => t.rasterDuration), 0.99),
};

/// Profile-mode performance benchmark (Spec 11 §1; `flutter drive --profile`):
/// 1. Streams the ~87 KB code fence at ~120 tok/s (hard-fails UI build p99 > 16 ms).
/// 2. Exercises sidebar toggles, Thinking popover open/close, and Settings "More display
///    options" disclosure + smooth wheel scrolling, reporting per-scenario UI/Raster metrics.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('streaming 87 KB code fence and UI motion profile benchmarks', (
    WidgetTester tester,
  ) async {
    final l10n = await BistreLocalizationController.loadBundled();
    final gw = GalleryGateway(connected: true);
    final ctrl = FolioController(
      gateway: gw,
      defaultThreadTitle: l10n.t(L10nKey.shellThreadDefaultTitle),
      onLocaleSynced: l10n.setLocale,
      isDevEnvironment: true,
    );
    await ctrl.bootstrap('memory');
    await tester.pumpWidget(
      BistreApp(l10nController: l10n, folioController: ctrl),
    );
    await tester.pumpAndSettle();

    // 1. Streaming benchmark (~87 KB code fence at ~120 tok/s).
    final threadId = ctrl.activeThread!.id;
    gw.emit(RunStartedEvent(threadId: threadId, nodeId: 'probe'));
    await tester.pump();

    final line =
        '    let value_${'x' * 24} = compute_checkpoint(frames, budget);\n';
    final fence = StringBuffer('```rust\nfn probe() {\n');
    while (fence.length < 87 * 1024) {
      fence.write(line);
    }
    fence.write('}\n```\n');
    final text = fence.toString();

    final timings = <FrameTiming>[];
    void collect(List<FrameTiming> batch) => timings.addAll(batch);
    WidgetsBinding.instance.addTimingsCallback(collect);
    const chunk = 480; // ~120 tok/s at 16 ms batches with ~4 chars per token
    await binding.traceAction(() async {
      for (var i = 0; i < text.length; i += chunk) {
        final end = i + chunk > text.length ? text.length : i + chunk;
        gw.emit(
          DeltaBatchEvent(
            threadId: threadId,
            nodeId: 'probe',
            textDelta: text.substring(i, end),
          ),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
    });
    await tester.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(seconds: 2));
    WidgetsBinding.instance.removeTimingsCallback(collect);

    expect(timings, isNotEmpty, reason: 'no frame timings were reported');
    final streamSummary = _summarizeTimings(timings);
    final build = streamSummary['build_p99_ms']! as double;
    final raster = streamSummary['raster_p99_ms']! as double;
    debugPrint(
      '[BISTRE_PERF] profile_frames=${timings.length} '
      'profile_build_p99_ms=${build.toStringAsFixed(2)} '
      'profile_raster_p99_ms=${raster.toStringAsFixed(2)}',
    );
    expect(ctrl.liveTurn.value?.text.length, text.length);
    expect(
      build,
      lessThanOrEqualTo(16),
      reason: 'UI-thread build p99 is over the 16 ms hard limit (Spec 11)',
    );

    gw.emit(
      RunFinishedEvent(threadId: threadId, nodeId: 'probe', cancelled: false),
    );
    await tester.pumpAndSettle();

    // 2. Interactive UI motion benchmark: sidebar toggle, popover, and Settings disclosure.
    final motionTimings = <FrameTiming>[];
    void collectMotion(List<FrameTiming> batch) => motionTimings.addAll(batch);
    WidgetsBinding.instance.addTimingsCallback(collectMotion);

    // 2a. Sidebar open/close cycles (zero-reflow SidebarDock).
    for (var i = 0; i < 6; i++) {
      ctrl.toggleSidebar();
      for (var f = 0; f < 14; f++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
    }
    await tester.pumpAndSettle();

    // 2b. Thinking popover open/close cycles.
    final thinking = find.byType(ThinkingControl);
    if (thinking.evaluate().isNotEmpty) {
      for (var i = 0; i < 4; i++) {
        await tester.tap(thinking.first);
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(12, 12));
        await tester.pumpAndSettle();
      }
    }

    // 2c. Settings > Appearance smooth scroll + "More display options" lazy disclosure.
    ctrl.openSettings(SettingsTab.appearance);
    await tester.pumpAndSettle();
    final appearance = find.byType(AppearanceSettingsView);
    if (appearance.evaluate().isNotEmpty) {
      final scroll = find
          .descendant(of: appearance, matching: find.byType(Scrollable))
          .first;
      final pointer = TestPointer(7, PointerDeviceKind.mouse);
      pointer.hover(tester.getCenter(scroll));
      for (var i = 0; i < 6; i++) {
        await tester.sendEventToBinding(pointer.scroll(const Offset(0, 180)));
        for (var f = 0; f < 8; f++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }
      final moreLabel = l10n.t(L10nKey.settingsAppearanceMoreOptions);
      await tester.scrollUntilVisible(
        find.text(moreLabel),
        240,
        scrollable: scroll,
      );
      for (var i = 0; i < 5; i++) {
        await tester.tap(find.text(moreLabel));
        for (var f = 0; f < 14; f++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byType(BistreSwitch).first,
        180,
        scrollable: scroll,
      );
      expect(find.byType(BistreSwitch), findsWidgets);
    }

    await Future<void>.delayed(const Duration(seconds: 1));
    WidgetsBinding.instance.removeTimingsCallback(collectMotion);
    final motionSummary = _summarizeTimings(motionTimings);
    debugPrint(
      '[BISTRE_PERF] motion_frames=${motionTimings.length} '
      'motion_build_p95_ms=${(motionSummary['build_p95_ms']! as double).toStringAsFixed(2)} '
      'motion_build_p99_ms=${(motionSummary['build_p99_ms']! as double).toStringAsFixed(2)} '
      'motion_raster_p99_ms=${(motionSummary['raster_p99_ms']! as double).toStringAsFixed(2)}',
    );

    // Merge, never replace: traceAction stored the timeline under 'timeline'.
    binding.reportData = <String, dynamic>{
      ...?binding.reportData,
      'frames': timings.length,
      'build_p99_ms': build,
      'raster_p99_ms': raster,
      'streaming': streamSummary,
      'motion': motionSummary,
    };

    ctrl.dispose();
    await gw.shutdown();
  });
}
