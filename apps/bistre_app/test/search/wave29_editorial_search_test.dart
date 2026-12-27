import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
import 'package:bistre_app/features/shell/chrome/search_vector_glyphs.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'inline_find_global_test.dart';

void main() {
  group('Wave 29 editorial search and inline find', () {
    testWidgets(
      'InlineFindBarHost animates reveal/dismiss with RepaintBoundary Fade+Slide and snaps under reduced motion',
      (t) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'Chat');
        final l10n = BistreLocalizationController();
        addTearDown(ctrl.dispose);
        addTearDown(l10n.dispose);
        await ctrl.lifecycleController.bootstrap('memory');
        final textCtrl = TextEditingController();
        final focus = FocusNode();
        addTearDown(textCtrl.dispose);
        addTearDown(focus.dispose);

        Widget buildHost({required bool visible, required bool reduce}) =>
            Directionality(
              textDirection: TextDirection.ltr,
              child: MediaQuery(
                data: MediaQueryData(
                  size: const Size(900, 600),
                  disableAnimations: reduce,
                ),
                child: BistreLocalizations(
                  controller: l10n,
                  child: BistreTheme(
                    data: BistreThemeData.warmSepia,
                    child: InlineFindBarHost(
                      visible: visible,
                      reduceMotionOverride: reduce,
                      controller: ctrl,
                      textController: textCtrl,
                      focusNode: focus,
                      onClose: () {},
                      onOpenGlobalSearch: () {},
                    ),
                  ),
                ),
              ),
            );

        await t.pumpWidget(buildHost(visible: false, reduce: false));
        expect(find.byType(InlineFindBar), findsNothing);

        await t.pumpWidget(buildHost(visible: true, reduce: false));
        await t.pump(const Duration(milliseconds: 48));
        expect(find.byType(InlineFindBar), findsOneWidget);
        expect(
          find.ancestor(
            of: find.byType(InlineFindBar),
            matching: find.byType(FadeTransition),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: find.byType(InlineFindBar),
            matching: find.byType(SlideTransition),
          ),
          findsWidgets,
        );
        expect(
          find.ancestor(
            of: find.byType(InlineFindBar),
            matching: find.byType(RepaintBoundary),
          ),
          findsWidgets,
        );

        await t.pump(const Duration(milliseconds: 200));
        await t.pumpWidget(buildHost(visible: false, reduce: false));
        await t.pump(const Duration(milliseconds: 32));
        expect(find.byType(InlineFindBar), findsOneWidget);
        await t.pump(const Duration(milliseconds: 160));
        expect(find.byType(InlineFindBar), findsNothing);

        await t.pumpWidget(buildHost(visible: true, reduce: true));
        await t.pump();
        expect(find.byType(InlineFindBar), findsOneWidget);
        await t.pumpWidget(buildHost(visible: false, reduce: true));
        await t.pump();
        expect(find.byType(InlineFindBar), findsNothing);
      },
    );

    testWidgets(
      'InlineFindBar renders borderless controls, tabular counter, clear action, and fits 320dp 200% RTL/VI',
      (t) async {
        for (final cfg in const [
          (size: Size(320, 640), scale: 2.0, locale: 'en'),
          (size: Size(360, 780), scale: 1.5, locale: 'ar'),
          (size: Size(360, 720), scale: 1.5, locale: 'vi'),
        ]) {
          await withShell(t, gw: seedFilteredSearchGateway(), (s) async {
            t.view.physicalSize = cfg.size;
            t.view.devicePixelRatio = 1.0;
            t.platformDispatcher.textScaleFactorTestValue = cfg.scale;
            addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

            s.controller.toggleSearchPanel();
            await pumpFrames(t, 4);
            expect(find.byType(InlineFindBar), findsOneWidget);
            expect(
              find.descendant(
                of: find.byType(InlineFindBar),
                matching: find.byType(InkChip),
              ),
              findsNothing,
            );
            await t.enterText(
              find.descendant(
                of: find.byType(InlineFindBar),
                matching: find.byType(EditableText),
              ),
              'deploy',
            );
            await t.pump(const Duration(milliseconds: 250));
            await pumpFrames(t, 2);
            expect(find.text('1 / 1'), findsOneWidget);
            expect(
              find.byKey(const ValueKey<String>('inline_find_clear_query')),
              findsOneWidget,
            );
            await t.tap(
              find.byKey(const ValueKey<String>('inline_find_clear_query')),
            );
            await pumpFrames(t, 2);
            expect(s.controller.threadSearchController.searchQuery, isEmpty);
            // Verify close button sits flush at the trailing edge of the bar
            // (no Spacer+Flexible mid-bar gap).
            final barRect = t.getRect(find.byType(InlineFindBar));
            final closeRect = t.getRect(
              find.ancestor(
                of: find.byType(SearchCloseGlyph),
                matching: find.byType(BistreIconButton),
              ),
            );
            final trailingGap = cfg.locale == 'ar'
                ? (closeRect.left - barRect.left).abs()
                : (barRect.right - closeRect.right).abs();
            expect(trailingGap, lessThanOrEqualTo(10.0));
            expect(t.takeException(), isNull);
          }, locale: cfg.locale);
        }
      },
    );

    testWidgets(
      'GlobalSearchModal uses flush hairline list, borderless clear toggle, tabular 1/N counter, and quiet empty state',
      (t) async {
        await withShell(t, gw: seedFilteredSearchGateway(), (s) async {
          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);
          expect(find.text(s.t(L10nKey.searchEmptyPrompt)), findsNothing);

          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);

          final glide = t.widget<PaletteSelectionGlide>(
            find.descendant(
              of: find.byType(GlobalSearchModal),
              matching: find.byType(PaletteSelectionGlide),
            ),
          );
          expect(glide.flush, isTrue);
          expect(find.text('1 / 3'), findsOneWidget);
          final counterRect = t.getRect(find.text('1 / 3'));
          final firstHitRect = t.getRect(
            find.byType(GlobalSearchHitCard).first,
          );
          expect(
            (firstHitRect.right - 16.0 - counterRect.right).abs(),
            lessThanOrEqualTo(2.0),
          );
          expect(
            find.descendant(
              of: find.byType(GlobalSearchModal),
              matching: find.byType(EngravedButton),
            ),
            findsNothing,
          );
          expect(t.takeException(), isNull);
        });
      },
    );

    test('GlobalSearchHitCard.formatHitTimestamp formats recent relative times and archived ISO dates', () {
      final now = DateTime(2026, 3, 14, 10, 30);
      expect(
        GlobalSearchHitCard.formatHitTimestamp(
          now.subtract(const Duration(seconds: 20)).millisecondsSinceEpoch,
          now,
        ),
        '<1m',
      );
      expect(
        GlobalSearchHitCard.formatHitTimestamp(
          now.subtract(const Duration(minutes: 8)).millisecondsSinceEpoch,
          now,
        ),
        '8m',
      );
      expect(
        GlobalSearchHitCard.formatHitTimestamp(
          now.subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
          now,
        ),
        '3h',
      );
      expect(
        GlobalSearchHitCard.formatHitTimestamp(
          now.subtract(const Duration(days: 4)).millisecondsSinceEpoch,
          now,
        ),
        '4d',
      );
      expect(
        GlobalSearchHitCard.formatHitTimestamp(
          DateTime(2026, 1, 5, 9).millisecondsSinceEpoch,
          now,
        ),
        '2026-01-05',
      );
    });

    testWidgets(
      'Wave 29 search vector glyphs render with VSYNC active morph and reduced-motion snap',
      (t) async {
        Widget buildLens({required bool active, required bool reduce}) =>
            Directionality(
              textDirection: TextDirection.ltr,
              child: MediaQuery(
                data: MediaQueryData(disableAnimations: reduce),
                child: BistreTheme(
                  data: BistreThemeData.warmSepia,
                  child: SearchLensGlyph(
                    active: active,
                    reduceMotionOverride: reduce,
                  ),
                ),
              ),
            );

        await t.pumpWidget(buildLens(active: false, reduce: false));
        expect(find.byType(SearchLensGlyph), findsOneWidget);
        await t.pumpWidget(buildLens(active: true, reduce: false));
        await t.pump(const Duration(milliseconds: 60));
        await t.pump(const Duration(milliseconds: 120));
        expect(t.takeException(), isNull);

        await t.pumpWidget(buildLens(active: false, reduce: true));
        await t.pump();
        await t.pumpWidget(buildLens(active: true, reduce: true));
        await t.pump();
        expect(t.takeException(), isNull);

        await withShell(t, gw: seedFilteredSearchGateway(), (s) async {
          s.controller.toggleSearchPanel();
          await pumpFrames(t, 4);
          expect(find.byType(SearchLensGlyph), findsOneWidget);
          expect(find.byType(FindChevronGlyph), findsNWidgets(2));
          expect(find.byType(SearchCloseGlyph), findsOneWidget);
          await t.enterText(
            find.descendant(
              of: find.byType(InlineFindBar),
              matching: find.byType(EditableText),
            ),
            'deploy',
          );
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);
          expect(find.byType(SearchClearGlyph), findsOneWidget);
          expect(t.takeException(), isNull);
        });
      },
    );

    test('Wave 29 search highlights, flush active wash, and vector glyphs meet WCAG 2.2 AA across all 4 themes', () {
      final themes = <BistreThemeData>[
        BistreThemeData.resolve(isDark: false),
        BistreThemeData.resolve(isDark: true),
        BistreThemeData.resolve(isDark: false, highContrast: true),
        BistreThemeData.resolve(isDark: true, highContrast: true),
      ];
      for (final theme in themes) {
        final hl = GlobalSearchHitCard.matchHighlightColors(theme);
        final hlBg = BistreHsv.blendOver(hl.wash, theme.bgElevated);
        expect(
          BistreAccentOption.contrastRatio(hl.ink, hlBg),
          greaterThanOrEqualTo(4.5),
        );
        final flushBg = BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.14 : 0.08),
          theme.bgElevated,
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkPrimary, flushBg),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.onAccentWax, theme.accentWax),
          greaterThanOrEqualTo(4.5),
        );
        final inlineRegularBg = BistreHsv.blendOver(
          theme.accentBrass.withValues(alpha: theme.isDark ? 0.30 : 0.24),
          theme.bgCanvas,
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkPrimary, inlineRegularBg),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.accentBrass, theme.bgElevated),
          greaterThanOrEqualTo(3.0),
        );
        final clearWellBg = theme.reducedEffects
            ? theme.bgElevated
            : BistreHsv.blendOver(
                SearchClearGlyph.wellFill(theme),
                theme.bgElevated,
              );
        expect(
          BistreAccentOption.contrastRatio(theme.inkSecondary, clearWellBg),
          greaterThanOrEqualTo(3.0),
        );
      }
    });
  });
}
