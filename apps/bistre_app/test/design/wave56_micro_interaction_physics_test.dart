import 'dart:io';

import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/overlays/hover_hint_surface.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/design_fixtures.dart';
import '../support/shell_harness.dart';

BoxDecoration _easeBoxOf(WidgetTester tester, Finder root) {
  final box = tester.widget<DecoratedBox>(
    find
        .descendant(
          of: find.descendant(of: root, matching: find.byType(EaseDecoration)),
          matching: find.byType(DecoratedBox),
        )
        .first,
  );
  return box.decoration as BoxDecoration;
}

void main() {
  group(
    'Wave 56 micro-interaction physics, tooltips, scrollbars & dividers',
    () {
      testWidgets(
        'secondary controls differentiate hover vs press ink, keep zero-jump focus rings, and set pointer cursors',
        (tester) async {
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.alwaysTraditional;
          addTearDown(
            () => FocusManager.instance.highlightStrategy =
                FocusHighlightStrategy.automatic,
          );
          final theme = BistreThemeData.resolve(isDark: false);
          final btnFocus = FocusNode();
          addTearDown(btnFocus.dispose);
          var dropdownOpen = false;
          await pumpThemed(
            tester,
            FocusScope(
              autofocus: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: [
                  EngravedButton(
                    label: 'Export',
                    focusNode: btnFocus,
                    onPressed: () {},
                  ),
                  const EngravedButton(label: 'Disabled', onPressed: null),
                  BistreIconButton(
                    icon: BistreUiIcon.copy,
                    semanticsLabel: 'Copy',
                    shortcut: 'Ctrl+C',
                    onPressed: () {},
                  ),
                  const BistreIconButton(
                    icon: BistreUiIcon.trash,
                    semanticsLabel: 'Delete disabled',
                    onPressed: null,
                  ),
                  BistreDropdown<String>(
                    selected: 'a',
                    semanticsLabel: 'Mode',
                    options: const [
                      BistreDropdownOption(value: 'a', label: 'Alpha'),
                      BistreDropdownOption(value: 'b', label: 'Beta'),
                    ],
                    onSelected: (_) => dropdownOpen = true,
                  ),
                ],
              ),
            ),
            theme: theme,
            settle: true,
          );

          final enabledBtn = find.widgetWithText(EngravedButton, 'Export');
          final disabledBtn = find.widgetWithText(EngravedButton, 'Disabled');
          final iconBtn = find.byType(BistreIconButton).first;
          final disabledIcon = find.byType(BistreIconButton).last;

          MouseCursor cursorOf(Finder f) => tester
              .widget<FocusableActionDetector>(
                find.descendant(
                  of: f,
                  matching: find.byType(FocusableActionDetector),
                ),
              )
              .mouseCursor;

          expect(cursorOf(enabledBtn), SystemMouseCursors.click);
          expect(cursorOf(disabledBtn), SystemMouseCursors.basic);
          expect(cursorOf(disabledIcon), SystemMouseCursors.basic);

          final mouse = await createMouseAtOrigin(tester);
          await mouse.moveTo(tester.getCenter(enabledBtn));
          await tester.pumpAndSettle();
          final hoveredFill = _easeBoxOf(tester, enabledBtn).color;
          await mouse.down(tester.getCenter(enabledBtn));
          await tester.pumpAndSettle();
          final pressedFill = _easeBoxOf(tester, enabledBtn).color;
          await mouse.up();
          await tester.pumpAndSettle();
          expect(pressedFill, isNot(hoveredFill));

          await mouse.moveTo(tester.getCenter(iconBtn));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          final iconHoverFill = _easeBoxOf(tester, iconBtn).color!;
          await mouse.down(tester.getCenter(iconBtn));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          final iconPressFill = _easeBoxOf(tester, iconBtn).color!;
          await mouse.up();
          await tester.pumpAndSettle();
          expect(iconPressFill.a, greaterThan(iconHoverFill.a));

          final sizeBeforeFocus = tester.getSize(enabledBtn);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          btnFocus.requestFocus();
          await tester.pumpAndSettle();
          expect(tester.getSize(enabledBtn), sizeBeforeFocus);
          expect(_easeBoxOf(tester, enabledBtn).boxShadow, isNotEmpty);

          expect(
            find.descendant(
              of: find.byType(BistreDropdown<String>),
              matching: find.byType(VSyncDisclosureChevron),
            ),
            findsOneWidget,
          );
          expect(dropdownOpen, isFalse);
          expect(find.byType(Opacity), findsNothing);
          expect(find.byType(ColorFiltered), findsNothing);
        },
      );

      testWidgets(
        'HoverHint uses shadow-free editorial surface, kbd shortcut, VSYNC fade+slide, and suppresses redundant chip/button hints',
        (tester) async {
          HoverHint.resetOverlaySuppression();
          addTearDown(HoverHint.resetOverlaySuppression);
          final theme = BistreThemeData.resolve(isDark: false);
          await pumpThemed(
            tester,
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: [
                  BistreIconButton(
                    icon: BistreUiIcon.search,
                    semanticsLabel: 'Search chats',
                    shortcut: 'Ctrl+K',
                    onPressed: () {},
                  ),
                  InkChip(label: 'Active', selected: false, onSelected: () {}),
                  EngravedButton(
                    label: 'Save',
                    semanticsLabel: 'Save',
                    onPressed: () {},
                  ),
                ],
              ),
            ),
            theme: theme,
            settle: true,
          );

          final mouse = await createMouseAtOrigin(tester);
          await mouse.moveTo(tester.getCenter(find.byType(InkChip)));
          await tester.pump(const Duration(milliseconds: 650));
          expect(find.byType(HoverHintMotionSurface), findsNothing);

          await mouse.moveTo(tester.getCenter(find.byType(EngravedButton)));
          await tester.pump(const Duration(milliseconds: 650));
          expect(find.byType(HoverHintMotionSurface), findsNothing);

          await mouse.moveTo(tester.getCenter(find.byType(BistreIconButton)));
          await tester.pump(const Duration(milliseconds: 520));
          await tester.pump(const Duration(milliseconds: 16));
          expect(find.byType(HoverHintMotionSurface), findsOneWidget);
          expect(find.text('Search chats'), findsOneWidget);
          expect(find.byType(BistreKeycapGroup), findsOneWidget);

          final surface = tester.widget<FolioSurface>(
            find.descendant(
              of: find.byType(HoverHintMotionSurface),
              matching: find.byType(FolioSurface),
            ),
          );
          expect(surface.tone, FolioTone.elevated);
          expect(surface.boxShadow, isNull);

          await tester.pumpAndSettle();
          await mouse.moveTo(Offset.zero);
          await tester.pump(const Duration(milliseconds: 90));
          await tester.pump(const Duration(milliseconds: 32));
          expect(find.byType(HoverHintMotionSurface), findsOneWidget);
          await tester.pumpAndSettle();
          expect(find.byType(HoverHintMotionSurface), findsNothing);
        },
      );

      testWidgets(
        'reduced motion snaps PressFeedback, HoverHint, VSyncDisclosureChevron, and BistreScrollbar in 0 ms',
        (tester) async {
          HoverHint.resetOverlaySuppression();
          addTearDown(HoverHint.resetOverlaySuppression);
          final hcTheme = BistreThemeData.resolve(
            isDark: false,
            highContrast: true,
          );
          final ctrl = ScrollController();
          addTearDown(ctrl.dispose);
          await pumpThemed(
            tester,
            MediaQuery(
              data: const MediaQueryData(
                size: Size(480, 320),
                disableAnimations: true,
              ),
              child: Column(
                children: [
                  BistreIconButton(
                    icon: BistreUiIcon.copy,
                    semanticsLabel: 'Copy snippet',
                    onPressed: () {},
                  ),
                  const VSyncDisclosureChevron(open: true, vertical: true),
                  const FolioDivider(),
                  Expanded(
                    child: BistreScrollbar(
                      controller: ctrl,
                      thumbVisibility: true,
                      child: ListView(
                        controller: ctrl,
                        children: const [SizedBox(height: 600)],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            theme: hcTheme,
            settle: true,
          );

          final rawSb = tester.widget<RawScrollbar>(find.byType(RawScrollbar));
          expect(rawSb.fadeDuration, Duration.zero);
          expect(rawSb.thickness, 5.0);

          final dividerBox = tester.widget<ColoredBox>(
            find.descendant(
              of: find.byType(FolioDivider),
              matching: find.byType(ColoredBox),
            ),
          );
          expect(dividerBox.color, hcTheme.borderControl);

          final mouse = await createMouseAtOrigin(tester);
          await mouse.moveTo(tester.getCenter(find.byType(BistreIconButton)));
          await tester.pump(const Duration(milliseconds: 520));
          expect(find.text('Copy snippet'), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(HoverHintMotionSurface),
              matching: find.byType(FadeTransition),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: find.byType(VSyncDisclosureChevron),
              matching: find.byType(AnimatedRotation),
            ),
            findsNothing,
          );
        },
      );

      testWidgets(
        'HoverHint clamps cleanly inside 320 dp viewport edges in LTR and Arabic RTL at 200% text scale',
        (tester) async {
          final mouse = await createMouseAtOrigin(tester);
          for (final dir in const [TextDirection.ltr, TextDirection.rtl]) {
            HoverHint.resetOverlaySuppression();
            await pumpThemed(
              tester,
              Directionality(
                textDirection: dir,
                child: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(320, 480),
                    textScaler: TextScaler.linear(2.0),
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.topEnd,
                    child: BistreIconButton(
                      icon: BistreUiIcon.settings,
                      semanticsLabel: dir == TextDirection.rtl
                          ? 'إعدادات مساحة العمل المتقدمة'
                          : 'Workspace settings and shortcuts',
                      onPressed: () {},
                    ),
                  ),
                ),
              ),
              size: const Size(320, 480),
              settle: true,
            );

            await mouse.moveTo(tester.getCenter(find.byType(BistreIconButton)));
            await tester.pump(const Duration(milliseconds: 550));
            await tester.pumpAndSettle();

            final tipRect = tester.getRect(find.byType(HoverHintMotionSurface));
            expect(tipRect.left, greaterThanOrEqualTo(8.0));
            expect(tipRect.right, lessThanOrEqualTo(312.0));
            expect(tipRect.top, greaterThanOrEqualTo(8.0));
            expect(tipRect.bottom, lessThanOrEqualTo(472.0));
            expect(tester.takeException(), isNull);
            await mouse.moveTo(Offset.zero);
            await tester.pumpAndSettle();
          }
        },
      );

      testWidgets(
        'BistreScrollbar meets WCAG 2.2 AA contrast across all 4 presets + High Contrast and renders cleanly in Vietnamese at 320 dp 200%',
        (tester) async {
          for (final preset in BistreThemePreset.presets) {
            for (final hc in const [false, true]) {
              final theme = BistreThemeData.resolve(
                isDark: preset.theme.isDark,
                themeId: preset.id,
                highContrast: hc,
              );
              final minRatio = hc ? 3.5 : 3.0;
              for (final hovered in const [false, true]) {
                final thumb = BistreScrollbar.resolveThumbColor(
                  theme,
                  hovered: hovered,
                );
                expect(
                  BistreAccentOption.contrastRatio(thumb, theme.bgCanvas),
                  greaterThanOrEqualTo(minRatio),
                );
                expect(
                  BistreAccentOption.contrastRatio(thumb, theme.bgSurface),
                  greaterThanOrEqualTo(minRatio),
                );
              }
            }
          }

          final ctrl = ScrollController();
          addTearDown(ctrl.dispose);
          await pumpThemed(
            tester,
            MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 480),
                textScaler: TextScaler.linear(2.0),
              ),
              child: BistreScrollbar(
                controller: ctrl,
                thumbVisibility: true,
                child: ListView(
                  controller: ctrl,
                  padding: const EdgeInsetsDirectional.all(12),
                  children: [
                    EngravedButton(
                      label: 'Xuất cuộc trò chuyện',
                      icon: BistreUiIcon.copy,
                      onPressed: () {},
                    ),
                    const SizedBox(height: 8),
                    const FolioDivider(indent: 8, endIndent: 8),
                    const SizedBox(height: 8),
                    BistreCopyIconButton(
                      semanticsLabel: 'Sao chép đoạn mã',
                      onCopy: () {},
                    ),
                    const SizedBox(height: 500),
                  ],
                ),
              ),
            ),
            size: const Size(320, 480),
            settle: true,
          );
          expect(tester.takeException(), isNull);
        },
      );

      test('Wave 56 touched files contain zero U+2014 em dashes', () {
        final root = Directory('lib').existsSync()
            ? Directory.current
            : Directory('apps/bistre_app');
        final repoRoot = Directory('${root.path}/../..');
        final paths = <String>[
          '${root.path}/lib/design/controls/bistre_scrollbar.dart',
          '${root.path}/lib/design/overlays/hover_hint.dart',
          '${root.path}/lib/design/overlays/hover_hint_surface.dart',
          '${root.path}/lib/design/primitives/engraved_button.dart',
          '${root.path}/lib/design/primitives/bistre_icons.dart',
          '${root.path}/lib/design/primitives/ink_chip.dart',
          '${root.path}/lib/design/primitives/folio_surfaces.dart',
          '${root.path}/test/design/wave56_micro_interaction_physics_test.dart',
          '${repoRoot.path}/docs/UI_DESIGN.md',
        ];
        for (final p in paths) {
          final content = File(p).readAsStringSync();
          expect(
            content.contains('\u2014'),
            isFalse,
            reason: 'U+2014 em dash found in $p',
          );
        }
      });
    },
  );
}
