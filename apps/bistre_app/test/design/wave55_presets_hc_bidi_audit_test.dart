import 'package:bistre_app/bridge/action_stream.dart';
import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/layout/formatters.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/primitives/ink_text_style.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/context_breakdown_popover.dart';
import 'package:bistre_app/features/chat/feed/branch_compare_header.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

double _cr(Color fg, Color bg) =>
    BistreContrast.contrastRatio(fg.toARGB32(), bg.toARGB32());

Widget _host(
  Widget child, {
  required BistreThemeData theme,
  BistreLocalizationController? l10n,
  Size size = const Size(960, 640),
  double textScale = 1.0,
}) {
  final controller = l10n ?? BistreLocalizationController();
  return MediaQuery(
    data: MediaQueryData(size: size, textScaler: TextScaler.linear(textScale)),
    child: BistreLocalizations(
      controller: controller,
      child: Directionality(
        textDirection: controller.textDirection,
        child: BistreTheme(
          data: theme,
          child: Align(alignment: Alignment.topCenter, child: child),
        ),
      ),
    ),
  );
}

void main() {
  test('Wave 55: All 4 presets maintain crisp obsidian/parchment steps, anti-muddy dark chroma, and WCAG AA/AAA ink', () {
    for (final preset in BistreThemePreset.presets) {
      final t = preset.theme;
      final hoverSurf = Color(
        BistreContrast.alphaBlend(
          t.hoverTint.toARGB32(),
          t.bgSurface.toARGB32(),
        ),
      );
      final surfaces = <Color>[
        t.bgCanvas,
        t.bgSurface,
        t.bgElevated,
        hoverSurf,
      ];
      expect(
        _cr(t.bgSurface, t.bgCanvas),
        greaterThanOrEqualTo(1.08),
        reason: '${preset.id} bgSurface must step cleanly from bgCanvas',
      );
      expect(
        _cr(t.bgElevated, t.bgSurface),
        greaterThanOrEqualTo(1.08),
        reason: '${preset.id} bgElevated must step cleanly from bgSurface',
      );
      for (final bg in surfaces) {
        expect(_cr(t.inkPrimary, bg), greaterThanOrEqualTo(10.0));
        expect(_cr(t.inkSecondary, bg), greaterThanOrEqualTo(6.0));
        expect(_cr(t.inkMuted, bg), greaterThanOrEqualTo(4.5));
        expect(_cr(t.accentWax, bg), greaterThanOrEqualTo(4.5));
        expect(_cr(t.accentBrass, bg), greaterThanOrEqualTo(4.5));
        expect(_cr(t.statusOk, bg), greaterThanOrEqualTo(4.5));
        expect(_cr(t.statusWarn, bg), greaterThanOrEqualTo(4.5));
        expect(_cr(t.statusErr, bg), greaterThanOrEqualTo(4.5));
      }
      expect(_cr(t.onAccentWax, t.accentWax), greaterThanOrEqualTo(7.0));
      expect(_cr(t.borderControl, t.bgElevated), greaterThanOrEqualTo(3.5));
      if (t.isDark) {
        // Keep dark surfaces in restrained warm obsidian-charcoal (never muddy high-chroma brown).
        for (final s in <Color>[t.bgCanvas, t.bgSurface, t.bgElevated]) {
          final r = (s.toARGB32() >> 16) & 0xFF;
          final b = s.toARGB32() & 0xFF;
          expect((r - b).abs(), lessThanOrEqualTo(8));
        }
        final syn = BistreSyntaxPalette.espressoAmber;
        final codeBg = t.codeBg!;
        for (final tok in <Color>[
          syn.base,
          syn.comment,
          syn.string,
          syn.keyword,
          syn.typeOrNumber,
          syn.function,
        ]) {
          expect(_cr(tok, codeBg), greaterThanOrEqualTo(4.5));
        }
      }
    }
    final oled = BistreThemeData.resolve(isDark: true, themeId: 'pure_black');
    expect(oled.bgCanvas, const Color(0xFF060606));
    expect(oled.selectionFill.a, greaterThan(0.20));
    expect(oled.hoverTint.a, greaterThan(0.08));

    const night = BistreThemeData.warmDark;
    expect(
      BistreContrast.relativeLuminance(night.codeBg!.toARGB32()),
      lessThan(BistreContrast.relativeLuminance(night.bgCanvas.toARGB32())),
      reason: 'night codeBg must recess cleanly below bgCanvas like day mode',
    );
    expect(
      _cr(night.bgElevated, night.bgCanvas),
      greaterThanOrEqualTo(1.25),
      reason: 'night bgElevated must lift unmistakably above bgCanvas',
    );

    const day = BistreThemeData.warmSepia;
    for (final s in <Color>[
      day.bgCanvas,
      day.bgSurface,
      day.bgElevated,
      day.codeBg!,
    ]) {
      final r = (s.toARGB32() >> 16) & 0xFF;
      final b = s.toARGB32() & 0xFF;
      expect(
        (r - b).abs(),
        lessThanOrEqualTo(8),
        reason:
            'day surfaces must stay crisp gallery-paper without yellow cast',
      );
    }
    expect(
      _cr(day.inkPrimary, day.bgCanvas),
      greaterThanOrEqualTo(12.0),
      reason: 'day inkPrimary must exceed AAA 12:1 on gallery-paper canvas',
    );
    expect(
      BistreContrast.relativeLuminance(day.codeBg!.toARGB32()),
      lessThan(BistreContrast.relativeLuminance(day.bgCanvas.toARGB32())),
      reason: 'day codeBg must recess cleanly below bgCanvas',
    );
    expect(
      BistreContrast.relativeLuminance(day.bgElevated.toARGB32()),
      greaterThan(BistreContrast.relativeLuminance(day.bgCanvas.toARGB32())),
      reason: 'day bgElevated must lift cleanly above bgCanvas',
    );
    final lightSyn = BistreSyntaxPalette.sepiaWarm;
    for (final tok in <Color>[
      lightSyn.base,
      lightSyn.comment,
      lightSyn.string,
      lightSyn.keyword,
      lightSyn.typeOrNumber,
      lightSyn.function,
    ]) {
      expect(_cr(tok, day.codeBg!), greaterThanOrEqualTo(5.5));
      expect(_cr(tok, lightSyn.background), greaterThanOrEqualTo(6.0));
    }
    final warmPaper = BistreThemePreset.tryById('deep_sepia')!.theme;
    final wpR = (warmPaper.bgCanvas.toARGB32() >> 16) & 0xFF;
    final wpB = warmPaper.bgCanvas.toARGB32() & 0xFF;
    expect(
      wpR - wpB,
      greaterThanOrEqualTo(16),
      reason: 'deep_sepia owns the noticeably warm parchment tint',
    );
  });

  test('Wave 55: High Contrast enforces AAA ink/accent and clean borderControl > borderHairline across all 4 presets', () {
    for (final preset in BistreThemePreset.presets) {
      final hc = BistreThemeData.resolve(
        isDark: preset.theme.isDark,
        themeId: preset.id,
        highContrast: true,
        reducedEffects: true,
      );
      final ctrlCr = _cr(hc.borderControl, hc.bgSurface);
      final hairCr = _cr(hc.borderHairline, hc.bgSurface);
      expect(
        _cr(hc.inkPrimary, hc.bgElevated),
        greaterThanOrEqualTo(7.0),
        reason: '${preset.id} HC inkPrimary must hit AAA',
      );
      expect(
        _cr(hc.inkMuted, hc.bgElevated),
        greaterThanOrEqualTo(4.5),
        reason: '${preset.id} HC inkMuted must hit AA',
      );
      expect(
        _cr(hc.onAccentWax, hc.accentWax),
        greaterThanOrEqualTo(7.0),
        reason: '${preset.id} HC onAccentWax must hit AAA',
      );
      expect(
        ctrlCr,
        greaterThanOrEqualTo(4.5),
        reason: '${preset.id} HC borderControl must hit >= 4.5:1',
      );
      expect(
        hairCr,
        greaterThanOrEqualTo(3.0),
        reason: '${preset.id} HC borderHairline must hit >= 3.0:1',
      );
      expect(
        ctrlCr,
        greaterThan(hairCr),
        reason: '${preset.id} HC borderControl must be stronger than hairline',
      );
      expect(menuFocusBorder(hc, focused: true).top.color, hc.borderControl);
    }
  });

  testWidgets(
    'Wave 55: Arabic RTL preserves cursive joins and isolates numeric ratios/percentages/diffs LTR',
    (tester) async {
      final ar = BistreLocalizationController(initialLocale: 'ar');
      await tester.runAsync(() => ar.setLocaleAndLoad('ar'));
      await tester.pump();
      final theme = BistreThemeData.resolve(
        isDark: true,
        themeId: 'pure_black',
      );
      final gauge = formatContextGaugeShort(ar, used: 143000, limit: 128000);
      expect(gauge, contains('\u2066'));
      expect(gauge, contains('/'));
      expect(formatMicrosUsd(1250000, isolateLtr: true), '\u2066\$1.25\u2069');

      const frame = BranchCompareFrame(
        parentKey: 'p1',
        activeIndex: 0,
        compareIndex: 1,
        addedLines: 1,
        removedLines: 9,
        unchangedLines: 4,
        wordDelta: -8,
        siblings: <BranchSiblingSummary>[
          BranchSiblingSummary(
            id: 's0',
            index: 0,
            total: 2,
            role: 'assistant',
            modelId: 'gpt-5',
            createdAtMs: 1700000000000,
            descendantCount: 2,
            tokenCount: 120,
            wordCount: 40,
            isActive: true,
            isCompared: false,
            preview: 'الفرع الأول',
          ),
          BranchSiblingSummary(
            id: 's1',
            index: 1,
            total: 2,
            role: 'assistant',
            modelId: 'claude-4',
            createdAtMs: 1700000060000,
            descendantCount: 3,
            tokenCount: 140,
            wordCount: 32,
            isActive: false,
            isCompared: true,
            preview: 'الفرع الثاني',
          ),
        ],
      );

      await tester.pumpWidget(
        _host(
          bistreColumn(<Widget>[
            const InkText('الإعدادات', role: InkTextRole.sectionEyebrow),
            const InkText('مرحباً بالعالم', role: InkTextRole.displayHero),
            BranchCompareHeader(
              frame: frame,
              activeIndex: 0,
              safeBase: 0,
              safeCompare: 1,
              viewMode: BranchCompareViewMode.diffHighlight,
              promoteTarget: 1,
              compact: false,
              reduceMotionOverride: true,
              swapAnimation: const AlwaysStoppedAnimation<double>(0),
              swapTurns: 0,
              isSwapTransition: false,
              onSelectBase: (_) {},
              onSelectCompare: (_) {},
              onSwap: () {},
              onSelectMode: (_) {},
              onPromote: (_) {},
              onClose: () {},
            ),
            ContextBreakdownPanel(
              breakdown: const EngineContextBreakdown(
                categories: <EngineContextCategory>[
                  EngineContextCategory(kind: 'system', tokens: 12000),
                  EngineContextCategory(kind: 'messages', tokens: 54000),
                  EngineContextCategory(kind: 'attachments', tokens: 16000),
                  EngineContextCategory(kind: 'tools', tokens: 10000),
                ],
                totalSent: 92000,
                limitTokens: 128000,
                promptCacheHitPct: 82,
              ),
              limitTokens: 128000,
              sessionSpendMicros: 1250000,
              uploadedFilesCount: 1,
              onClose: () {},
            ),
          ]),
          theme: theme,
          l10n: ar,
        ),
      );
      await tester.pumpAndSettle();

      final eyebrowText = tester.widget<Text>(find.text('الإعدادات'));
      expect(eyebrowText.style?.letterSpacing, 0.0);
      expect(
        eyebrowText.style?.fontFeatures?.any((f) => f.feature == 'smcp') ??
            false,
        isFalse,
      );

      final diffDir = tester.widget<Directionality>(
        find
            .ancestor(
              of: find.text('+1'),
              matching: find.byType(Directionality),
            )
            .first,
      );
      expect(diffDir.textDirection, TextDirection.ltr);

      final expectedCache = isolateRtlPercent(
        ar,
        ar
            .t(L10nKey.chatContextPromptCacheHit, const {'percent': '82'})
            .replaceAll(RegExp(r'\s+(?=\d)'), '\u00A0'),
        '82',
      );
      expect(find.text(expectedCache), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 55: Vietnamese stacked diacritics keep displayHero clearance and overflow-free compact pills at 320 dp @ 200%',
    (tester) async {
      final vi = BistreLocalizationController(initialLocale: 'vi');
      await vi.setLocaleAndLoad('vi');
      final theme = BistreThemeData.resolve(
        isDark: false,
        themeId: 'deep_sepia',
        reducedEffects: true,
      );
      final heroStyle = resolveInkTextStyle(
        InkTextRole.displayHero,
        theme,
        color: null,
        boldText: false,
      );
      expect(heroStyle.height, greaterThanOrEqualTo(1.25));

      for (final scale in const <double>[1.0, 2.0]) {
        await tester.pumpWidget(
          _host(
            SizedBox(
              width: 320,
              child: bistreColumn(<Widget>[
                const InkText(
                  'Ngữ cảnh cuộc trò chuyện tiếng Việt',
                  role: InkTextRole.displayHero,
                ),
                const SizedBox(height: 8),
                EngravedButton(
                  pill: true,
                  primary: true,
                  label: 'Mở tệp đính kèm',
                  onPressed: () {},
                ),
                const SizedBox(height: 8),
                EngravedButton(
                  compact: true,
                  label: 'Thiết lập ngữ cảnh',
                  onPressed: () {},
                ),
              ]),
            ),
            theme: theme,
            l10n: vi,
            size: const Size(320, 640),
            textScale: scale,
          ),
        );
        await tester.pump();
        final pillSize = tester.getSize(
          find.widgetWithText(EngravedButton, 'Mở tệp đính kèm'),
        );
        expect(pillSize.height, greaterThanOrEqualTo(26.0));
        expect(tester.takeException(), isNull);
      }
    },
  );
}
