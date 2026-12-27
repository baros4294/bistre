import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/layout/fuzzy_search.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/palette_modal_frame.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 40: ShortcutsOverlay fuzzy search filters by chord, alias, diacritics, and LTR counter',
    (tester) async {
      await withShell(tester, (s) async {
        s.controller.openShortcutsOverlay();
        await pumpFrames(tester, 8);

        final counterFinder = find.byKey(
          const ValueKey<String>('shortcuts_overlay_count'),
        );
        expect(counterFinder, findsOneWidget);
        final counterText = tester.widget<Text>(
          find.descendant(of: counterFinder, matching: find.byType(Text)),
        );
        expect(counterText.textDirection, TextDirection.ltr);
        expect(
          counterText.style?.fontFeatures,
          contains(const FontFeature.tabularFigures()),
        );
        expect(counterText.data, startsWith('1 / '));

        final searchField = find.descendant(
          of: find.byKey(const ValueKey<String>('shortcuts_overlay_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(searchField, 'Ctrl+K');
        await pumpFrames(tester, 4);
        expect(find.text('1 / 1'), findsOneWidget);
        final hiCaps = tester
            .widgetList<BistreKeycap>(find.byType(BistreKeycap))
            .where((c) => c.highlighted)
            .map((c) => c.label)
            .toSet();
        expect(hiCaps, containsAll(<String>['Ctrl', 'K']));

        await tester.enterText(searchField, 'alt+up');
        await pumpFrames(tester, 4);
        expect(find.text('1 / 1'), findsOneWidget);

        final ranges = findFuzzyHighlightRanges('Open command menu', 'cóm');
        expect(ranges, isNotEmpty);

        await tester.enterText(searchField, 'zzzznohit');
        await pumpFrames(tester, 4);
        expect(find.textContaining('0 / '), findsOneWidget);
        expect(find.byType(FolioEmptyState), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('shortcuts_empty_clear_search')),
        );
        await pumpFrames(tester, 4);
        expect(find.byType(FolioEmptyState), findsNothing);

        await tester.enterText(searchField, 'sidebar');
        await pumpFrames(tester, 4);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 4);
        expect(s.controller.shortcutsOverlayOpen, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 12);
        expect(s.controller.shortcutsOverlayOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Wave 40: CommandPalette flush glide, keycaps, fuzzy highlights, and zero layout jump',
    (tester) async {
      await withShell(tester, (s) async {
        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 8);

        expect(find.byType(CommandPalette), findsOneWidget);
        final glide = tester.widget<PaletteSelectionGlide>(
          find.byType(PaletteSelectionGlide),
        );
        expect(glide.flush, isTrue);
        expect(find.byType(BistreKeycapGroup), findsWidgets);

        final counterFinder = find.byKey(
          const ValueKey<String>('palette_match_counter'),
        );
        expect(counterFinder, findsOneWidget);
        final counterText = tester.widget<Text>(
          find.descendant(of: counterFinder, matching: find.byType(Text)),
        );
        expect(counterText.textDirection, TextDirection.ltr);

        final inputFinder = find.descendant(
          of: find.byType(CommandPalette),
          matching: find.byType(EditableText),
        );
        final initialRect = tester.getRect(inputFinder);

        await tester.enterText(inputFinder, 'set');
        await pumpFrames(tester, 4);
        final typedRect = tester.getRect(inputFinder);
        expect(typedRect.top, closeTo(initialRect.top, 0.5));
        expect(typedRect.height, closeTo(initialRect.height, 0.5));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await pumpFrames(tester, 6);
        final movedRect = tester.getRect(inputFinder);
        expect(movedRect.top, closeTo(initialRect.top, 0.5));

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 4);
        expect(s.controller.commandPaletteOpen, isTrue);
        expect(tester.getRect(inputFinder).top, closeTo(initialRect.top, 0.5));

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 12);
        expect(s.controller.commandPaletteOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Wave 40: Reduced-motion snap, keyboard wrapping, and High Contrast fuzzy underline',
    (tester) async {
      await withShell(tester, (s) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(
              highContrast: true,
              disableAnimations: true,
            );
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 4);

        final inputFinder = find.descendant(
          of: find.byType(CommandPalette),
          matching: find.byType(EditableText),
        );
        await tester.enterText(inputFinder, 'set');
        await pumpFrames(tester);

        final richTexts = tester.widgetList<Text>(
          find.descendant(
            of: find.byType(CommandPalette),
            matching: find.byType(Text),
          ),
        );
        final hasUnderlineSpan = richTexts.any((t) {
          final span = t.textSpan;
          if (span is! TextSpan || span.children == null) return false;
          return span.children!.any(
            (c) =>
                c is TextSpan &&
                c.style?.decoration == TextDecoration.underline,
          );
        });
        expect(hasUnderlineSpan, isTrue);

        expect(
          find.descendant(
            of: find.byType(BistreKeycap),
            matching: find.byType(ScaleTransition),
          ),
          findsNothing,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await pumpFrames(tester, 2);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(tester, 6);
        expect(s.controller.commandPaletteOpen, isFalse);
      });
    },
  );

  testWidgets(
    'Wave 40: ShortcutsOverlay and CommandPalette zero clipping on desktop, RTL Arabic, and 320 dp 200%',
    (tester) async {
      for (final (locale, size, scale, layout)
          in <(String, Size, double, ShellLayout)>[
            ('en', const Size(1280, 800), 1.0, ShellLayout.desktop),
            ('ar', const Size(390, 844), 1.0, ShellLayout.phone),
            ('vi', const Size(320, 680), 2.0, ShellLayout.phone),
          ]) {
        await withShell(tester, layout: layout, scale: scale, locale: locale, (
          s,
        ) async {
          configureTestView(tester, size);
          await pumpFrames(tester, 4);

          s.controller.openShortcutsOverlay();
          await pumpFrames(tester, 8);
          final overlayRect = tester.getRect(find.byType(ShortcutsOverlay));
          for (final cap in find.byType(BistreKeycap).evaluate()) {
            final box = cap.renderObject! as RenderBox;
            final rect = box.localToGlobal(Offset.zero) & box.size;
            expect(rect.left, greaterThanOrEqualTo(overlayRect.left - 1));
            expect(rect.right, lessThanOrEqualTo(overlayRect.right + 1));
          }
          expect(tester.takeException(), isNull);

          s.controller
            ..closeShortcutsOverlay()
            ..toggleCommandPalette();
          await pumpFrames(tester, 8);
          expect(find.byType(CommandPalette), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    },
  );

  testWidgets(
    'Wave 40: BistreFocusRing inset mode and keycap contrast across presets and High Contrast',
    (tester) async {
      BistreFocusModality.reset();
      final node = FocusNode();
      addTearDown(node.dispose);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Center(
              child: BistreInteractive(
                focusNode: node,
                insetFocusRing: true,
                onTap: () {},
                builder: (_, _, _) => const SizedBox(width: 240, height: 40),
              ),
            ),
          ),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      node.requestFocus();
      await tester.pump(const Duration(milliseconds: 160));

      final ring = tester.widget<BistreFocusRing>(find.byType(BistreFocusRing));
      expect(ring.inset, isTrue);

      for (final preset in BistreThemePreset.presets) {
        final t = preset.theme;
        final hiFill = BistreHsv.blendOver(
          t.accentWax.withValues(alpha: t.isDark ? 0.22 : 0.12),
          t.bgElevated,
        );
        final ringContrast = BistreAccentOption.contrastRatio(
          focusRingColor(t),
          t.bgElevated,
        );
        final textContrast = BistreAccentOption.contrastRatio(
          t.inkPrimary,
          hiFill,
        );
        expect(ringContrast, greaterThanOrEqualTo(3.0));
        expect(textContrast, greaterThanOrEqualTo(4.5));
      }

      for (final isDark in <bool>[false, true]) {
        final hc = BistreThemeData.resolve(isDark: isDark, highContrast: true);
        expect(focusRingColor(hc), hc.borderControl);
        expect(
          BistreAccentOption.contrastRatio(hc.onAccentWax, hc.accentWax),
          greaterThanOrEqualTo(4.5),
        );
      }
    },
  );
}
