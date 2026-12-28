import 'package:bistre_app/bridge/bistre_engine.dart'
    show EngineMcpServerConfig;
import 'package:bistre_app/design/controls/bistre_settings_section.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart'
    show EngravedButton;
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/appearance/appearance_settings_rows.dart';
import 'package:bistre_app/features/settings/shared/settings_helpers.dart'
    show SettingsExpandableSection;
import 'package:bistre_app/features/settings/shared/settings_rows.dart'
    show SettingsSubpageHeader;
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Desktop Settings expands navigation rail and fills wide detail pane across all tabs',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await openSettingsTab(tester, s.controller, SettingsTab.general);
        final navRect = tester.getRect(
          find.byType(SlidingRubricSelectionRail<SettingsTab>),
        );
        expect(navRect.width, greaterThanOrEqualTo(280.0));

        for (final tab in const <SettingsTab>[
          SettingsTab.general,
          SettingsTab.appearance,
          SettingsTab.providers,
          SettingsTab.defaultModels,
          SettingsTab.trust,
          SettingsTab.agent,
          SettingsTab.data,
        ]) {
          await openSettingsTab(tester, s.controller, tab);
          final sections = find.byType(BistreSettingsSection);
          expect(sections, findsWidgets, reason: 'sections on $tab');
          final rects = sections
              .evaluate()
              .map((e) => tester.getRect(find.byWidget(e.widget)))
              .toList();
          final maxRight = rects
              .map((r) => r.right)
              .reduce((a, b) => a > b ? a : b);
          expect(
            maxRight,
            greaterThanOrEqualTo(1820.0),
            reason: '$tab should fill 1920dp desktop without dead right gutter',
          );
          for (var i = 0; i < rects.length; i++) {
            for (var j = i + 1; j < rects.length; j++) {
              final a = rects[i];
              final b = rects[j];
              final verticalOverlap = a.top < b.bottom && b.top < a.bottom;
              final sideBySide = a.right <= b.left || b.right <= a.left;
              expect(
                verticalOverlap && sideBySide,
                isFalse,
                reason:
                    '$tab must stack sections vertically in one continuous column ($a vs $b)',
              );
            }
          }
        }
        // Verify Agent > Background stacks Background survival and Device Control
        // vertically in a single full-width column (zero two-column whitespace).
        s.controller.openSettingsAt(
          SettingsTab.agent,
          sectionKey: 'background',
        );
        await tester.pumpAndSettle();
        final bgRects = find
            .byType(BistreSettingsSection)
            .evaluate()
            .map((e) => tester.getRect(find.byWidget(e.widget)))
            .toList();
        expect(bgRects.length, greaterThanOrEqualTo(2));
        for (final rect in bgRects) {
          expect(
            rect.right,
            greaterThanOrEqualTo(1820.0),
            reason: 'Background section must span full expanded detail pane',
          );
        }
        for (var i = 0; i < bgRects.length - 1; i++) {
          expect(
            bgRects[i].bottom,
            lessThanOrEqualTo(bgRects[i + 1].top),
            reason:
                'Background sections must stack vertically, never side-by-side',
          );
        }
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Settings enforces one sidebar, zero multi-column splits, clean single-column drill-down subpages, and single-expand menus',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        for (final tab in const <SettingsTab>[
          SettingsTab.general,
          SettingsTab.appearance,
          SettingsTab.providers,
          SettingsTab.defaultModels,
          SettingsTab.trust,
          SettingsTab.agent,
          SettingsTab.data,
        ]) {
          await openSettingsTab(tester, s.controller, tab);
          expect(
            find.byType(SlidingRubricSelectionRail<SettingsTab>),
            findsOneWidget,
            reason: 'Exactly one Settings sidebar rail on $tab',
          );
        }

        // Providers uses a clean single-column drill-down subpage (Providers >
        // Provider name > Provider settings) with SettingsSubpageHeader and
        // zero dual sidebars or master-detail split panes.
        await openSettingsTab(tester, s.controller, SettingsTab.providers);
        final firstProvider = s.controller.providers.first.name;
        await tester.tap(find.text(firstProvider).first);
        await tester.pumpAndSettle();
        expect(find.byType(SettingsSubpageHeader), findsOneWidget);
        expect(
          find.byType(SlidingRubricSelectionRail<SettingsTab>),
          findsOneWidget,
          reason: 'Drill-down subpage keeps exactly one Settings sidebar rail',
        );
        final subpageRects = find
            .byType(BistreSettingsSection)
            .evaluate()
            .map((e) => tester.getRect(find.byWidget(e.widget)))
            .toList();
        expect(subpageRects, isNotEmpty);
        for (var i = 0; i < subpageRects.length - 1; i++) {
          expect(
            subpageRects[i].bottom,
            lessThanOrEqualTo(subpageRects[i + 1].top),
            reason: 'Drill-down subpage sections must stack vertically',
          );
        }
        await tester.tap(
          find.descendant(
            of: find.byType(SettingsSubpageHeader),
            matching: find.text('Providers'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SettingsSubpageHeader), findsNothing);

        // Agent hub uses single-expand inline sections (opening one closes prior).
        s.controller.openSettingsAt(
          SettingsTab.agent,
          sectionKey: 'background',
        );
        await tester.pumpAndSettle();
        expect(find.byType(SettingsExpandableSection), findsWidgets);
        final openAfterBg = tester
            .widgetList<SettingsExpandableSection>(
              find.byType(SettingsExpandableSection),
            )
            .where((w) => w.expanded)
            .length;
        expect(openAfterBg, 1);

        await s.controller.addMcpServer(
          const EngineMcpServerConfig(
            id: 'srv_drilldown',
            name: 'Local Files',
            transport: 'stdio',
            command: 'npx',
            args: <String>['-y', '@modelcontextprotocol/server-filesystem'],
          ),
        );
        s.controller.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mcp_master_detail_split')), findsNothing);
        final openAfterMcp = tester
            .widgetList<SettingsExpandableSection>(
              find.byType(SettingsExpandableSection),
            )
            .where((w) => w.expanded)
            .length;
        expect(openAfterMcp, 1);

        // Agent > MCP > <Server name> uses clean single-column drill-down subpage.
        await tester.tap(
          find.byKey(const ValueKey<String>('mcp_row_srv_drilldown')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SettingsSubpageHeader), findsOneWidget);
        expect(
          find.byType(SlidingRubricSelectionRail<SettingsTab>),
          findsOneWidget,
          reason: 'MCP server subpage keeps exactly one Settings sidebar rail',
        );
        await tester.tap(
          find.descendant(
            of: find.byType(SettingsSubpageHeader),
            matching: find.byType(EngravedButton),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SettingsSubpageHeader), findsNothing);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'AppearancePreviewCard fills desktop width with zero nested bordered rounded boxes',
    (tester) async {
      await withShell(tester, (s) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await openSettingsTab(tester, s.controller, SettingsTab.appearance);
        final preview = find.byType(AppearancePreviewCard);
        expect(preview, findsOneWidget);
        expect(tester.getRect(preview).width, greaterThanOrEqualTo(1000.0));

        final borderedBoxes = tester
            .widgetList<DecoratedBox>(
              find.descendant(of: preview, matching: find.byType(DecoratedBox)),
            )
            .where((d) {
              final dec = d.decoration;
              return dec is BoxDecoration && dec.border != null;
            })
            .toList();
        expect(borderedBoxes, hasLength(1));
        expect(
          borderedBoxes.single.key,
          const Key('appearance_preview_surface'),
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 23 Settings layout stays overflow-free at 320 dp phone, 200% scale, RTL, vi, and High Contrast',
    (tester) async {
      await withShell(
        tester,
        (s) async {
          tester.view.physicalSize = const Size(320, 700);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          for (final tab in const <SettingsTab>[
            SettingsTab.general,
            SettingsTab.appearance,
            SettingsTab.defaultModels,
            SettingsTab.trust,
            SettingsTab.agent,
            SettingsTab.data,
          ]) {
            await openSettingsTab(tester, s.controller, tab);
            expect(tester.takeException(), isNull, reason: '320dp 200% $tab');
          }
        },
        layout: ShellLayout.phone,
        scale: 2.0,
      );

      for (final locale in const <String>['ar', 'vi']) {
        await withShell(tester, (s) async {
          await openSettingsTab(tester, s.controller, SettingsTab.general);
          await openSettingsTab(tester, s.controller, SettingsTab.appearance);
          await openSettingsTab(tester, s.controller, SettingsTab.agent);
          expect(tester.takeException(), isNull, reason: 'locale $locale');
        }, locale: locale);
      }

      for (final preset in BistreThemePreset.presets) {
        final theme = BistreThemeData.resolve(
          isDark: preset.id == 'night' || preset.id == 'pure_black',
          themeId: preset.id,
          highContrast: true,
        );
        await pumpFresh(
          tester,
          const BistreSettingsSection(children: [AppearancePreviewCard()]),
          theme: theme,
          size: const Size(1280, 320),
        );
        expect(tester.takeException(), isNull, reason: 'preset ${preset.id}');
      }
    },
  );
}
