import 'package:bistre_app/design/controls/bistre_focus_ring.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay_parts.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 25: Ctrl+/ opens ShortcutsOverlay, fuzzy search highlights keycaps, Esc dismisses',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        expect(ctrl.shortcutsOverlayOpen, isFalse);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.slash);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await pumpFrames(tester, 8);

        expect(ctrl.shortcutsOverlayOpen, isTrue);
        expect(find.byType(ShortcutsOverlay), findsOneWidget);
        expect(find.byType(ShortcutsSectionRail), findsOneWidget);

        final searchField = find.descendant(
          of: find.byKey(const ValueKey<String>('shortcuts_overlay_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(searchField, 'shift');
        await pumpFrames(tester, 6);

        expect(find.textContaining('/'), findsWidgets);
        final highlightedCaps = tester
            .widgetList<BistreKeycap>(find.byType(BistreKeycap))
            .where((cap) => cap.label == 'Shift' && cap.highlighted);
        expect(highlightedCaps, isNotEmpty);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 6);
        expect(ctrl.shortcutsOverlayOpen, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 12);

        expect(ctrl.shortcutsOverlayOpen, isFalse);
        expect(find.byType(ShortcutsOverlay), findsNothing);
      });
    },
  );

  testWidgets(
    'Wave 25: ShortcutsOverlay scales cleanly on 320 dp phone, 200% text, RTL Arabic, and Vietnamese',
    (tester) async {
      for (final (locale, size, scale) in <(String, Size, double)>[
        ('ar', const Size(390, 844), 1.0),
        ('vi', const Size(320, 680), 2.0),
      ]) {
        await withShell(
          tester,
          layout: ShellLayout.phone,
          scale: scale,
          locale: locale,
          (s) async {
            configureTestView(tester, size);
            await pumpFrames(tester, 4);
            s.controller.openShortcutsOverlay();
            await pumpFrames(tester, 10);

            expect(find.byType(ShortcutsOverlay), findsOneWidget);
            expect(find.byType(ShortcutsSectionRail), findsNothing);
            expect(
              find.byKey(
                const ValueKey<String>('shortcuts_compact_section_filter'),
              ),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }
    },
  );

  testWidgets(
    'Wave 25: BistreFocusRing reveals on keyboard traversal, suppresses on mouse click, honors reduced motion',
    (tester) async {
      BistreFocusModality.reset();
      final node = FocusNode();
      addTearDown(node.dispose);

      Widget harness({
        required bool disableAnimations,
        required bool highContrast,
      }) => MediaQuery(
        data: MediaQueryData(disableAnimations: disableAnimations),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.resolve(
              isDark: false,
              highContrast: highContrast,
            ),
            child: Center(
              child: BistreInteractive(
                focusNode: node,
                onTap: () {},
                builder: (_, _, _) => const SizedBox(width: 120, height: 40),
              ),
            ),
          ),
        ),
      );

      await tester.pumpWidget(
        harness(disableAnimations: false, highContrast: false),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      node.requestFocus();
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(FadeTransition), findsOneWidget);
      expect(find.byType(ScaleTransition), findsOneWidget);

      await tester.tap(find.byType(BistreInteractive));
      await tester.pump(const Duration(milliseconds: 160));
      expect(BistreFocusModality.pointerSuppressed.value, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump(const Duration(milliseconds: 160));
      expect(BistreFocusModality.pointerSuppressed.value, isFalse);

      await tester.pumpWidget(
        harness(disableAnimations: true, highContrast: true),
      );
      await tester.pump();
      expect(find.byType(FadeTransition), findsNothing);
      final hcTheme = BistreThemeData.resolve(
        isDark: false,
        highContrast: true,
      );
      expect(focusRingColor(hcTheme), hcTheme.borderControl);
    },
  );

  testWidgets(
    'Wave 25: BistreKeycapGroup uses Inter tabular typography and meets WCAG AA contrast across presets',
    (tester) async {
      for (final preset in BistreThemePreset.presets) {
        final theme = preset.theme;
        final ratio = BistreAccentOption.contrastRatio(
          theme.inkPrimary,
          theme.bgElevated,
        );
        expect(ratio, greaterThanOrEqualTo(4.5));
      }

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.rtl,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Center(
              child: BistreKeycapGroup(combo: 'Ctrl+Shift+F', query: 'shift'),
            ),
          ),
        ),
      );
      final texts = tester.widgetList<Text>(find.byType(Text)).toList();
      expect(texts.map((t) => t.data), <String>['Ctrl', 'Shift', 'F']);
      expect(texts.first.style?.fontFamily, BistreTypography.fontProse);
      expect(
        texts.first.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
      expect(BistreKeycapGroup.tokenMatchesQuery('Shift', 'shift'), isTrue);
      expect(BistreKeycapGroup.tokenMatchesQuery('Ctrl', 'shift'), isFalse);
      expect(L10nKey.shortcutsOverlayTitle, isNotNull);
    },
  );
}
