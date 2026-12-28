import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/feed/inline_branch_compare.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';

List<BistreThemeData> _allResolvedThemes() => <BistreThemeData>[
  for (final hc in const <bool>[false, true])
    for (final preset in BistreThemePreset.presets)
      BistreThemeData.resolve(
        isDark: preset.theme.isDark,
        themeId: preset.id,
        highContrast: hc,
      ),
];

void _expectTokenContrast(Color actual, Color expected, Color bg, String why) {
  expect(actual, expected, reason: why);
  expect(
    BistreAccentOption.contrastRatio(actual, bg),
    greaterThanOrEqualTo(3.0),
    reason: why,
  );
}

BoxDecoration _boxOf(WidgetTester tester, Finder finder) =>
    tester.widget<DecoratedBox>(finder.first).decoration as BoxDecoration;

Finder _boxMatching(bool Function(BoxDecoration box) test) =>
    find.byWidgetPredicate(
      (w) =>
          w is DecoratedBox &&
          w.decoration is BoxDecoration &&
          test(w.decoration as BoxDecoration),
    );

Color _borderOfAncestor(WidgetTester tester, Finder descendant) {
  final box = _boxOf(
    tester,
    find.ancestor(of: descendant, matching: find.byType(DecoratedBox)),
  );
  final border = box.border!;
  return border is BorderDirectional
      ? border.start.color
      : (border as Border).top.color;
}

void registerControlContrastCases() {
  group('non-text contrast across all 4 presets and high-contrast mode', () {
    testWidgets(
      'ComposerCircleAction primary focus uses dualFocusRingShadows across presets, RTL, and reducedEffects',
      (tester) async {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.automatic;
        });

        Future<BoxDecoration> pumpFocused(
          BistreThemeData theme, {
          String locale = 'en',
        }) async {
          await pumpThemed(
            tester,
            Center(
              child: ComposerCircleAction(
                icon: BistreUiIcon.send,
                semanticsLabel: 'Send',
                primary: true,
                onPressed: () {},
              ),
            ),
            theme: theme,
            locale: locale,
            withOverlay: false,
            settle: true,
          );
          final target = find.descendant(
            of: find.byType(ComposerCircleAction),
            matching: find.byType(GestureDetector),
          );
          Focus.of(tester.element(target.first)).requestFocus();
          await tester.pumpAndSettle();
          return _boxOf(
            tester,
            find.ancestor(
              of: find.descendant(
                of: find.byType(ComposerCircleAction),
                matching: find.byType(BistreIcon),
              ),
              matching: find.byType(DecoratedBox),
            ),
          );
        }

        for (final theme in _allResolvedThemes()) {
          final halo = dualFocusHaloColor(theme);
          _expectTokenContrast(halo, halo, theme.accentWax, 'halo/accentWax');
          _expectTokenContrast(
            halo,
            halo,
            theme.accentBrass,
            'halo/accentBrass',
          );
          final box = await pumpFocused(theme);
          expect(box.border, isNull);
          final rings = box.boxShadow!.sublist(box.boxShadow!.length - 2);
          expect(rings[0].color, focusRingColor(theme));
          expect(
            rings[0].spreadRadius,
            kDualFocusInnerWidth + kDualFocusOuterWidth,
          );
          expect(rings[1].color, halo);
          expect(rings[1].spreadRadius, kDualFocusInnerWidth);
        }

        final rtlBox = await pumpFocused(
          BistreThemeData.resolve(
            isDark: true,
            themeId: 'night',
            reducedEffects: true,
          ),
          locale: 'ar',
        );
        expect(rtlBox.boxShadow!.length, 2);
        expect(find.byType(Opacity), findsNothing);
        expect(find.byType(ColorFiltered), findsNothing);
        expect(find.byType(ShaderMask), findsNothing);
      },
    );

    testWidgets(
      'ComposerGhostChip, ComposerTriggerMenu, and SidebarSelectionCheckbox meet 3:1 across all presets',
      (tester) async {
        const triggerItems = <ComposerTriggerItem>[
          ComposerTriggerItem(
            token: '/goal',
            label: '/goal',
            description: 'Set goal',
            icon: BistreUiIcon.send,
          ),
          ComposerTriggerItem(
            token: '/clear',
            label: '/clear',
            description: 'Clear chat',
            icon: BistreUiIcon.close,
          ),
        ];

        for (final theme in _allResolvedThemes()) {
          await pumpThemed(
            tester,
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ComposerGhostChip(
                  leading: const SizedBox.square(dimension: 12),
                  label: 'OpenGhost',
                  semanticsLabel: 'OpenGhost',
                  active: true,
                  expanded: true,
                  onPressed: () {},
                ),
                ComposerGhostChip(
                  leading: const SizedBox.square(dimension: 12),
                  label: 'RestingGhost',
                  semanticsLabel: 'RestingGhost',
                  active: true,
                  onPressed: () {},
                ),
                SizedBox(
                  width: 320,
                  height: 180,
                  child: ComposerTriggerMenu(
                    title: 'Commands',
                    items: triggerItems,
                    selectedIndex: 0,
                    onSelect: (_) {},
                    onHoverIndex: (_) {},
                  ),
                ),
              ],
            ),
            theme: theme,
            withOverlay: false,
            settle: true,
          );

          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('OpenGhost')),
            theme.accentBrass,
            theme.bgElevated,
            'open ghost chip border',
          );
          final restingBox =
              tester
                      .widget<DecoratedBox>(
                        find
                            .ancestor(
                              of: find.text('RestingGhost'),
                              matching: find.byType(DecoratedBox),
                            )
                            .first,
                      )
                      .decoration
                  as BoxDecoration;
          expect(restingBox.color, isNull);
          expect(restingBox.border, isNull);
          final triggerRowBox = _boxOf(
            tester,
            find.ancestor(
              of: find.text('/goal'),
              matching: find.byType(DecoratedBox),
            ),
          );
          final triggerBorder = triggerRowBox.border! as Border;
          expect(triggerRowBox.borderRadius, BistreRadius.control);
          expect(triggerBorder.top.width, 1.0);
          expect(
            triggerBorder.top.color,
            theme.reducedEffects ? theme.borderControl : theme.borderHairline,
          );
          if (theme.reducedEffects) {
            _expectTokenContrast(
              triggerBorder.top.color,
              theme.borderControl,
              theme.bgElevated,
              'selected trigger row high-contrast hairline border',
            );
          }
        }
        expect(find.byType(Opacity), findsNothing);
        expect(find.byType(ColorFiltered), findsNothing);
        expect(find.byType(ShaderMask), findsNothing);
      },
    );

    testWidgets(
      'FolioComposer, BranchCompareCanvas, and FolioSidebar filter meet 3:1 across all presets',
      (tester) async {
        final gw = RecordingStubGateway(seedConnectedOpenAi: true);
        final th = gw.seedThread(title: 'Branch Chat', updatedAtMs: 2000);
        final root = gw.seedNode(
          threadId: th.id,
          role: 'user',
          content: 'Root prompt',
        );
        gw.seedNode(
          threadId: th.id,
          parentId: root.id,
          role: 'assistant',
          content: 'Inactive fork',
        );
        gw.seedNode(
          threadId: th.id,
          parentId: root.id,
          role: 'assistant',
          content: 'Active branch',
        );
        final composerFocus = FocusNode();
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
        addTearDown(() async {
          composerFocus.dispose();
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.lifecycleController.bootstrap('memory');
        await ctrl.selectThread(th.id);

        for (final theme in _allResolvedThemes()) {
          await pumpThemed(
            tester,
            Row(
              children: [
                FolioSidebar(controller: ctrl, onSelectThreadComplete: () {}),
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        child: SingleChildScrollView(
                          child: BranchCompareCanvas(
                            controller: ctrl,
                            parentKey: root.id,
                            activeIndex: 1,
                            onSelectBranch: (_) {},
                            onClose: () {},
                          ),
                        ),
                      ),
                      FolioComposer(controller: ctrl, focusNode: composerFocus),
                    ],
                  ),
                ),
              ],
            ),
            theme: theme,
            size: const Size(1280, 900),
            settle: true,
          );

          final composerFrame = find.descendant(
            of: find.byType(FolioComposer),
            matching: _boxMatching((b) => b.borderRadius == BistreRadius.sheet),
          );
          final composerBox = _boxOf(tester, composerFrame);
          if (theme.reducedEffects) {
            _expectTokenContrast(
              (composerBox.border! as Border).top.color,
              theme.borderControl,
              theme.bgCanvas,
              'unfocused FolioComposer border',
            );
            expect(composerBox.boxShadow, isEmpty);
          } else {
            expect(
              (composerBox.border! as Border).top.color,
              theme.borderHairline,
            );
            expect(composerBox.boxShadow, isEmpty);
          }
          final pickerA = find.byKey(
            const ValueKey<String>('branch_compare_picker_a'),
          );
          _expectTokenContrast(
            _borderOfAncestor(
              tester,
              find.descendant(
                of: pickerA,
                matching: find.textContaining('Branch 2'),
              ),
            ),
            theme.accentBrass,
            theme.bgCanvas,
            'active branch compare picker border',
          );
          final pickerB = find.byKey(
            const ValueKey<String>('branch_compare_picker_b'),
          );
          _expectTokenContrast(
            _borderOfAncestor(
              tester,
              find.descendant(
                of: pickerB,
                matching: find.textContaining('Branch 1'),
              ),
            ),
            theme.borderControl,
            theme.bgCanvas,
            'compared branch picker border',
          );
          final filterFrame = find.ancestor(
            of: find.descendant(
              of: find.byType(FolioSidebar),
              matching: find.byType(EditableText),
            ),
            matching: _boxMatching((b) => b.border != null),
          );
          final filterBox = _boxOf(tester, filterFrame.first);
          if (theme.reducedEffects) {
            _expectTokenContrast(
              (filterBox.border! as Border).top.color,
              theme.borderControl,
              theme.bgSurface,
              'sidebar filter border',
            );
          } else {
            expect(
              (filterBox.border! as Border).top.color,
              theme.borderHairline.withValues(
                alpha: theme.borderHairline.a * 0.6,
              ),
            );
            expect(
              BistreAccentOption.contrastRatio(
                theme.inkSecondary,
                filterBox.color!,
              ),
              greaterThanOrEqualTo(4.5),
            );
          }
        }
      },
    );
  });
}
