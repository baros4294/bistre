import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_decorations.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_phone_controls.dart';
import 'package:bistre_app/features/chat/composer/composer_trigger_menu.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/chat/overlays/session_tree_overlay.dart';
import 'package:bistre_app/features/quick_ask/quick_ask_screen.dart';
import 'package:bistre_app/features/settings/providers/spend_breakdown_section.dart';
import 'package:bistre_app/features/shell/chrome/chat_tab_strip.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_bulk_bar.dart';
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
  return (box.border! as Border).top.color;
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
          expect(rings[0].color, theme.accentBrass);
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
                  label: 'ActiveGhost',
                  semanticsLabel: 'ActiveGhost',
                  active: true,
                  onPressed: () {},
                ),
                ComposerTrayPillScope(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ComposerGhostChip(
                        leading: const SizedBox.square(dimension: 12),
                        label: 'TonalActive',
                        semanticsLabel: 'TonalActive',
                        active: true,
                        onPressed: () {},
                      ),
                      ComposerGhostChip(
                        leading: const SizedBox.square(dimension: 12),
                        label: 'TonalRest',
                        semanticsLabel: 'TonalRest',
                        onPressed: () {},
                      ),
                    ],
                  ),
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
                KeyedSubtree(
                  key: const ValueKey<String>('sidebar_checkbox'),
                  child: buildSidebarSelectionCheckbox(theme, false),
                ),
              ],
            ),
            theme: theme,
            withOverlay: false,
            settle: true,
          );

          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('ActiveGhost')),
            theme.accentBrass,
            theme.bgElevated,
            'active non-tonal chip border',
          );
          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('TonalActive')),
            theme.accentBrass,
            theme.bgSurface,
            'active tonal chip border',
          );
          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('TonalRest')),
            theme.borderControl,
            theme.bgSurface,
            'resting tonal chip border',
          );
          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('/goal')),
            theme.accentBrass,
            theme.bgElevated,
            'selected trigger row border',
          );
          final cbBorder =
              (_boxOf(
                        tester,
                        find.descendant(
                          of: find.byKey(
                            const ValueKey<String>('sidebar_checkbox'),
                          ),
                          matching: find.byType(DecoratedBox),
                        ),
                      ).border!
                      as Border)
                  .top
                  .color;
          _expectTokenContrast(
            cbBorder,
            theme.borderControl,
            theme.bgSurface,
            'unchecked sidebar checkbox border',
          );
        }
        expect(find.byType(Opacity), findsNothing);
        expect(find.byType(ColorFiltered), findsNothing);
        expect(find.byType(ShaderMask), findsNothing);
      },
    );

    testWidgets(
      'ChatTabStrip, QuickAskScreen model pill, and SpendBreakdownSection zero-cost bars meet 3:1 across all presets',
      (tester) async {
        const breakdown = EngineWalletSpendBreakdown(
          totalCostMicros: 4500,
          totalRequests: 1,
          totalInputTokens: 100,
          totalOutputTokens: 50,
          byDay: <EngineDailySpendRow>[
            EngineDailySpendRow(
              dayUtc: '2026-01-01',
              requests: 0,
              inputTokens: 0,
              outputTokens: 0,
              costMicros: 0,
            ),
            EngineDailySpendRow(
              dayUtc: '2026-01-02',
              requests: 1,
              inputTokens: 100,
              outputTokens: 50,
              costMicros: 4500,
            ),
          ],
        );
        final gw = RecordingStubGateway(seedConnectedOpenAi: true)
          ..on<EngineWalletSpendBreakdown>(
            'getWalletSpendBreakdown',
            (_) => breakdown,
          );
        final t1 = gw.seedThread(title: 'Alpha Tab', updatedAtMs: 2000);
        final t2 = gw.seedThread(title: 'Beta Tab', updatedAtMs: 1000);
        final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New');
        addTearDown(() async {
          ctrl.dispose();
          await gw.shutdown();
        });
        await ctrl.bootstrap('memory');
        await ctrl.selectThread(t2.id);
        await ctrl.selectThread(t1.id);

        for (final theme in _allResolvedThemes()) {
          await pumpThemed(
            tester,
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(width: 600, child: ChatTabStrip(controller: ctrl)),
                SizedBox(height: 220, child: QuickAskScreen(controller: ctrl)),
                SizedBox(
                  height: 240,
                  child: SingleChildScrollView(
                    child: SpendBreakdownSection(controller: ctrl),
                  ),
                ),
              ],
            ),
            theme: theme,
            size: const Size(1280, 900),
            settle: true,
          );

          final tabBox = find.ancestor(
            of: find.text('Alpha Tab'),
            matching: _boxMatching((b) => b.color == theme.bgElevated),
          );
          _expectTokenContrast(
            (_boxOf(tester, tabBox).border! as Border).top.color,
            theme.borderControl,
            theme.bgCanvas,
            'selected chat tab border',
          );
          _expectTokenContrast(
            _borderOfAncestor(
              tester,
              find.descendant(
                of: find.byType(QuickAskScreen),
                matching: find.text(ctrl.activeProviderModelDisplay),
              ),
            ),
            theme.borderControl,
            theme.bgSurface,
            'Quick Ask model pill border',
          );
          final zeroBar = find.descendant(
            of: find.byKey(const ValueKey<String>('spend_daily_strip')),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.decoration is BoxDecoration &&
                  (w.decoration! as BoxDecoration).color == theme.borderControl,
            ),
          );
          expect(zeroBar, findsOneWidget);
          _expectTokenContrast(
            theme.borderControl,
            theme.borderControl,
            theme.bgSurface,
            'zero-cost spend bar fill',
          );
        }
      },
    );

    testWidgets(
      'FolioComposer, SessionTreeOverlay, and FolioSidebar filter meet 3:1 across all presets',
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
        await ctrl.bootstrap('memory');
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
                        child: SessionTreeOverlay(
                          controller: ctrl,
                          onClose: () {},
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
          _expectTokenContrast(
            (_boxOf(tester, composerFrame).border! as Border).top.color,
            theme.borderControl,
            theme.bgCanvas,
            'unfocused FolioComposer border',
          );
          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('Active branch')),
            theme.accentBrass,
            theme.bgElevated,
            'active tree row border',
          );
          _expectTokenContrast(
            _borderOfAncestor(tester, find.text('Inactive fork')),
            theme.borderControl,
            theme.bgElevated,
            'inactive tree row border',
          );
          final inactiveRow = find.ancestor(
            of: find.text('Inactive fork'),
            matching: find.byType(Row),
          );
          final dotBox = find.descendant(
            of: inactiveRow.first,
            matching: _boxMatching((b) => b.shape == BoxShape.circle),
          );
          _expectTokenContrast(
            _boxOf(tester, dotBox).color!,
            theme.inkMuted,
            theme.bgElevated,
            'inactive tree node dot',
          );
          final filterFrame = find.descendant(
            of: find.byType(FolioSidebar),
            matching: _boxMatching(
              (b) => b.borderRadius == BistreRadius.card && b.border != null,
            ),
          );
          _expectTokenContrast(
            (_boxOf(tester, filterFrame).border! as Border).top.color,
            theme.borderControl,
            theme.bgSurface,
            'sidebar filter border',
          );
        }
      },
    );
  });
}
