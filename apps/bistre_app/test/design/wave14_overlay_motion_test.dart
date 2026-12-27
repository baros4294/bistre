import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_interactive.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/overlays/popover_placement.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/shell/chrome/command_palette.dart';
import 'package:bistre_app/features/shell/chrome/global_search_hit_card.dart';
import 'package:bistre_app/features/shell/chrome/global_search_modal.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'CommandPalette renders eyebrow headers, instant clear button, and PaletteSelectionGlide',
    (t) async {
      await withShell(t, (s) async {
        s.controller.toggleCommandPalette();
        await t.pumpAndSettle();

        expect(find.byType(CommandPalette), findsOneWidget);
        final glideFinder = find.byType(PaletteSelectionGlide);
        expect(glideFinder, findsOneWidget);
        final initialGlideState = t.state(glideFinder);
        expect(
          find.byKey(const ValueKey<String>('palette_clear_query')),
          findsNothing,
        );

        final eyebrows = t
            .widgetList<InkText>(
              find.descendant(
                of: find.byType(CommandPalette),
                matching: find.byType(InkText),
              ),
            )
            .where((w) => w.role == InkTextRole.sectionEyebrow);
        expect(eyebrows, isNotEmpty);

        await t.enterText(
          find.descendant(
            of: find.byType(CommandPalette),
            matching: find.byType(EditableText),
          ),
          'settings',
        );
        await t.pump();
        expect(identical(t.state(glideFinder), initialGlideState), isTrue);
        await t.pumpAndSettle();

        final clearBtn = find.byKey(
          const ValueKey<String>('palette_clear_query'),
        );
        expect(clearBtn, findsOneWidget);

        await t.tap(clearBtn);
        await t.pump();
        expect(identical(t.state(glideFinder), initialGlideState), isTrue);
        await t.pumpAndSettle();
        expect(clearBtn, findsNothing);

        await t.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
        await t.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
        await t.pump(const Duration(milliseconds: 32));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'CommandPalette stays overflow-free at 320dp phone, 200% text scale, RTL Arabic, and Vietnamese',
    (t) async {
      for (final cfg in const [
        (size: Size(320, 640), scale: 2.0, locale: 'en'),
        (size: Size(390, 844), scale: 1.5, locale: 'ar'),
        (size: Size(360, 720), scale: 1.5, locale: 'vi'),
      ]) {
        await withShell(t, (s) async {
          t.view.physicalSize = cfg.size;
          t.view.devicePixelRatio = 1.0;
          t.platformDispatcher.textScaleFactorTestValue = cfg.scale;
          addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);

          s.controller.toggleCommandPalette();
          await t.pumpAndSettle();

          expect(find.byType(CommandPalette), findsOneWidget);
          expect(t.takeException(), isNull);
        }, locale: cfg.locale);
      }
    },
  );

  test('GlobalSearchHitCard match highlight meets WCAG 2.2 AA (>= 4.5:1) across all presets and High Contrast', () {
    for (final preset in BistreThemePreset.presets) {
      for (final highContrast in const [false, true]) {
        final theme = BistreThemeData.resolve(
          isDark: preset.theme.isDark,
          themeId: preset.id,
          highContrast: highContrast,
        );
        final (:ink, :wash) = GlobalSearchHitCard.matchHighlightColors(theme);
        final effectiveBg = BistreHsv.blendOver(wash, theme.bgElevated);
        final ratio = BistreAccentOption.contrastRatio(ink, effectiveBg);
        expect(
          ratio,
          greaterThanOrEqualTo(4.5),
          reason: 'preset=${preset.id} highContrast=$highContrast ratio=$ratio',
        );
      }
    }
  });

  testWidgets(
    'GlobalSearchModal uses quiet borderless filter dropdowns and instant clear affordance',
    (t) async {
      await withShell(t, (s) async {
        s.controller.openGlobalSearch();
        await t.pumpAndSettle();

        expect(find.byType(GlobalSearchModal), findsOneWidget);
        final dropdowns = t.widgetList<BistreDropdown<Object?>>(
          find.descendant(
            of: find.byType(GlobalSearchModal),
            matching: find.byWidgetPredicate((w) => w is BistreDropdown),
          ),
        );
        expect(dropdowns.length, greaterThanOrEqualTo(2));
        for (final d in dropdowns) {
          expect(d.quiet, isTrue);
        }

        await t.enterText(
          find.descendant(
            of: find.byType(GlobalSearchModal),
            matching: find.byType(EditableText),
          ),
          'query',
        );
        await t.pumpAndSettle();
        final clearBtn = find.byKey(
          const ValueKey<String>('palette_clear_query'),
        );
        expect(clearBtn, findsOneWidget);
        await t.tap(clearBtn);
        await t.pumpAndSettle();
        expect(clearBtn, findsNothing);
        expect(t.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'BistreAnchoredPopover inside FolioOverlay uses single FadeTransition and anchor-origin scale',
    (t) async {
      final ctrl = FolioOverlayController();
      final link = LayerLink();
      const theme = BistreThemeData.warmSepia;

      await t.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(size: Size(800, 600)),
            child: BistreTheme(
              data: theme,
              child: Overlay(
                initialEntries: [
                  OverlayEntry(
                    builder: (_) => Center(
                      child: Builder(
                        builder: (anchorCtx) => anchoredPopoverTrigger(
                          controller: ctrl,
                          link: link,
                          overlayBuilder: (_) => BistreAnchoredPopover(
                            anchorContext: anchorCtx,
                            link: link,
                            preferredWidth: 220,
                            onDismiss: ctrl.hide,
                            child: const SizedBox(
                              width: 220,
                              height: 120,
                              child: Text('Popover content'),
                            ),
                          ),
                          builder: (_, _) =>
                              const SizedBox(width: 80, height: 32),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      ctrl.show();
      await t.pump();
      await t.pump(const Duration(milliseconds: 48));

      final fades = find.descendant(
        of: find.byType(FolioOverlayFade),
        matching: find.byType(FadeTransition),
      );
      expect(fades, findsOneWidget);
      expect(find.byType(FolioFadeSlide), findsNothing);
      expect(find.byType(FractionalTranslation), findsOneWidget);

      await t.pumpAndSettle();
      ctrl.hide();
      await t.pump(const Duration(milliseconds: 48));
      expect(find.text('Popover content'), findsOneWidget);
      await t.pumpAndSettle();
      expect(find.text('Popover content'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'FolioModalBackdrop plays exit choreography and fires onExitComplete (and settles instantly with reduced motion)',
    (t) async {
      var exitCompleted = 0;
      Widget buildHost({required bool visible, required bool reduceMotion}) =>
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: MediaQueryData(
                size: const Size(800, 600),
                disableAnimations: reduceMotion,
              ),
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: FolioModalBackdrop(
                  visible: visible,
                  onDismiss: () {},
                  onExitComplete: () => exitCompleted++,
                  reduceMotionOverride: reduceMotion,
                  child: const SizedBox(width: 200, height: 120),
                ),
              ),
            ),
          );

      await t.pumpWidget(buildHost(visible: true, reduceMotion: false));
      await t.pumpAndSettle();
      await t.pumpWidget(buildHost(visible: false, reduceMotion: false));
      await t.pump(const Duration(milliseconds: 40));
      expect(exitCompleted, 0);
      await t.pumpAndSettle();
      expect(exitCompleted, 1);

      exitCompleted = 0;
      await t.pumpWidget(buildHost(visible: true, reduceMotion: true));
      await t.pump();
      await t.pumpWidget(buildHost(visible: false, reduceMotion: true));
      await t.pump();
      expect(exitCompleted, 1);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'BistreInteractive mounts EaseDecoration lazily only after receiving keyboard focus',
    (t) async {
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(
        () => FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.automatic,
      );
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      await t.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: BistreTheme(
            data: BistreThemeData.warmSepia,
            child: FocusScope(
              autofocus: true,
              child: BistreInteractive(
                focusNode: focusNode,
                onTap: () {},
                builder: (_, _, _) => const SizedBox(width: 60, height: 32),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(EaseDecoration), findsNothing);

      focusNode.requestFocus();
      await t.pump();
      expect(find.byType(EaseDecoration), findsOneWidget);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );
}
