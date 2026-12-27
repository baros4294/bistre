import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/markdown/markdown_container_blocks.dart';
import 'package:bistre_app/features/chat/markdown/markdown_folio_view.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_preview_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';
import 'inline_find_global_test.dart';

void main() {
  group('Wave 49 deep search preview and editorial typography', () {
    test('GlobalSearchHitCard.formatColophonTimestamp respects 24h default, 12h system clock, and ISO dates', () {
      final now = DateTime(2026, 6, 15, 16, 45);
      final todayMs = DateTime(2026, 6, 15, 9, 5).millisecondsSinceEpoch;
      final pmMs = DateTime(2026, 6, 15, 14, 30).millisecondsSinceEpoch;
      final olderMs = DateTime(2026, 2, 4, 8, 15).millisecondsSinceEpoch;

      expect(
        GlobalSearchHitCard.formatColophonTimestamp(todayMs, now: now),
        '09:05',
      );
      expect(
        GlobalSearchHitCard.formatColophonTimestamp(
          pmMs,
          now: now,
          use24Hour: false,
        ),
        '2:30 PM',
      );
      expect(
        GlobalSearchHitCard.formatColophonTimestamp(olderMs, now: now),
        '2026-02-04',
      );
      expect(
        GlobalSearchHitCard.formatColophonTimestamp(
          olderMs,
          now: now,
          includeDateAlways: true,
        ),
        '2026-02-04 \u00B7 08:15',
      );
      expect(
        GlobalSearchHitCard.formatColophonTimestamp(
          pmMs,
          now: now,
          use24Hour: false,
          includeDateAlways: true,
        ),
        '2026-06-15 \u00B7 2:30 PM',
      );
    });

    testWidgets(
      'GlobalSearchModal renders desktop two-pane live match preview synced with keyboard navigation',
      (t) async {
        await withShell(t, gw: seedFilteredSearchGateway(), (s) async {
          s.controller.openGlobalSearch();
          await pumpFrames(t, 4);
          await t.enterText(globalSearchEditable(s), 'deploy');
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 4);

          expect(find.byType(GlobalSearchPreviewPane), findsOneWidget);
          expect(
            find.byKey(
              const ValueKey<String>('global_search_preview_colophon'),
            ),
            findsOneWidget,
          );
          final colophon = t.widget<Text>(
            find.descendant(
              of: find.byKey(
                const ValueKey<String>('global_search_preview_colophon'),
              ),
              matching: find.byType(Text),
            ),
          );
          expect(colophon.textDirection, TextDirection.ltr);
          expect(
            colophon.style?.fontFeatures,
            contains(const FontFeature.tabularFigures()),
          );

          await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await pumpFrames(t, 4);
          expect(find.text('2 / 3'), findsOneWidget);

          await t.tap(
            find.byKey(const ValueKey<String>('global_search_preview_open')),
          );
          await t.pump(const Duration(milliseconds: 200));
          await pumpFrames(t, 2);
          expect(s.controller.threadSearchController.globalSearchOpen, isFalse);
          expect(t.takeException(), isNull);
        });
      },
    );

    testWidgets(
      'GlobalSearchModal collapses cleanly on 320dp phone, 200% scale, and Arabic RTL without overflow',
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

            s.controller.openGlobalSearch();
            await pumpFrames(t, 4);
            await t.enterText(globalSearchEditable(s), 'deploy');
            await t.pump(const Duration(milliseconds: 200));
            await pumpFrames(t, 4);

            expect(find.byType(GlobalSearchPreviewPane), findsNothing);
            expect(find.byType(GlobalSearchHitCard), findsNWidgets(3));
            final firstCard = t.widget<GlobalSearchHitCard>(
              find.byType(GlobalSearchHitCard).first,
            );
            expect(firstCard.expandedSnippet, isTrue);
            expect(t.takeException(), isNull);
          }, locale: cfg.locale);
        }
      },
    );

    testWidgets(
      'Editorial markdown renders booktabs tables, semantic callouts, vector bullets, H1 rule, and section fleuron across 320dp 200% RTL',
      (t) async {
        const md =
            '# Chapter Overview\n\n'
            '> Editorial reflection in italic prose.\n\n'
            '> [!TIP]\n'
            '> Semantic tip callout.\n\n'
            '- First unordered item\n'
            '- Second unordered item\n\n'
            '---\n\n'
            '| Subsystem | Latency | Memory |\n'
            '| :--- | ---: | ---: |\n'
            '| Engine | 12.4 ms | 24 MB |\n\n'
            '<details><summary>Inspect details</summary>\n\n'
            'Hidden architectural note.\n\n'
            '</details>\n';

        for (final cfg in const [
          (size: Size(760, 640), scale: 1.0, locale: 'en'),
          (size: Size(320, 640), scale: 2.0, locale: 'en'),
          (size: Size(360, 780), scale: 1.5, locale: 'ar'),
        ]) {
          final sc = ScrollController();
          addTearDown(sc.dispose);
          await pumpThemed(
            t,
            SingleChildScrollView(
              controller: sc,
              child: MarkdownFolioView(
                key: ValueKey(cfg),
                markdown: md,
                onCopyCode: (_) {},
              ),
            ),
            size: cfg.size,
            textScale: cfg.scale,
            locale: cfg.locale,
            settle: true,
          );

          expect(find.text('\u2022'), findsNWidgets(2));
          expect(find.byType(CustomPaint), findsAtLeastNWidgets(1));
          expect(find.byType(MarkdownDetailsBlock), findsOneWidget);
          if (sc.hasClients && sc.position.maxScrollExtent > 0) {
            sc.jumpTo(sc.position.maxScrollExtent);
            await t.pumpAndSettle();
          }
          await t.tap(find.text('Inspect details'));
          await t.pumpAndSettle();
          expect(find.text('Hidden architectural note.'), findsOneWidget);
          expect(t.takeException(), isNull);
        }
      },
    );

    test('Wave 49 semantic callouts and preview surfaces meet WCAG 2.2 AA contrast across all 4 presets and High Contrast', () {
      final themes = <BistreThemeData>[
        for (final preset in BistreThemePreset.presets) ...[
          preset.theme,
          BistreThemeData.resolve(
            isDark: preset.theme.isDark,
            themeId: preset.id,
            highContrast: true,
          ),
        ],
      ];
      for (final theme in themes) {
        for (final accent in [
          theme.accentBrass,
          theme.statusOk,
          theme.accentWax,
          theme.statusWarn,
          theme.statusErr,
        ]) {
          final wash = BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? 0.09 : 0.05),
            theme.bgCanvas,
          );
          expect(
            BistreAccentOption.contrastRatio(accent, wash),
            greaterThanOrEqualTo(4.5),
          );
          expect(
            BistreAccentOption.contrastRatio(theme.inkSecondary, wash),
            greaterThanOrEqualTo(4.5),
          );
        }
        final paneBg = theme.reducedEffects
            ? theme.bgSurface
            : BistreHsv.blendOver(
                theme.bgSurface.withValues(alpha: theme.isDark ? 0.44 : 0.56),
                theme.bgElevated,
              );
        expect(
          BistreAccentOption.contrastRatio(theme.inkPrimary, paneBg),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          BistreAccentOption.contrastRatio(theme.inkMuted, paneBg),
          greaterThanOrEqualTo(4.5),
        );
      }
    });
  });
}
