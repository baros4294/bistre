import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_settings_section.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/motion/sliding_rubric_rail.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/mcp_directory_workspace.dart';
import 'package:bistre_app/features/settings/agent/mcp_env_editor.dart';
import 'package:bistre_app/features/settings/agent/mcp_server_row.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart'
    show ProviderListRow;
import 'package:bistre_app/features/settings/shared/settings_layout_surface.dart';
import 'package:bistre_app/features/settings/shared/settings_ledger_widgets.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart'
    show SettingsSubpageHeader;
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart' show openSettingsTab;
import '../support/shell_harness.dart' show ShellLayout;
import '../support/test_helpers.dart';

void main() {
  testWidgets(
    'Wave 67: Providers ledger flattens empty state and uses searchable dropdowns',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        await openSettingsTab(tester, ctrl, SettingsTab.defaultModels);

        final histDropdown = tester.widget<BistreDropdown<int>>(
          find.byKey(const ValueKey('history_limit_dropdown')),
        );
        expect(histDropdown.searchable, isTrue);

        // Open provider list, drill into OpenAI subpage, and verify advanced endpoint readout.
        await openSettingsTab(tester, ctrl, SettingsTab.providers);
        expect(find.byType(ProviderListRow), findsWidgets);
        await tester.tap(find.byType(ProviderListRow).first);
        await tester.pumpAndSettle();
        expect(find.byType(SettingsSubpageHeader), findsOneWidget);
        expect(find.byType(ProviderListRow), findsNothing);
        final advBtn = find.text(s.t(L10nKey.settingsProviderAdvancedTitle));
        await tester.ensureVisible(advBtn);
        await tester.tap(advBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('provider_endpoint_url_pill')),
          findsOneWidget,
        );
        expect(find.byType(BistreSettingsSection), findsWidgets);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 67: MCP directory scales to 25+ servers, uses searchable auth dropdown, and disclosure env',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        ctrl.catalog.mcpServers = [
          for (var i = 0; i < 26; i++)
            EngineMcpServerConfig(
              id: 'srv_$i',
              name: i == 19 ? 'Café Research Hub' : 'MCP Server $i',
              transport: i.isEven ? 'http' : 'stdio',
              url: i.isEven ? 'https://mcp-$i.example.com/sse' : '',
              command: i.isOdd ? 'npx' : '',
              args: i.isOdd ? <String>['-y', 'server-$i'] : const <String>[],
            ),
        ];
        ctrl.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
        await tester.pumpAndSettle();

        expect(find.byType(McpDirectoryWorkspace), findsOneWidget);
        expect(find.byKey(const Key('mcp_master_detail_split')), findsNothing);
        expect(find.byType(McpTokenRow), findsNothing);

        // Drill into HTTP server subpage and verify searchable auth dropdown with zero InkChip.
        await tester.tap(
          find.byKey(const ValueKey<String>('mcp_list_row_srv_0')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('mcp_server_subpage_header_srv_0')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(McpTokenRow),
            matching: find.byType(InkChip),
          ),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('mcp_auth_mode_srv_0')),
          findsOneWidget,
        );
        await tester.tap(find.text(s.t(L10nKey.settingsBack)));
        await tester.pumpAndSettle();

        // Diacritic-tolerant fuzzy search across 26 servers.
        await tester.enterText(
          find.byKey(const Key('mcp_server_search_input')),
          'cafe hub',
        );
        await tester.pumpAndSettle();
        expect(find.text('Café Research Hub'), findsWidgets);

        // Search stdio server and drill into detail to verify McpEnvEditor chevron + DisclosureReveal.
        await tester.enterText(
          find.byKey(const Key('mcp_server_search_input')),
          'MCP Server 1',
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey<String>('mcp_list_row_srv_1')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(McpEnvEditor), findsWidgets);
        expect(
          find.descendant(
            of: find.byType(McpEnvEditor),
            matching: find.byType(VSyncDisclosureChevron),
          ),
          findsWidgets,
        );
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 67: McpServerRow renders LTR-pinned 24h timestamp when checkedAtMs is present',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        const srv = EngineMcpServerConfig(
          id: 'clock_srv',
          name: 'Clock MCP',
          transport: 'http',
          url: 'https://clock.example.com',
        );
        final ts = DateTime(2026, 6, 15, 14, 35).millisecondsSinceEpoch;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(alwaysUse24HourFormat: true),
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: BistreLocalizations(
                controller: s.l10n,
                child: BistreTheme(
                  data: BistreThemeData.resolve(isDark: false),
                  child: SingleChildScrollView(
                    child: McpServerRow(
                      controller: ctrl,
                      server: srv,
                      report: null,
                      checkedAtMs: ts,
                      onDiscover: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final clockFinder = find.byKey(
          const ValueKey<String>('mcp_checked_at_clock_srv'),
        );
        expect(clockFinder, findsOneWidget);
        expect(find.text('14:35'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 67: Agent workspace flattens WebSearch, adds fuzzy folder & skill filters with VSyncDisclosureChevron',
    (tester) async {
      await withShell(tester, (s) async {
        final ctrl = s.controller;
        ctrl.threadStore.workspaceFolders = [
          for (var i = 0; i < 6; i++) '/workspaces/project_$i',
        ];
        ctrl.openSettingsAt(SettingsTab.agent, sectionKey: 'workspace');
        await tester.pumpAndSettle();

        // WebSearchSettingsCard uses flat BistreSettingsSection, not nested SettingsEditorialPanel.
        expect(
          find.descendant(
            of: find.byType(WebSearchSettingsCard),
            matching: find.byType(SettingsEditorialPanel),
          ),
          findsNothing,
        );
        expect(find.byType(SettingsRubricRow), findsWidgets);
        final folderSearchFinder = find.byKey(
          const Key('workspace_folder_search_input'),
        );
        expect(folderSearchFinder, findsOneWidget);
        expect(
          tester.widget<QuillInput>(folderSearchFinder).placeholder,
          'Filter folders...',
        );
        await tester.enterText(folderSearchFinder, 'project_4');
        await tester.pumpAndSettle();
        expect(find.text('/workspaces/project_4'), findsOneWidget);

        // Skills section with > 3 skills shows fuzzy search + VSyncDisclosureChevron.
        ctrl.openSettingsAt(SettingsTab.agent, sectionKey: 'skills');
        await tester.pumpAndSettle();
        ctrl.catalog.discoveredSkills = [
          for (var i = 0; i < 5; i++)
            EngineSkillIndex(
              name: 'Skill $i',
              description: 'Workflow helper $i',
              path: '/skills/skill_$i/SKILL.md',
            ),
        ];
        ctrl.notify(StoreMask.catalog);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('workspace_skills_search_input')),
          findsOneWidget,
        );
        expect(find.byType(VSyncDisclosureChevron), findsWidgets);
        expect(find.byType(DisclosureReveal), findsWidgets);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'Wave 67: WCAG 2.2 AA contrast across all 4 presets + High Contrast, Arabic RTL, Vietnamese, 320 dp, 200% scale, reduced motion',
    (tester) async {
      for (final (id, isDark) in const [
        ('day', false),
        ('sepia', false),
        ('night', true),
        ('oled', true),
      ]) {
        for (final hc in const [false, true]) {
          final theme = BistreThemeData.resolve(
            isDark: isDark,
            themeId: id,
            highContrast: hc,
          );
          final primaryRatio = BistreContrast.contrastRatio(
            theme.inkPrimary.toARGB32(),
            theme.bgCanvas.toARGB32(),
          );
          final secondaryRatio = BistreContrast.contrastRatio(
            theme.inkSecondary.toARGB32(),
            theme.bgCanvas.toARGB32(),
          );
          expect(primaryRatio, greaterThanOrEqualTo(hc ? 7.0 : 4.5));
          expect(secondaryRatio, greaterThanOrEqualTo(4.5));
        }
      }

      await withShell(tester, layout: ShellLayout.phone, (s) async {
        tester.view.physicalSize = const Size(960, 2340);
        tester.view.devicePixelRatio = 3.0; // 320 dp narrow phone
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(
          tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );

        final ctrl = s.controller;
        await ctrl.applySettingMutation(
          const EngineSettingMutation.boolValue('high_contrast', true),
          quiet: true,
        );
        for (final locale in const ['ar', 'vi']) {
          s.l10n.setLocale(locale);
          ctrl.openSettingsAt(SettingsTab.agent, sectionKey: 'workspace');
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);

          ctrl.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
        }
      });
    },
  );
}
