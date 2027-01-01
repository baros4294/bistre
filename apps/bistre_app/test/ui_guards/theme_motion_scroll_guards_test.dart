import 'dart:math' as math;

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/layout/bistre_searchable_ledger.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/feed/folio_message_feed.dart';
import 'package:bistre_app/features/chat/timeline/turn_timeline.dart';
import 'package:bistre_app/features/chat/timeline/unified_thinking_tool_drawer.dart';
import 'package:bistre_app/features/settings/providers/provider_create_panel.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/provider_presets_fixture.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'ui_guard_helpers.dart';

void main() {
  test('Guard 5: static APCA Lc floors across all surfaces, critical-red', () {
    var minPrimaryLc = 108.0;
    var minSecondaryLc = 108.0;
    var minMutedLc = 108.0;
    var minStatusErrLc = 108.0;
    var minBorderControlLc = 108.0;
    var minHairlineLc = 108.0;
    var nonCriticalRedCount = 0;

    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final surfaces = <int>[
        t.bgCanvas.toARGB32(),
        t.bgSurface.toARGB32(),
        t.bgElevated.toARGB32(),
      ];
      for (final bg in surfaces) {
        final primaryLc = BistreContrast.apcaAbsLc(t.inkPrimary.toARGB32(), bg);
        final secondaryLc = BistreContrast.apcaAbsLc(
          t.inkSecondary.toARGB32(),
          bg,
        );
        final mutedLc = BistreContrast.apcaAbsLc(t.inkMuted.toARGB32(), bg);
        final statusErrLc = BistreContrast.apcaAbsLc(
          t.statusErr.toARGB32(),
          bg,
        );
        final borderControlLc = BistreContrast.apcaAbsLc(
          t.borderControl.toARGB32(),
          bg,
        );
        final compositedHairline = BistreContrast.alphaBlend(
          t.borderHairline.toARGB32(),
          bg,
        );
        final hairlineLc = BistreContrast.apcaAbsLc(compositedHairline, bg);
        if (primaryLc < minPrimaryLc) minPrimaryLc = primaryLc;
        if (secondaryLc < minSecondaryLc) minSecondaryLc = secondaryLc;
        if (mutedLc < minMutedLc) minMutedLc = mutedLc;
        if (statusErrLc < minStatusErrLc) minStatusErrLc = statusErrLc;
        if (borderControlLc < minBorderControlLc) {
          minBorderControlLc = borderControlLc;
        }
        if (hairlineLc < minHairlineLc) minHairlineLc = hairlineLc;
      }

      for (final color in <Color>[
        t.accentWax,
        t.accentBrass,
        t.bgCanvas,
        t.bgSurface,
        t.bgElevated,
        t.inkPrimary,
        t.inkSecondary,
        t.inkMuted,
        t.statusOk,
        t.statusWarn,
      ]) {
        final oklch = BistreOklch.fromArgb(color.toARGB32());
        if (oklch.h >= 10.0 && oklch.h <= 35.0 && oklch.c > 0.08) {
          nonCriticalRedCount++;
        }
      }
    }

    expect(minPrimaryLc, greaterThanOrEqualTo(75.0));
    expect(minSecondaryLc, greaterThanOrEqualTo(60.0));
    expect(minMutedLc, greaterThanOrEqualTo(45.0));
    expect(minStatusErrLc, greaterThanOrEqualTo(60.0));
    expect(minBorderControlLc, greaterThanOrEqualTo(15.0));
    expect(minHairlineLc, greaterThanOrEqualTo(15.0));
    expect(nonCriticalRedCount, 0);
  });

  testWidgets(
    'Guard 7a: motion springs are critically damped, routes obey reduceMotion',
    (tester) async {
      for (final spring in <SpringDescription>[
        BistreMotion.pressScaleSpring,
        BistreMotion.hoverLiftSpring,
        BistreMotion.sliderThumbSpring,
        BistreMotion.segmentedPillSpring,
        BistreMotion.disclosureSpring,
        BistreMotion.toastPopSpring,
        BistreMotion.drawerSettleSpring,
      ]) {
        final criticalDamping = 2.0 * math.sqrt(spring.stiffness * spring.mass);
        expect(
          spring.damping,
          greaterThanOrEqualTo(criticalDamping - 1e-6),
          reason: 'All BistreMotion springs must be critically damped (zero bounce/overshoot).',
        );
      }

      expect(BistreMotion.open, greaterThan(Duration.zero));
      expect(BistreMotion.close, greaterThan(Duration.zero));
      expect(BistreMotion.accordion, greaterThan(Duration.zero));
      expect(BistreMotion.sidebar, greaterThan(Duration.zero));

      final smoothRoute = BistrePageRoute<void>(
        pageBuilder: (_) => const SizedBox.shrink(),
      );
      final reducedRoute = BistrePageRoute<void>(
        reduceMotion: true,
        pageBuilder: (_) => const SizedBox.shrink(),
      );
      expect(smoothRoute.transitionDuration, BistreMotion.open);
      expect(smoothRoute.reverseTransitionDuration, BistreMotion.close);
      expect(reducedRoute.transitionDuration, Duration.zero);
      expect(reducedRoute.reverseTransitionDuration, Duration.zero);

      late Duration openEnabled;
      late Duration openReduced;
      await pumpFresh(
        tester,
        Builder(
          builder: (context) {
            openEnabled = BistreMotion.duration(context, BistreMotion.open);
            return MediaQuery(
              data: const MediaQueryData(disableAnimations: true),
              child: Builder(
                builder: (reducedContext) {
                  openReduced = BistreMotion.duration(
                    reducedContext,
                    BistreMotion.open,
                  );
                  return const SizedBox.shrink();
                },
              ),
            );
          },
        ),
        size: const Size(400, 200),
        settle: true,
      );
      expect(openEnabled, BistreMotion.open);
      expect(openReduced, Duration.zero);
    },
  );

  testWidgets(
    'Guard 7b: DisclosureReveal animates smoothly, snaps under reduceMotion',
    (tester) async {
      final openNotifier = ValueNotifier<bool>(false);
      addTearDown(openNotifier.dispose);

      await pumpFresh(
        tester,
        Align(
          alignment: AlignmentDirectional.topStart,
          child: ValueListenableBuilder<bool>(
            valueListenable: openNotifier,
            builder: (context, open, _) => DisclosureReveal(
              key: const Key('guard7_disclosure'),
              open: open,
              child: const SizedBox(width: 240, height: 120),
            ),
          ),
        ),
        size: const Size(400, 300),
        settle: true,
      );
      expect(
        tester.getSize(find.byKey(const Key('guard7_disclosure'))).height,
        0.0,
      );

      openNotifier.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      final midHeight = tester
          .getSize(find.byKey(const Key('guard7_disclosure')))
          .height;
      expect(midHeight, greaterThan(0.0));
      expect(midHeight, lessThan(120.0));

      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byKey(const Key('guard7_disclosure'))).height,
        closeTo(120.0, 0.5),
      );

      openNotifier.value = false;
      await tester.pumpAndSettle();

      await pumpFresh(
        tester,
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Align(
            alignment: AlignmentDirectional.topStart,
            child: ValueListenableBuilder<bool>(
              valueListenable: openNotifier,
              builder: (context, open, _) => DisclosureReveal(
                key: const Key('guard7_disclosure_reduced'),
                open: open,
                child: const SizedBox(width: 240, height: 120),
              ),
            ),
          ),
        ),
        size: const Size(400, 300),
        settle: true,
      );
      openNotifier.value = true;
      await tester.pump();
      expect(
        tester
            .getSize(find.byKey(const Key('guard7_disclosure_reduced')))
            .height,
        closeTo(120.0, 0.5),
      );
    },
  );

  testWidgets(
    'Guard 7c: twilight theme crossfade, letterpress key-travel, and 3D perspective settle obey reduceMotion',
    (tester) async {
      final mid = BistreThemeData.lerp(
        BistreThemeData.warmSepia,
        BistreThemeData.warmDark,
        0.5,
      );
      expect(mid.bgCanvas, isNot(BistreThemeData.warmSepia.bgCanvas));
      expect(mid.bgCanvas, isNot(BistreThemeData.warmDark.bgCanvas));

      final themeNotifier = ValueNotifier<BistreThemeData>(
        BistreThemeData.warmSepia,
      );
      addTearDown(themeNotifier.dispose);
      late Color observedBg;
      await pumpFresh(
        tester,
        ValueListenableBuilder<BistreThemeData>(
          valueListenable: themeNotifier,
          builder: (_, data, _) => AnimatedBistreTheme(
            data: data,
            builder: (ctx, t) {
              observedBg = t.bgCanvas;
              return ColoredBox(color: t.bgCanvas);
            },
          ),
        ),
        size: const Size(200, 120),
        settle: true,
      );
      themeNotifier.value = BistreThemeData.warmDark;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(observedBg, isNot(BistreThemeData.warmSepia.bgCanvas));
      expect(observedBg, isNot(BistreThemeData.warmDark.bgCanvas));
      await tester.pumpAndSettle();
      expect(observedBg, BistreThemeData.warmDark.bgCanvas);

      final pressed = ValueNotifier<bool>(false);
      addTearDown(pressed.dispose);
      await pumpFresh(
        tester,
        ValueListenableBuilder<bool>(
          valueListenable: pressed,
          builder: (_, p, _) => Center(
            child: PressFeedback(
              pressed: p,
              pressScale: 0.978,
              child: const SizedBox(
                key: Key('guard7c_keycap'),
                width: 80,
                height: 36,
              ),
            ),
          ),
        ),
        size: const Size(240, 120),
        settle: true,
      );
      final restY = tester
          .getTopLeft(find.byKey(const Key('guard7c_keycap')))
          .dy;
      pressed.value = true;
      await tester.pump();
      final downY = tester
          .getTopLeft(find.byKey(const Key('guard7c_keycap')))
          .dy;
      expect(downY, greaterThan(restY));
      pressed.value = false;
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.byKey(const Key('guard7c_keycap'))).dy,
        closeTo(restY, 0.2),
      );

      final progress = ValueNotifier<double>(0.5);
      addTearDown(progress.dispose);
      await pumpFresh(
        tester,
        ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (_, v, _) => bistreScaleSlideTransition(
            progress: AlwaysStoppedAnimation<double>(v),
            scaleAlignment: Alignment.center,
            beginScale: 0.935,
            dyBegin: 0.03,
            perspectiveTilt: 0.052,
            child: const SizedBox(width: 80, height: 40),
          ),
        ),
        size: const Size(240, 120),
        settle: true,
      );
      final midTransform = tester.widget<Transform>(find.byType(Transform));
      expect(midTransform.transform.entry(3, 2), closeTo(0.0012, 1e-6));
      progress.value = 1.0;
      await tester.pump();
      expect(
        tester.widget<Transform>(find.byType(Transform)).transform,
        Matrix4.identity(),
      );
    },
  );

  testWidgets('Guard 8: live shell installs BistreScrollBehavior zero-bounce', (
    tester,
  ) async {
    final harness = await ShellHarness.pump(
      tester,
      gateway: seedBranchedGateway(),
    );
    addTearDown(harness.dispose);
    final feedContext = tester.element(find.byType(FolioMessageFeed));
    final activeBehavior = ScrollConfiguration.of(feedContext);
    final activePhysics = activeBehavior.getScrollPhysics(feedContext);

    expect(activeBehavior, isA<BistreScrollBehavior>());
    expect(activePhysics, isA<BistreSmoothScrollPhysics>());
    expect(activePhysics, isNot(isA<BouncingScrollPhysics>()));
    expect(activePhysics.parent, isNot(isA<BouncingScrollPhysics>()));
  });

  testWidgets(
    'Guard 9: provider preset picker renders vertical fuzzy catalog',
    (tester) async {
      await pumpFresh(
        tester,
        Builder(
          builder: (context) => SizedBox(
            width: 320,
            child: buildProviderPresetPicker(
              BistreLocalizations.of(context),
              kTestProviderPresets,
              selectedDialect: 'openai',
              selectedIconSlug: 'openai',
              onSelected: (_) {},
            ),
          ),
        ),
        size: const Size(480, 320),
        settle: true,
      );

      final picker = tester
          .widget<BistreSearchableLedger<EngineProviderPreset>>(
            find.byType(BistreSearchableLedger<EngineProviderPreset>),
          );
      expect(picker.items, kTestProviderPresets);
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('Custom'), findsOneWidget);
    },
  );

  testWidgets(
    'Guard 23: rendered numeric telemetry uses FontFeature.tabularFigures',
    (tester) async {
      const breakdown = EngineContextBreakdown(
        totalSent: 18420,
        limitTokens: 128000,
        promptCacheHitPct: 64,
        estimatedRequestCostMicros: 12500,
        categories: <EngineContextCategory>[
          EngineContextCategory(kind: 'system', tokens: 2400),
          EngineContextCategory(kind: 'messages', tokens: 16020, count: 8),
        ],
      );
      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SizedBox(
                width: 360,
                child: ContextBreakdownPanel(
                  key: const Key('guard23_context_panel'),
                  breakdown: breakdown,
                  limitTokens: 128000,
                  sessionSpendMicros: 45200,
                  uploadedFilesCount: 2,
                  reduceMotionOverride: true,
                  onClose: () {},
                ),
              ),
              SizedBox(
                width: 480,
                child: UnifiedThinkingToolDrawer(
                  key: const Key('guard23_thinking_drawer'),
                  steps: const <TurnTimelineStep>[
                    ThoughtTimelineStep(
                      id: 'th-1',
                      index: 0,
                      text: 'Checked checkpoint latency.',
                      durationMs: 2100,
                    ),
                  ],
                  totalDurationMs: 2100,
                  reduceMotionOverride: true,
                  onCopyCode: (_) {},
                ),
              ),
            ],
          ),
        ),
        size: const Size(640, 800),
        settle: true,
      );

      expectRenderedTabularTelemetry(
        tester,
        find.byKey(const Key('guard23_context_panel')),
      );
      expectRenderedTabularTelemetry(
        tester,
        find.byKey(const Key('guard23_thinking_drawer')),
      );

      await pumpFresh(
        tester,
        const Text(
          '42 ms',
          key: Key('guard23_bad_telemetry'),
          style: TextStyle(fontSize: 12),
        ),
        size: const Size(200, 60),
        settle: true,
      );
      final negative = inspectRenderedTabularTelemetry(
        tester,
        find.byKey(const Key('guard23_bad_telemetry')),
      );
      expect(negative.matched, 1);
      expect(negative.violations, hasLength(1));
    },
  );
}
