import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/composer/context_gauge_ring.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

ContextGaugePainter _ringPainter(WidgetTester t) =>
    t
            .widget<CustomPaint>(
              find.descendant(
                of: find.byType(ContextGaugeRing),
                matching: find.byWidgetPredicate(
                  (w) => w is CustomPaint && w.painter is ContextGaugePainter,
                ),
              ),
            )
            .painter!
        as ContextGaugePainter;

void main() {
  testWidgets(
    'ContextGaugeRing interpolates arc over VSYNC frames and snaps under reducedEffects',
    (t) async {
      const start = EngineContextBreakdown(
        categories: [EngineContextCategory(kind: 'messages', tokens: 20000)],
        totalSent: 20000,
        limitTokens: 100000,
      );
      const end = EngineContextBreakdown(
        categories: [EngineContextCategory(kind: 'messages', tokens: 80000)],
        totalSent: 80000,
        limitTokens: 100000,
      );
      final usage = ValueNotifier<EngineContextBreakdown>(start);
      addTearDown(usage.dispose);

      await pumpThemed(
        t,
        ValueListenableBuilder<EngineContextBreakdown>(
          valueListenable: usage,
          builder: (_, b, _) => ContextGaugeRing(usage: b, limitTokens: 100000),
        ),
      );
      expect(_ringPainter(t).fraction, closeTo(0.20, 0.001));

      usage.value = end;
      await t.pump();
      await t.pump(const Duration(milliseconds: 64));
      final mid = _ringPainter(t).fraction;
      expect(mid, greaterThan(0.25));
      expect(mid, lessThan(0.78));

      await t.pumpAndSettle();
      expect(_ringPainter(t).fraction, closeTo(0.80, 0.001));

      // Reduced motion snaps immediately on the next frame.
      usage.value = start;
      await pumpThemed(
        t,
        ValueListenableBuilder<EngineContextBreakdown>(
          valueListenable: usage,
          builder: (_, b, _) => ContextGaugeRing(usage: b, limitTokens: 100000),
        ),
        theme: BistreThemeData.resolve(isDark: false, reducedEffects: true),
      );
      usage.value = end;
      await t.pump();
      expect(_ringPainter(t).fraction, closeTo(0.80, 0.001));
    },
  );

  testWidgets(
    'ContextGaugeRing and ContextBreakdownPanel shift threshold ink across calm, caution, and critical',
    (t) async {
      const theme = BistreThemeData.warmSepia;
      expect(contextFillLevelFor(0.40), ContextFillLevel.calm);
      expect(contextFillLevelFor(0.75), ContextFillLevel.caution);
      expect(contextFillLevelFor(0.92), ContextFillLevel.critical);
      expect(
        contextFillLevelFor(0.10, overLimit: true),
        ContextFillLevel.critical,
      );

      for (final (tokens, expectedColor) in <(int, Color)>[
        (30000, theme.inkMuted),
        (80000, theme.statusWarn),
        (95000, theme.statusErr),
      ]) {
        final b = EngineContextBreakdown(
          categories: [EngineContextCategory(kind: 'messages', tokens: tokens)],
          totalSent: tokens,
          limitTokens: 100000,
        );
        await pumpThemed(
          t,
          ContextGaugeRing(usage: b, limitTokens: 100000),
          withOverlay: false,
        );
        final text = t.widget<Text>(
          find.descendant(
            of: find.byType(ContextGaugeRing),
            matching: find.byType(Text),
          ),
        );
        expect(text.style?.color, expectedColor);
      }

      // Opening the popover morphs ContextGaugePainter.activeProgress smoothly to 1.0.
      const openBreakdown = EngineContextBreakdown(
        categories: [EngineContextCategory(kind: 'messages', tokens: 30000)],
        totalSent: 30000,
        limitTokens: 100000,
      );
      await pumpThemed(
        t,
        const ContextGaugeRing(usage: openBreakdown, limitTokens: 100000),
      );
      expect(_ringPainter(t).activeProgress, closeTo(0.0, 0.001));
      await t.tap(find.byType(ContextGaugeRing));
      await t.pump();
      await t.pump(const Duration(milliseconds: 48));
      expect(_ringPainter(t).activeProgress, greaterThan(0.1));
      await t.pumpAndSettle();
      expect(_ringPainter(t).activeProgress, closeTo(1.0, 0.001));
    },
  );

  testWidgets(
    'ContextBreakdownPanel uses flush 3px hairline meter, zero cache pill box, and survives 4 presets, High Contrast, AR/VI, 320dp, 200%',
    (t) async {
      const b = EngineContextBreakdown(
        categories: [
          EngineContextCategory(kind: 'system_prompt', tokens: 4000),
          EngineContextCategory(kind: 'built_in_tools', tokens: 6000, count: 4),
          EngineContextCategory(kind: 'messages', tokens: 78000, count: 14),
        ],
        totalSent: 88000,
        limitTokens: 100000,
        reserveTokens: 4000,
        estimatedRequestCostMicros: 12400,
        promptCacheHitPct: 86,
      );

      await pumpThemed(
        t,
        SizedBox(
          width: 360,
          child: ContextBreakdownPanel(
            breakdown: b,
            limitTokens: 100000,
            sessionSpendMicros: 54000,
            uploadedFilesCount: 1,
            onClose: () {},
            onShorten: () {},
            onOpenPrices: () {},
          ),
        ),
        size: const Size(420, 760),
        withOverlay: false,
      );
      // 3 px flush borderless hairline meter exists without ClipRRect capsule tube.
      final meterBox = find.descendant(
        of: find.byType(ContextBreakdownPanel),
        matching: find.byWidgetPredicate((w) => w is SizedBox && w.height == 3),
      );
      expect(meterBox, findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ContextBreakdownPanel),
          matching: find.byType(ClipRRect),
        ),
        findsNothing,
      );
      expect(find.byType(FolioDivider), findsAtLeastNWidgets(4));

      // Matrix: all 4 presets + High Contrast + AR RTL + VI + 320dp phone at 200% text scale.
      final cases = <(BistreThemeData, String, Size, double)>[
        for (final preset in BistreThemePreset.presets)
          (preset.theme, 'en', const Size(320, 760), 2.0),
        (
          BistreThemeData.resolve(isDark: true, highContrast: true),
          'ar',
          const Size(320, 760),
          2.0,
        ),
        (BistreThemeData.warmSepia, 'vi', const Size(320, 760), 2.0),
      ];
      for (final (theme, locale, size, scale) in cases) {
        await pumpThemed(
          t,
          SingleChildScrollView(
            child: ContextBreakdownPanel(
              breakdown: b,
              limitTokens: 100000,
              sessionSpendMicros: 54000,
              uploadedFilesCount: 1,
              onClose: () {},
              onShorten: () {},
              onOpenPrices: () {},
            ),
          ),
          theme: theme,
          locale: locale,
          size: size,
          textScale: scale,
          withOverlay: false,
        );
        expect(t.takeException(), isNull);
      }
    },
  );
}
