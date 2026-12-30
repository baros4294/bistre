import 'package:bistre_app/design/controls/bistre_segmented_control.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/palette_modal_frame.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 65: CommandPalette recessed well, model switching, VSYNC exit, and zero chip rows',
    (tester) async {
      await withShell(tester, (s) async {
        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 8);

        expect(find.byType(CommandPalette), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('palette_search_well')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(CommandPalette),
            matching: find.byType(BistreSegmentedControl),
          ),
          findsNothing,
        );

        final input = find.descendant(
          of: find.byType(CommandPalette),
          matching: find.byType(EditableText),
        );
        await tester.enterText(input, 'test-chat-model');
        await pumpFrames(tester, 4);
        expect(find.text('Switch model'), findsOneWidget);
        expect(find.text('1 / 1'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await pumpFrames(tester, 2);
        expect(s.controller.commandPaletteOpen, isFalse);
        await pumpFrames(tester, 14);
        expect(find.byType(CommandPalette), findsNothing);
      });
    },
  );

  testWidgets(
    'Wave 65: ComposerTriggerMenu slash fuzzy highlights, keyboard nav, and recessed header',
    (tester) async {
      await withShell(tester, (s) async {
        final field = find.descendant(
          of: find.byType(FolioComposer),
          matching: find.byType(EditableText),
        );
        await tester.tap(field);
        await tester.enterText(field, '/co');
        await pumpFrames(tester, 6);

        expect(find.byType(ComposerTriggerMenu), findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('composer_trigger_header_well')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('composer_trigger_list')), findsOneWidget);
        expect(
          find.byKey(const Key('composer_trigger_nav_hint')),
          findsOneWidget,
        );

        final menuTexts = tester.widgetList<Text>(
          find.descendant(
            of: find.byType(ComposerTriggerMenu),
            matching: find.byType(Text),
          ),
        );
        final hasFuzzySpan = menuTexts.any((t) {
          final span = t.textSpan;
          if (span is! TextSpan || span.children == null) return false;
          return span.children!.any(
            (c) => c is TextSpan && c.style?.backgroundColor != null,
          );
        });
        expect(hasFuzzySpan, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await pumpFrames(tester, 4);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await pumpFrames(tester, 14);
        expect(find.byType(ComposerTriggerMenu), findsNothing);
      });
    },
  );

  testWidgets(
    'Wave 65: Uniform BistreKeycap optical height and WCAG AA contrast across 4 presets + HC',
    (tester) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  BistreKeycapGroup(combo: '↑+↓'),
                  BistreKeycapGroup(combo: 'Ctrl+,'),
                  BistreKeycapGroup(combo: 'Tab'),
                  BistreKeycapGroup(combo: 'Enter'),
                  BistreKeycapGroup(combo: 'Esc'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final heights = find
          .byType(BistreKeycap)
          .evaluate()
          .map((e) => (e.renderObject! as RenderBox).size.height)
          .toList();
      expect(heights.length, greaterThanOrEqualTo(6));
      final minH = heights.reduce((a, b) => a < b ? a : b);
      final maxH = heights.reduce((a, b) => a > b ? a : b);
      expect(maxH - minH, lessThanOrEqualTo(1.0));

      for (final preset in BistreThemePreset.presets) {
        final t = preset.theme;
        final shadows = paletteElevatedShadows(t);
        expect(shadows.every((s) => s.blurRadius <= 16.0), isTrue);
        final well = t.recessedSurfaceOn(
          t.bgElevated,
          lightDepth: 0.04,
          darkDepth: 0.24,
        );
        expect(
          BistreAccentOption.contrastRatio(t.inkPrimary, well),
          greaterThanOrEqualTo(4.5),
        );
        for (final surface in <Color>[t.bgCanvas, t.bgSurface, t.bgElevated]) {
          expect(
            BistreAccentOption.contrastRatio(focusRingColor(t), surface),
            greaterThanOrEqualTo(3.0),
          );
        }
      }
      final hc = BistreThemeData.resolve(isDark: true, highContrast: true);
      expect(paletteElevatedShadows(hc), isEmpty);
      expect(focusRingColor(hc), hc.borderControl);
    },
  );

  testWidgets(
    'Wave 65: Reduced-motion instant snap and responsive RTL / 320 dp / 200% layout integrity',
    (tester) async {
      await withShell(tester, (s) async {
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        s.controller.toggleCommandPalette();
        await pumpFrames(tester, 2);
        expect(find.byType(CommandPalette), findsOneWidget);
        s.controller.closeCommandPalette();
        await tester.pump();
        expect(find.byType(CommandPalette), findsNothing);
      });

      for (final (locale, size, scale, layout)
          in <(String, Size, double, ShellLayout)>[
            ('en', const Size(360, 780), 1.0, ShellLayout.phone),
            ('ar', const Size(360, 780), 1.0, ShellLayout.phone),
            ('vi', const Size(320, 680), 2.0, ShellLayout.phone),
          ]) {
        await withShell(tester, layout: layout, scale: scale, locale: locale, (
          s,
        ) async {
          configureTestView(tester, size);
          await pumpFrames(tester, 4);
          s.controller.toggleCommandPalette();
          await pumpFrames(tester, 6);
          expect(find.byType(CommandPalette), findsOneWidget);
          expect(find.byType(PaletteSelectionGlide), findsOneWidget);
          expect(tester.takeException(), isNull);

          s.controller.closeCommandPalette();
          await pumpFrames(tester, 12);
          final field = find.descendant(
            of: find.byType(FolioComposer),
            matching: find.byType(EditableText),
          );
          await tester.tap(field);
          await tester.enterText(field, '/');
          await pumpFrames(tester, 6);
          expect(find.byType(ComposerTriggerMenu), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    },
  );
}
