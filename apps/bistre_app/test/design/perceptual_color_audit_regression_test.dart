import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/motion/folio_activity_indicators.dart';
import 'package:bistre_app/design/overlays/bistre_bottom_sheet.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_budget_bar.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/studio/studio_run_comparison.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

const EngineContextBreakdown _kAuditBreakdown = EngineContextBreakdown(
  categories: <EngineContextCategory>[
    EngineContextCategory(kind: 'messages', tokens: 24000),
    EngineContextCategory(kind: 'workspace_instructions', tokens: 14000),
    EngineContextCategory(kind: 'saved_memory', tokens: 9500),
    EngineContextCategory(kind: 'draft', tokens: 6000),
    EngineContextCategory(kind: 'built_in_tools', tokens: 8500),
  ],
);

List<BistreThemeData> _allBuiltInAndHighContrastThemes() => <BistreThemeData>[
  for (final preset in BistreThemePreset.presets) preset.theme,
  for (final preset in BistreThemePreset.presets)
    BistreThemeData.resolve(
      isDark: preset.theme.isDark,
      themeId: preset.id,
      highContrast: true,
    ),
];

void main() {
  test('contextSegmentPalette has zero non-critical red and meets WCAG AA across all built-in presets', () {
    var minRatio = 21.0;
    var redCount = 0;
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final surfaces = <int>[
        t.bgCanvas.toARGB32(),
        t.bgSurface.toARGB32(),
        t.bgElevated.toARGB32(),
      ];
      for (final kind in BistreContrast.contextSegmentPalette.keys) {
        final color = t.contextSegmentColor(kind).toARGB32();
        if (BistreOklch.fromArgb(color).isAggressiveRed) redCount++;
        final ratio = BistreContrast.minContrastAcross(color, surfaces);
        if (ratio < minRatio) minRatio = ratio;
      }
    }
    expect(redCount, 0);
    expect(minRatio, greaterThanOrEqualTo(4.5));
  });

  test('storageSegmentPalette avoids electric cobalt and aggressive red while meeting WCAG AA across all built-in presets', () {
    var minRatio = 21.0;
    var redCount = 0;
    var cobaltCount = 0;
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final surfaces = <int>[
        t.bgCanvas.toARGB32(),
        t.bgSurface.toARGB32(),
        t.bgElevated.toARGB32(),
      ];
      for (final kind in BistreContrast.storageSegmentPalette.keys) {
        final color = t.storageSegmentColor(kind).toARGB32();
        if (color == 0xFF1D4ED8 || color == 0xFF60A5FA) cobaltCount++;
        if (BistreOklch.fromArgb(color).isAggressiveRed) redCount++;
        final ratio = BistreContrast.minContrastAcross(color, surfaces);
        if (ratio < minRatio) minRatio = ratio;
      }
    }
    expect(cobaltCount, 0);
    expect(redCount, 0);
    expect(minRatio, greaterThanOrEqualTo(4.5));
  });

  test('contextRingTrack uses warm sepia/soot hues and stays visible across all presets including Sepia', () {
    var minElevContrast = 21.0;
    var maxChroma = 0.0;
    var hueInRange = true;
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final trackArgb = t.contextRingTrack.toARGB32();
      final oklch = BistreOklch.fromArgb(trackArgb);
      if (oklch.c > maxChroma) maxChroma = oklch.c;
      if (oklch.h < 45.0 || oklch.h > 95.0) hueInRange = false;
      final ratio = BistreContrast.contrastRatio(
        trackArgb,
        t.bgElevated.toARGB32(),
      );
      if (ratio < minElevContrast) minElevContrast = ratio;
    }
    expect(hueInRange, isTrue);
    expect(maxChroma, lessThanOrEqualTo(0.03));
    expect(minElevContrast, greaterThanOrEqualTo(1.55));
  });

  testWidgets(
    'BistreBottomSheet grab handle and High Contrast FolioProgressBar avoid alpha-faded low-contrast tokens',
    (tester) async {
      var minNormalHandle = 21.0;
      var minHcHandle = 21.0;
      var allTracksOpaque = true;
      for (final theme in _allBuiltInAndHighContrastThemes()) {
        await pumpFresh(
          tester,
          Column(
            children: [
              const FolioProgressBar(progress: 0.5, semanticsLabel: 'Progress'),
              Expanded(
                child: BistreBottomSheet(
                  onDismiss: () {},
                  child: const SizedBox(height: 120),
                ),
              ),
            ],
          ),
          theme: theme,
          size: const Size(360, 640),
          settle: true,
        );
        final handleBox = tester.widget<DecoratedBox>(
          find.byKey(const Key('bistre_sheet_grab_handle')),
        );
        final handleColor = (handleBox.decoration as BoxDecoration).color!;
        final ratio = BistreContrast.contrastRatio(
          handleColor.toARGB32(),
          theme.bgElevated.toARGB32(),
        );
        if (theme.reducedEffects) {
          if (ratio < minHcHandle) minHcHandle = ratio;
          final barBox = tester.widget<DecoratedBox>(
            find.descendant(
              of: find.byType(FolioProgressBar),
              matching: find.byType(DecoratedBox),
            ),
          );
          final barColor = (barBox.decoration as BoxDecoration).color!;
          if (barColor.a < 0.99) allTracksOpaque = false;
        } else {
          if (ratio < minNormalHandle) minNormalHandle = ratio;
        }
      }
      expect(minNormalHandle, greaterThanOrEqualTo(3.0));
      expect(minHcHandle, greaterThanOrEqualTo(7.0));
      expect(allTracksOpaque, isTrue);
    },
  );

  testWidgets(
    'StudioRunComparisonLedger renders positive metric deltas in statusWarn instead of statusErr',
    (tester) async {
      final refMs = DateTime(2026, 12, 27, 14, 35).millisecondsSinceEpoch;
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final t1 = gw.seedThread(title: 'Base run', updatedAtMs: refMs - 60000);
      final t2 = gw.seedThread(title: 'Cand run', updatedAtMs: refMs);
      final runs = <EngineAgentRun>[
        EngineAgentRun(
          id: 'run-a',
          threadId: t1.id,
          rootNodeId: 'root-a',
          mode: 'act',
          status: EngineRunStatus.completed,
          stepIndex: 2,
          maxSteps: 10,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: refMs - 60000,
          costMicros: 5000,
          createdAtMs: refMs - 64000,
          updatedAtMs: refMs - 60000,
        ),
        EngineAgentRun(
          id: 'run-b',
          threadId: t2.id,
          rootNodeId: 'root-b',
          mode: 'act',
          status: EngineRunStatus.completed,
          stepIndex: 5,
          maxSteps: 10,
          unattendedPolicy: 'ask',
          lastHeartbeatMs: refMs,
          costMicros: 15000,
          createdAtMs: refMs - 14000,
          updatedAtMs: refMs,
        ),
      ];
      gw.on<List<EngineAgentRun>>('listAgentRuns', (_) => runs);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      for (final theme in <BistreThemeData>[
        BistreThemeData.warmSepia,
        BistreThemeData.warmDark,
        BistreThemeData.resolve(
          isDark: true,
          themeId: 'pure_black',
          highContrast: true,
        ),
      ]) {
        await pumpFresh(
          tester,
          StudioRunComparisonLedger(
            runs: runs,
            controller: ctrl,
            initialBaselineId: 'run-a',
            initialCandidateId: 'run-b',
            reduceMotionOverride: true,
          ),
          theme: theme,
          size: const Size(860, 720),
          settle: true,
        );
        final deltaFinder = find.text('+3');
        expect(deltaFinder, findsOneWidget);
        final deltaText = tester.widget<Text>(deltaFinder);
        expect(deltaText.style?.color, theme.statusWarn);
        expect(deltaText.style?.color, isNot(theme.statusErr));
      }
    },
  );

  testWidgets(
    'Context breakdown meter stays opaque and overflow-free across all presets, High Contrast, AR RTL, VI, 320 dp, and 200% scale',
    (tester) async {
      final cases = <(BistreThemeData, Size, double, String)>[
        (BistreThemeData.warmSepia, const Size(320, 640), 1.0, 'en'),
        (
          BistreThemePreset.tryById('sepia')!.theme,
          const Size(360, 780),
          2.0,
          'vi',
        ),
        (BistreThemeData.warmDark, const Size(360, 780), 1.5, 'ar'),
        (
          BistreThemePreset.tryById('pure_black')!.theme,
          const Size(320, 640),
          1.0,
          'en',
        ),
        (
          BistreThemeData.resolve(
            isDark: true,
            themeId: 'night',
            highContrast: true,
          ),
          const Size(360, 780),
          2.0,
          'ar',
        ),
      ];
      var allMetersOpaque = true;
      for (final (theme, size, scale, locale) in cases) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: Column(
              children: [
                const ContextGaugeRing(
                  usage: _kAuditBreakdown,
                  limitTokens: 128000,
                ),
                ContextBreakdownPanel(
                  breakdown: _kAuditBreakdown,
                  limitTokens: 128000,
                  sessionSpendMicros: 0,
                  uploadedFilesCount: 0,
                  onClose: () {},
                ),
              ],
            ),
          ),
          theme: theme,
          size: size,
          textScale: scale,
          locale: locale,
          settle: true,
        );
        final meter = tester.widget<ContextBudgetMeter>(
          find.byType(ContextBudgetMeter),
        );
        if (meter.trackColor.a < 0.99) allMetersOpaque = false;
        expect(tester.takeException(), isNull);
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(allMetersOpaque, isTrue);
    },
  );
}
