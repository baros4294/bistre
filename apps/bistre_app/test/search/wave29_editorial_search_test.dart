import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/inline_find_bar.dart';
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
  });
}
