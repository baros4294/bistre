import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/resize_divider.dart';
import 'package:bistre_app/design/motion/sidebar_drawer_host.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/bistre_keycap.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/shared/settings_master_detail.dart';
import 'package:bistre_app/features/shell/chrome/palette_modal_frame.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay_parts.dart';
import 'package:bistre_app/features/shell/screen/folio_shell_parts.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Widget _harness({
  required Widget child,
  BistreThemeData? theme,
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
  double textScale = 1.0,
  Size size = const Size(1280, 800),
  BistreLocalizationController? l10n,
}) {
  final effectiveTheme = theme ?? BistreThemeData.resolve(isDark: false);
  final effectiveL10n = l10n ?? BistreLocalizationController();
  return MediaQuery(
    data: MediaQueryData(
      size: size,
      disableAnimations: disableAnimations,
      textScaler: TextScaler.linear(textScale),
      alwaysUse24HourFormat: true,
    ),
    child: Directionality(
      textDirection: direction,
      child: BistreLocalizations(
        controller: effectiveL10n,
        child: BistreTheme(
          data: effectiveTheme,
          child: Overlay(
            initialEntries: [
              OverlayEntry(
                builder: (_) =>
                    ColoredBox(color: effectiveTheme.bgCanvas, child: child),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(BistreFocusModality.reset);

  testWidgets(
    'ShortcutsOverlay uses 2px accentBrass rail, LTR counter, and fuzzy filter',
    (tester) async {
      await withShell(tester, (s) async {
        s.controller.openShortcutsOverlay();
        await pumpFrames(tester, 8);

        final glide = tester.widget<PaletteSelectionGlide>(
          find.byType(PaletteSelectionGlide),
        );
        final light = BistreThemeData.resolve(isDark: false);
        expect(glide.railWidth, 2.0);
        expect(glide.railColor, light.accentBrass);
        expect(find.byType(ShortcutsSectionRail), findsOneWidget);
        expect(find.byType(BistreKeycapGroup), findsWidgets);

        final counterFinder = find.byKey(
          const ValueKey<String>('shortcuts_overlay_count'),
        );
        final counterText = tester.widget<Text>(
          find.descendant(of: counterFinder, matching: find.byType(Text)),
        );
        expect(counterText.textDirection, TextDirection.ltr);

        final searchField = find.descendant(
          of: find.byKey(const ValueKey<String>('shortcuts_overlay_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(searchField, 'Ctrl+K');
        await pumpFrames(tester, 4);
        expect(
          find.byKey(const ValueKey<String>('shortcuts_overlay_clear')),
          findsOneWidget,
        );
        expect(find.text('1 / 16'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('shortcuts_overlay_clear')),
        );
        await pumpFrames(tester, 4);
        expect(
          find.byKey(const ValueKey<String>('shortcuts_overlay_clear')),
          findsNothing,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 8);
        expect(s.controller.shortcutsOverlayOpen, isFalse);
      });
    },
  );

  testWidgets(
    'ShortcutsSettingsView renders hairline-ruled ledger with groups and fuzzy filter',
    (tester) async {
      await withShell(tester, (s) async {
        await tester.pumpWidget(
          _harness(
            child: SingleChildScrollView(
              child: ShortcutsSettingsView(controller: s.controller),
            ),
          ),
        );
        await pumpFrames(tester, 6);

        expect(
          find.byKey(const ValueKey<String>('shortcuts_settings_search')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('shortcuts_settings_count')),
          findsOneWidget,
        );
        expect(find.byType(BistreKeycapGroup), findsWidgets);
        expect(shortcutSectionForAction('palette'), ShortcutSection.navigation);
        expect(
          shortcutSectionForAction('new_chat'),
          ShortcutSection.conversation,
        );
        expect(shortcutSectionForAction('search'), ShortcutSection.navigation);
        expect(
          shortcutSectionForAction('toggle_plan_mode'),
          ShortcutSection.composer,
        );
        expect(shortcutSectionForAction('escape'), ShortcutSection.window);

        final searchField = find.descendant(
          of: find.byKey(const ValueKey<String>('shortcuts_settings_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(searchField, 'Ctrl+K');
        await pumpFrames(tester, 4);
        expect(
          find.byKey(const ValueKey<String>('shortcuts_settings_clear')),
          findsOneWidget,
        );
        final countText = tester
            .widget<Text>(
              find.descendant(
                of: find.byKey(
                  const ValueKey<String>('shortcuts_settings_count'),
                ),
                matching: find.byType(Text),
              ),
            )
            .data;
        expect(countText, startsWith('1 / '));

        await tester.tap(
          find.byKey(const ValueKey<String>('shortcuts_settings_clear')),
        );
        await pumpFrames(tester, 4);
        expect(
          find.byKey(const ValueKey<String>('shortcuts_settings_clear')),
          findsNothing,
        );
      });
    },
  );

  testWidgets(
    'High Contrast AAA borderControl, deferred-chrome focus, inset ring, and 48dp mobile tap',
    (tester) async {
      for (final isDark in [false, true]) {
        final hc = BistreThemeData.resolve(isDark: isDark, highContrast: true);
        expect(
          BistreContrast.contrastRatio(
            hc.borderControl.toARGB32(),
            hc.bgCanvas.toARGB32(),
          ),
          greaterThanOrEqualTo(7.0),
        );
        expect(
          BistreContrast.contrastRatio(
            hc.inkPrimary.toARGB32(),
            hc.bgSurface.toARGB32(),
          ),
          greaterThanOrEqualTo(7.0),
        );
      }

      configureTestView(tester, const Size(360, 780));
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      final deferredFocus = FocusNode(debugLabel: 'deferred_btn');
      addTearDown(deferredFocus.dispose);

      await tester.pumpWidget(
        _harness(
          size: const Size(360, 780),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              BistreIconButton(
                key: const Key('w74_deferred_icon'),
                icon: BistreUiIcon.search,
                semanticsLabel: 'Search',
                deferChrome: true,
                focusNode: deferredFocus,
                onPressed: () {},
              ),
              HeaderPressable(
                key: const Key('w74_header_btn'),
                semanticsLabel: 'Header Action',
                onPressed: () {},
                child: const Text('Go'),
              ),
              SizedBox(
                width: 280,
                child: buildSettingsHoverTile(
                  key: const Key('w74_flush_row'),
                  borderRadius: BorderRadius.zero,
                  label: 'Flush row',
                  onTap: () {},
                  builder: (_, _) => const Text('Row'),
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();

      deferredFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(deferredFocus.hasFocus, isTrue);

      final ring = tester.widget<BistreFocusRing>(
        find.descendant(
          of: find.byKey(const Key('w74_flush_row')),
          matching: find.byType(BistreFocusRing),
        ),
      );
      expect(ring.inset, isTrue);
      expect(
        find.descendant(
          of: find.byKey(const Key('w74_header_btn')),
          matching: find.byType(AdaptiveTapTarget),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'ResizeDivider supports drag, double-click reset, keyboard step, and reduced motion',
    (tester) async {
      configureTestView(tester, const Size(1280, 800));
      var currentWidth = 240.0;

      await tester.pumpWidget(
        _harness(
          disableAnimations: true,
          child: StatefulBuilder(
            builder: (context, setState) => Row(
              children: [
                SizedBox(width: currentWidth, height: 400),
                ResizeDivider(
                  key: const Key('w74_resize'),
                  width: currentWidth,
                  defaultWidth: 260,
                  minWidth: 200,
                  maxWidth: 400,
                  paneSide: ResizePaneSide.leading,
                  semanticsLabel: 'Resize sidebar',
                  onChanged: (w) => setState(() => currentWidth = w),
                ),
                const Expanded(child: SizedBox(height: 400)),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final dividerFinder = find.byKey(const Key('w74_resize'));
      expect(tester.getSize(dividerFinder).width, 1.0);
      expect(
        tester.widget<ResizeDivider>(dividerFinder).hitExtent,
        greaterThanOrEqualTo(8.0),
      );

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: tester.getCenter(dividerFinder));
      addTearDown(gesture.removePointer);
      await tester.pump();

      await tester.drag(dividerFinder, const Offset(30, 0));
      await tester.pump();
      expect(currentWidth, greaterThan(240.0));

      final center = tester.getCenter(dividerFinder);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(currentWidth, closeTo(260.0, 0.5));

      final focusWidget = tester.widget<Focus>(
        find.descendant(of: dividerFinder, matching: find.byType(Focus)).first,
      );
      expect(focusWidget.onKeyEvent, isNotNull);
    },
  );

  testWidgets(
    'SidebarDock animates smoothly and snaps in 0ms under reduced motion',
    (tester) async {
      configureTestView(tester, const Size(1280, 800));
      var open = true;
      var reduced = false;
      late StateSetter setDockState;

      await tester.pumpWidget(
        _harness(
          child: StatefulBuilder(
            builder: (context, setState) {
              setDockState = setState;
              return SidebarDock(
                open: open,
                reduceMotionOverride: reduced,
                sidebar: const SizedBox(
                  key: Key('w74_sidebar'),
                  width: 260,
                  height: 600,
                ),
                child: const SizedBox.expand(key: Key('w74_content')),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(const Key('w74_content'))).width, 1020);

      setDockState(() => open = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      final midSidebar = tester.getRect(find.byKey(const Key('w74_sidebar')));
      final midContent = tester.getRect(find.byKey(const Key('w74_content')));
      expect(midContent.width, greaterThan(1020));
      expect(midContent.width, lessThan(1280));
      expect(midContent.left, closeTo(midSidebar.right, 0.5));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(const Key('w74_content'))).width, 1280);
      expect(tester.takeException(), isNull);

      setDockState(() {
        reduced = true;
        open = true;
      });
      await tester.pump();
      expect(tester.getSize(find.byKey(const Key('w74_content'))).width, 1020);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Wave 74 surfaces stay overflow-free across themes, RTL, Vietnamese, 320dp, and 200% scale',
    (tester) async {
      await withShell(tester, (s) async {
        final matrix = [
          (
            BistreThemeData.resolve(isDark: false),
            'en',
            TextDirection.ltr,
            1.0,
            const Size(1280, 800),
          ),
          (
            BistreThemeData.resolve(isDark: true, themeId: 'sepia'),
            'vi',
            TextDirection.ltr,
            1.0,
            const Size(1280, 800),
          ),
          (
            BistreThemeData.resolve(isDark: true, themeId: 'night'),
            'ar',
            TextDirection.rtl,
            1.0,
            const Size(1280, 800),
          ),
          (
            BistreThemeData.resolve(isDark: true, themeId: 'pure_black'),
            'en',
            TextDirection.ltr,
            1.0,
            const Size(1280, 800),
          ),
          (
            BistreThemeData.resolve(isDark: true, highContrast: true),
            'en',
            TextDirection.ltr,
            2.0,
            const Size(320, 780),
          ),
        ];

        for (final (theme, locale, dir, scale, size) in matrix) {
          configureTestView(tester, size);
          final l10n = BistreLocalizationController(initialLocale: locale);
          addTearDown(l10n.dispose);
          await tester.pumpWidget(
            _harness(
              theme: theme,
              direction: dir,
              textScale: scale,
              size: size,
              l10n: l10n,
              child: ShortcutsOverlay(
                controller: s.controller,
                onTriggerFindInChat: () {},
                onTriggerSearch: () {},
                onToggleSidebar: () {},
              ),
            ),
          );
          await pumpFrames(tester, 6);
          expect(tester.takeException(), isNull);

          if (dir == TextDirection.rtl) {
            final keycapDir = tester.widget<Directionality>(
              find
                  .descendant(
                    of: find.byType(BistreKeycapGroup).first,
                    matching: find.byType(Directionality),
                  )
                  .first,
            );
            expect(keycapDir.textDirection, TextDirection.ltr);
          }
        }
      });

      const wave74Files = [
        'lib/design/theme/bistre_contrast.dart',
        'lib/design/primitives/bistre_icons.dart',
        'lib/design/primitives/bistre_keycap.dart',
        'lib/design/controls/resize_divider.dart',
        'lib/design/motion/sidebar_drawer_host.dart',
        'lib/features/shell/chrome/shortcuts_overlay.dart',
        'lib/features/shell/chrome/shortcuts_overlay_parts.dart',
        'lib/features/settings/appearance/shortcuts_settings_view.dart',
      ];
      for (final rel in wave74Files) {
        final f = File(rel).existsSync()
            ? File(rel)
            : File('apps/bistre_app/$rel');
        final src = f.readAsStringSync();
        expect(src.contains('\u2014'), isFalse, reason: '$rel has em dash');
        expect(src.contains('package:flutter/material.dart'), isFalse);
      }
    },
  );
}
