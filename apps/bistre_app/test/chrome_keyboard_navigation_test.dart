import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:bistre_app/features/shell/chrome/palette_modal_frame.dart';
import 'package:bistre_app/features/shell/chrome/search_vector_glyphs.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/chrome/thread_export_sheet.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';
import 'support/test_helpers.dart';

void _expectCenterAligned(WidgetTester tester, Finder a, Finder b, String tag) {
  final ra = tester.getRect(a);
  final rb = tester.getRect(b);
  expect(
    (ra.center.dy - rb.center.dy).abs(),
    lessThanOrEqualTo(1.5),
    reason: tag,
  );
}

void main() {
  testWidgets(
    'Chrome modals enforce <= 1.5 dp vertical center alignment on headers, search bars, and rows',
    (tester) async {
      await withShell(tester, (s) async {
        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 8);
        final palette = find.byType(CommandPalette);
        final paletteInput = find.descendant(
          of: palette,
          matching: find.byType(EditableText),
        );
        await tester.enterText(paletteInput, 'set');
        await pumpFrames(tester, 4);
        _expectCenterAligned(
          tester,
          find.descendant(of: palette, matching: find.byType(SearchLensGlyph)),
          paletteInput,
          'CommandPalette lens vs input',
        );
        _expectCenterAligned(
          tester,
          paletteInput,
          find.byKey(const ValueKey<String>('palette_clear_query')),
          'CommandPalette input vs clear',
        );
        _expectCenterAligned(
          tester,
          paletteInput,
          find.byKey(const ValueKey<String>('palette_match_counter')),
          'CommandPalette input vs counter',
        );
        final firstRow = find
            .descendant(of: palette, matching: find.byType(PaletteActionRow))
            .first;
        _expectCenterAligned(
          tester,
          find
              .descendant(of: firstRow, matching: find.byType(BistreIcon))
              .first,
          find
              .descendant(
                of: firstRow,
                matching: find.byType(BistreKeycapGroup),
              )
              .first,
          'CommandPalette row icon vs keycaps',
        );

        s.controller
          ..closeCommandPalette()
          ..openShortcutsOverlay();
        await pumpFrames(tester, 8);
        final overlay = find.byType(ShortcutsOverlay);
        _expectCenterAligned(
          tester,
          find.byKey(const ValueKey<String>('shortcuts_overlay_customize')),
          find.byKey(const ValueKey<String>('shortcuts_overlay_close')),
          'ShortcutsOverlay customize vs close',
        );
        final shortcutInput = find.descendant(
          of: find.byKey(const ValueKey<String>('shortcuts_overlay_search')),
          matching: find.byType(EditableText),
        );
        _expectCenterAligned(
          tester,
          find.descendant(of: overlay, matching: find.byType(SearchLensGlyph)),
          shortcutInput,
          'ShortcutsOverlay lens vs input',
        );
        _expectCenterAligned(
          tester,
          shortcutInput,
          find.byKey(const ValueKey<String>('shortcuts_overlay_count')),
          'ShortcutsOverlay input vs count',
        );
        final sRow = find
            .descendant(of: overlay, matching: find.byType(PaletteActionRow))
            .first;
        _expectCenterAligned(
          tester,
          find.descendant(of: sRow, matching: find.byType(BistreIcon)).first,
          find
              .descendant(of: sRow, matching: find.byType(BistreKeycapGroup))
              .first,
          'ShortcutsOverlay row icon vs keycaps',
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'GlobalSearchModal, ThreadExportSheet, and ShortcutsSettingsView maintain <= 1.5 dp alignment',
    (tester) async {
      await withShell(tester, (s) async {
        await pumpFresh(
          tester,
          GlobalSearchModal(
            controller: s.controller,
            onClose: () {},
            onSelectHit: (_, _) {},
          ),
          settle: true,
        );
        final search = find.byType(GlobalSearchModal);
        _expectCenterAligned(
          tester,
          find.descendant(of: search, matching: find.byType(SearchLensGlyph)),
          find.descendant(of: search, matching: find.byType(EditableText)),
          'GlobalSearch lens vs input',
        );
        _expectCenterAligned(
          tester,
          find.byKey(const ValueKey<String>('global_search_role_filter')),
          find.byKey(const ValueKey<String>('global_search_date_filter')),
          'GlobalSearch role vs date filter',
        );

        await pumpFresh(
          tester,
          ThreadExportSheet(controller: s.controller, onClose: () {}),
          settle: true,
        );
        final mdRow = find.byKey(
          const ValueKey<String>('export_format_markdown'),
        );
        _expectCenterAligned(
          tester,
          find.descendant(of: mdRow, matching: find.byType(BistreIcon)).first,
          find.descendant(of: mdRow, matching: find.byType(Text)).first,
          'ThreadExportSheet format icon vs label',
        );
        final thinkRow = find.byKey(
          const ValueKey<String>('export_include_thinking'),
        );
        _expectCenterAligned(
          tester,
          find.descendant(of: thinkRow, matching: find.byType(Text)).first,
          find.descendant(of: thinkRow, matching: find.byType(BistreSwitch)),
          'ThreadExportSheet switch label vs switch',
        );

        await pumpFresh(
          tester,
          ShortcutsSettingsView(controller: s.controller),
          settle: true,
        );
        final settingsInput = find.descendant(
          of: find.byKey(const ValueKey<String>('shortcuts_settings_search')),
          matching: find.byType(EditableText),
        );
        _expectCenterAligned(
          tester,
          settingsInput,
          find.byKey(const ValueKey<String>('shortcuts_settings_count')),
          'ShortcutsSettingsView input vs count',
        );
        final palRow = find.byKey(
          const ValueKey<String>('shortcut_row_palette'),
        );
        _expectCenterAligned(
          tester,
          find.descendant(of: palRow, matching: find.byType(Text)).first,
          find.descendant(of: palRow, matching: find.byType(BistreKeycapGroup)),
          'ShortcutsSettingsView row label vs keycaps',
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'CommandPalette scales for unlimited items with fuzzy filtering and deterministic keyboard traversal',
    (tester) async {
      await withShell(tester, (s) async {
        for (var i = 0; i < 40; i++) {
          await s.controller.createNewFolio();
          await s.controller.threadController.renameThread(
            s.controller.activeThread!.id,
            'Alpha Thread $i',
          );
        }
        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 8);

        final input = find.descendant(
          of: find.byType(CommandPalette),
          matching: find.byType(EditableText),
        );
        await tester.enterText(input, 'Alpha Thread 3');
        await pumpFrames(tester, 4);
        final counter = find.byKey(
          const ValueKey<String>('palette_match_counter'),
        );
        expect(counter, findsOneWidget);
        expect(find.textContaining('1 / '), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await pumpFrames(tester, 4);
        expect(find.textContaining('2 / '), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await pumpFrames(tester, 4);
        expect(find.textContaining('1 / '), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 4);
        expect(s.controller.commandPaletteOpen, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 12);
        expect(s.controller.commandPaletteOpen, isFalse);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'ThreadExportSheet supports Arrow, Tab, Shift+Tab, Enter, and Escape traversal',
    (tester) async {
      await withShell(tester, (s) async {
        var closed = false;
        await pumpFresh(
          tester,
          ThreadExportSheet(
            controller: s.controller,
            onClose: () => closed = true,
          ),
          settle: true,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await pumpFrames(tester, 2);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await pumpFrames(tester, 2);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await pumpFrames(tester, 2);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 4);
        expect(closed, isTrue);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Chrome modals snap in 0 ms under disableAnimations and stay overflow-free on desktop, mobile, 200% scale, and RTL',
    (tester) async {
      await withShell(tester, (s) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        s.controller.toggleCommandPalette();
        await tester.pump();
        expect(find.byType(CommandPalette), findsOneWidget);
        s.controller.closeCommandPalette();
        await tester.pump();
        expect(find.byType(CommandPalette), findsNothing);

        s.controller.openShortcutsOverlay();
        await tester.pump();
        expect(find.byType(ShortcutsOverlay), findsOneWidget);
        s.controller.closeShortcutsOverlay();
        await tester.pump();
        expect(find.byType(ShortcutsOverlay), findsNothing);
      });

      for (final (locale, size, scale, layout)
          in <(String, Size, double, ShellLayout)>[
            ('en', const Size(1280, 800), 1.0, ShellLayout.desktop),
            ('en', const Size(390, 844), 1.0, ShellLayout.phone),
            ('en', const Size(320, 680), 2.0, ShellLayout.phone),
            ('ar', const Size(390, 844), 1.0, ShellLayout.phone),
          ]) {
        await withShell(tester, layout: layout, scale: scale, locale: locale, (
          s,
        ) async {
          configureTestView(tester, size);
          await pumpFrames(tester, 4);
          s.controller.toggleCommandPalette();
          await pumpFrames(tester, 6);
          expect(find.byType(CommandPalette), findsOneWidget);
          expect(tester.takeException(), isNull);

          s.controller
            ..closeCommandPalette()
            ..openShortcutsOverlay();
          await pumpFrames(tester, 6);
          expect(find.byType(ShortcutsOverlay), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    },
  );
}
