import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/bistre_status_mark.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/overlays/hover_hint_surface.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/design/theme/lazy_font_gate.dart';
import 'package:bistre_app/features/onboarding/onboarding_setup_view.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/global_search_preview_pane.dart';
import 'package:bistre_app/features/shell/chrome/palette_modal_frame.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../search/inline_find_global_test.dart'
    show globalSearchEditable, seedFilteredSearchGateway;
import '../support/design_fixtures.dart' show createMouseAtOrigin;
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

double _vCenter(Rect r) => (r.top + r.bottom) / 2.0;

void _expectAligned(Rect a, Rect b, {double maxDelta = 1.5, String? reason}) {
  expect(
    (_vCenter(a) - _vCenter(b)).abs(),
    lessThanOrEqualTo(maxDelta),
    reason: reason ?? 'Expected vertical centers within $maxDelta dp',
  );
}

void main() {
  setUpAll(LazyFontGate.arabic.ensureLoaded);

  testWidgets(
    'CommandPalette aligns row icon, label, keycaps, and directional selection rail within 1.5 dp and snaps in 0 ms under reduced motion',
    (tester) async {
      await withShell(tester, gw: seedFilteredSearchGateway(), (s) async {
        configureTestView(tester, const Size(1280, 720));
        s.controller.prefs.settings = s.controller.settings.copyWith(
          reduceMotionOverride: true,
        );
        s.controller.toggleCommandPalette();
        await tester.pump();
        await tester.pump();

        expect(find.byType(CommandPalette), findsOneWidget);
        final rail = find.byKey(
          const ValueKey<String>('palette_selection_rail'),
        );
        expect(rail, findsOneWidget);

        final firstRow = find.byType(PaletteActionRow).first;
        final firstTile = find.descendant(
          of: firstRow,
          matching: find.byType(BistreInteractive),
        );
        final rowRect = tester.getRect(firstTile);
        final railRect = tester.getRect(rail);
        expect(railRect.left, closeTo(rowRect.left, 1.0));
        _expectAligned(rowRect, railRect);

        final keycaps = find.descendant(
          of: firstTile,
          matching: find.byType(BistreKeycapGroup),
        );
        expect(keycaps, findsOneWidget);
        _expectAligned(rowRect, tester.getRect(keycaps));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.pump();
        final secondTile = find.descendant(
          of: find.byType(PaletteActionRow).at(1),
          matching: find.byType(BistreInteractive),
        );
        final secondRowRect = tester.getRect(secondTile);
        _expectAligned(secondRowRect, tester.getRect(rail));
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ShortcutsOverlay aligns header controls within 1.5 dp and forwards reduceMotionOverride to keycaps',
    (tester) async {
      await withShell(tester, gw: seedFilteredSearchGateway(), (s) async {
        configureTestView(tester, const Size(1280, 720));
        s.controller.prefs.settings = s.controller.settings.copyWith(
          reduceMotionOverride: true,
        );
        s.controller.openShortcutsOverlay();
        await tester.pump();
        await tester.pump();

        expect(find.byType(ShortcutsOverlay), findsOneWidget);
        final customize = find.byKey(
          const ValueKey<String>('shortcuts_overlay_customize'),
        );
        final close = find.byKey(
          const ValueKey<String>('shortcuts_overlay_close'),
        );
        _expectAligned(tester.getRect(customize), tester.getRect(close));

        final rowCaps = tester
            .widgetList<BistreKeycapGroup>(
              find.descendant(
                of: find.byType(PaletteActionRow),
                matching: find.byType(BistreKeycapGroup),
              ),
            )
            .toList();
        expect(rowCaps, isNotEmpty);
        expect(rowCaps.every((g) => g.reduceMotionOverride), isTrue);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'GlobalSearchModal aligns filter bar controls within 1.5 dp, removes nested preview card border, and honors reduced motion',
    (tester) async {
      await withShell(tester, gw: seedFilteredSearchGateway(), (s) async {
        configureTestView(tester, const Size(1280, 720));
        s.controller.prefs.settings = s.controller.settings.copyWith(
          reduceMotionOverride: true,
        );
        s.controller.openGlobalSearch();
        await pumpFrames(tester);

        await tester.enterText(globalSearchEditable(s), 'deploy');
        await tester.pump(const Duration(milliseconds: 200));
        await pumpFrames(tester);

        final roleRect = tester.getRect(
          find.byKey(const ValueKey<String>('global_search_role_filter')),
        );
        final dateRect = tester.getRect(
          find.byKey(const ValueKey<String>('global_search_date_filter')),
        );
        final countRect = tester.getRect(find.text('1 / 3'));
        _expectAligned(roleRect, dateRect);
        _expectAligned(roleRect, countRect);

        final previewRail = find.byKey(
          const ValueKey<String>('global_search_preview_rail'),
        );
        expect(previewRail, findsOneWidget);
        expect(tester.widget(previewRail), isA<Padding>());

        final previewCap = tester.widget<BistreKeycapGroup>(
          find.descendant(
            of: find.byType(GlobalSearchPreviewPane),
            matching: find.byType(BistreKeycapGroup),
          ),
        );
        expect(previewCap.reduceMotionOverride, isTrue);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Onboarding setup aligns progress marks and footer actions within 1.5 dp and renders overflow-free across 200% text scale and Arabic RTL',
    (tester) async {
      final ctrl = FolioController(
        gateway: RecordingStubGateway(),
        defaultThreadTitle: 'New chat',
      );
      ctrl.session.safeMode = true;
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_leap_onboard');
      addTearDown(ctrl.dispose);

      final matrix = <(Size, double, String)>[
        (const Size(1280, 720), 1.0, 'en'),
        (const Size(360, 780), 2.0, 'ar'),
        (const Size(1280, 720), 2.0, 'ar'),
      ];
      for (final (size, scale, locale) in matrix) {
        await pumpFresh(
          tester,
          SingleChildScrollView(
            child: ProviderQuickSetupCard(
              controller: ctrl,
              onOpenProviders: () {},
            ),
          ),
          size: size,
          textScale: scale,
          locale: locale,
        );
        await tester.pumpAndSettle();

        expect(find.byType(ProviderQuickSetupCard), findsOneWidget);
        if (size.width >= 1000 && scale == 1.0) {
          _expectAligned(
            tester.getRect(find.byType(EngravedIcon).first),
            tester.getRect(find.text('Bistre').first),
          );
          _expectAligned(
            tester.getRect(find.byType(BistreStatusMark).first),
            tester.getRect(find.text('Provider')),
          );
          final submitRect = tester.getRect(
            find.byKey(const Key('quick_setup_submit')),
          );
          final settingsRect = tester.getRect(
            find.byKey(const Key('quick_setup_open_settings')),
          );
          if ((submitRect.top - settingsRect.top).abs() < 12.0) {
            _expectAligned(submitRect, settingsRect);
          }
        }
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'CommandPalette and GlobalSearchModal render overflow-free at 200% text scale and Arabic RTL',
    (tester) async {
      await withShell(tester, gw: seedFilteredSearchGateway(), (s) async {
        configureTestView(tester, const Size(1280, 720));
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;

        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 4);
        expect(find.byType(CommandPalette), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('palette_selection_rail')),
          findsOneWidget,
        );
        s.controller.closeCommandPalette();
        await pumpFrames(tester, 4);

        s.controller.openGlobalSearch();
        await pumpFrames(tester, 4);
        await tester.enterText(globalSearchEditable(s), 'deploy');
        await tester.pump(const Duration(milliseconds: 200));
        await pumpFrames(tester, 4);
        expect(find.byType(GlobalSearchModal), findsOneWidget);
        expect(tester.takeException(), isNull);
        tester.platformDispatcher.clearTextScaleFactorTestValue();
        await tester.pump();
      }, locale: 'ar');
    },
  );

  testWidgets(
    'HoverHint aligns label and keycap within 1.5 dp, dismisses competing hints, and snaps in 0 ms under reduced motion',
    (tester) async {
      HoverHint.resetOverlaySuppression();
      addTearDown(HoverHint.resetOverlaySuppression);
      final theme = BistreThemeData.resolve(isDark: false);
      await pumpThemed(
        tester,
        MediaQuery(
          data: const MediaQueryData(
            size: Size(1000, 600),
            disableAnimations: true,
          ),
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 24,
              children: [
                HoverHint(
                  message: 'Search',
                  shortcut: 'Ctrl+K',
                  child: BistreUiIcon.search.glyph(18, theme.inkPrimary),
                ),
                HoverHint(
                  message: 'Settings',
                  shortcut: 'Ctrl+,',
                  child: BistreUiIcon.settings.glyph(18, theme.inkPrimary),
                ),
              ],
            ),
          ),
        ),
        theme: theme,
      );

      final mouse = await createMouseAtOrigin(tester);
      await mouse.moveTo(tester.getCenter(find.byType(HoverHint).first));
      await tester.pump(const Duration(milliseconds: 520));
      expect(find.byType(HoverHintMotionSurface), findsOneWidget);
      _expectAligned(
        tester.getRect(find.text('Search')),
        tester.getRect(find.byType(BistreKeycapGroup)),
      );
      expect(
        tester
            .widget<BistreKeycapGroup>(find.byType(BistreKeycapGroup))
            .reduceMotionOverride,
        isTrue,
      );

      await mouse.moveTo(tester.getCenter(find.byType(HoverHint).last));
      await tester.pump(const Duration(milliseconds: 520));
      expect(find.byType(HoverHintMotionSurface), findsOneWidget);
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Search'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
