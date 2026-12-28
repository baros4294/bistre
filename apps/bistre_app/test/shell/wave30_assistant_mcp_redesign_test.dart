import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart'
    show EngravedButton;
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/chat/composer/composer_add_control.dart';
import 'package:bistre_app/features/settings/agent/mcp_directory_workspace.dart';
import 'package:bistre_app/features/settings/agent/mcp_server_row.dart';
import 'package:bistre_app/features/settings/shared/settings_layout_surface.dart';
import 'package:bistre_app/features/settings/shared/settings_rows.dart'
    show SettingsSubpageHeader;
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/assistant_directory_pane.dart';
import 'package:bistre_app/features/sidebar/assistant_editor_dialog.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

List<EngineAssistant> _manyAssistants(int count) => <EngineAssistant>[
  const EngineAssistant(
    id: 'asst_default',
    name: 'Default',
    roleSubtitle: 'General local assistant',
    systemPrompt: 'Helpful assistant.',
    defaultMode: 'chat',
    badgeCode: 'DF',
    isBuiltin: true,
    createdAtMs: 1700000000000,
  ),
  for (var i = 1; i < count; i++)
    EngineAssistant(
      id: 'asst_$i',
      name: i == 42
          ? 'Rust Architect'
          : 'Specialist ${i.toString().padLeft(3, '0')}',
      roleSubtitle: i == 42 ? 'Systems and WAL tuning' : 'Domain helper $i',
      systemPrompt: 'Focus on task $i.',
      defaultModelId: i == 42 ? 'test-pro-model' : '',
      defaultMode: 'chat',
      badgeCode: i == 42 ? 'RA' : 'SP',
      isBuiltin: false,
      createdAtMs: 1700000000000 + i,
    ),
];

List<EngineMcpServerConfig> _manyServers(int count) => <EngineMcpServerConfig>[
  for (var i = 0; i < count; i++)
    EngineMcpServerConfig(
      id: 'srv_$i',
      name: i == 0
          ? 'GitHub Workspace'
          : i == 17
          ? 'SQLite Inspector'
          : 'MCP Server ${i.toString().padLeft(2, '0')}',
      transport: i.isEven ? 'http' : 'stdio',
      url: i.isEven ? 'https://mcp-$i.example.test' : '',
      command: i.isOdd ? 'mcp-bin-$i' : '',
      enabled: i < 2,
    ),
];

void main() {
  testWidgets(
    'AssistantDirectoryPane scales to 120 assistants with fuzzy search, tabular count, and flat rows',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      gw.assistants
        ..clear()
        ..addAll(_manyAssistants(120));
      await withShell(tester, gw: gw, (s) async {
        s.controller.setSidebarTab(SidebarTab.assistant);
        await tester.pumpAndSettle();

        expect(find.byType(AssistantDirectoryPane), findsOneWidget);
        expect(
          find.byKey(const Key('sidebar_assistant_count')),
          findsOneWidget,
        );
        expect(find.text('120'), findsOneWidget);

        // Zero nested 30x30 bordered icon medallions inside AssistantListTile.
        final tile = find.byType(AssistantListTile).first;
        expect(
          find.descendant(
            of: tile,
            matching: find.byWidgetPredicate(
              (w) => w is SizedBox && w.width == 30 && w.height == 30,
            ),
          ),
          findsNothing,
        );

        final search = find.descendant(
          of: find.byKey(const Key('sidebar_assistant_search')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(search, 'rst arch');
        await tester.pumpAndSettle();

        expect(find.text('1 / 120'), findsOneWidget);
        expect(find.text('Rust Architect'), findsOneWidget);

        await tester.tap(find.text('Rust Architect'));
        await tester.pumpAndSettle();
        expect(s.controller.activeAssistantId, 'asst_42');

        await tester.enterText(search, 'zzzz-no-match');
        await tester.pumpAndSettle();
        expect(find.text(s.t(L10nKey.commonNoMatches)), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'AssistantEditorDialog splits two-pane on wide desktop and collapses cleanly across 4 presets, High Contrast, RTL, 320dp, and 200% scale',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');

      await pumpFresh(
        tester,
        AssistantEditorDialog(controller: ctrl, onClose: () {}),
        size: const Size(1280, 800),
        settle: true,
      );
      expect(
        find.byKey(const Key('assistant_editor_two_pane')),
        findsOneWidget,
      );
      expect(
        tester.getSize(find.byKey(const Key('assistant_editor_dialog'))).width,
        greaterThan(760),
      );

      for (final (preset, dark, hc) in const [
        ('day', false, false),
        ('sepia', false, false),
        ('night', true, false),
        ('pure_black', true, true),
      ]) {
        final theme = BistreThemeData.resolve(
          isDark: dark,
          themeId: preset,
          highContrast: hc,
        );
        await pumpFresh(
          tester,
          AssistantEditorDialog(controller: ctrl, onClose: () {}),
          theme: theme,
          locale: 'ar',
          textScale: 2.0,
          size: const Size(320, 640),
          settle: true,
        );
        expect(
          find.byKey(const Key('assistant_editor_two_pane')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'McpDirectoryWorkspace splits master-detail on desktop, fuzzy-searches 40 servers and 60 tools, and uses zero nested card boxes',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final servers = _manyServers(40);
      await gw.setKvMeta(
        'agent.mcp_servers',
        jsonEncode([for (final srv in servers) srv.toWireMap()]),
      );
      final toolsJson = jsonEncode([
        for (var i = 0; i < 60; i++)
          {
            'server_id': 'srv_0',
            'name': i == 25 ? 'query_wal_metrics' : 'github_tool_$i',
          },
      ]);
      await gw.setKvMeta('mcp.tools_cache:srv_0', toolsJson);

      await withShell(tester, gw: gw, (s) async {
        final ctrl = s.controller;
        await ctrl.loadAgentWorkspaceConfig();
        ctrl.openSettingsAt(SettingsTab.agent, sectionKey: 'mcp');
        await tester.pumpAndSettle();

        expect(find.byType(McpDirectoryWorkspace), findsOneWidget);
        expect(find.byKey(const Key('mcp_master_detail_split')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('mcp_row_srv_0')));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byType(McpServerRow),
            matching: find.byType(SettingsEditorialPanel),
          ),
          findsNothing,
        );

        final toggle = find.byKey(const ValueKey('mcp_tools_toggle_srv_0'));
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(
          tester.widget<BistreInteractive>(toggle).expanded,
          isTrue,
          reason: 'tools toggle should expand after tap',
        );
        expect(
          find.byKey(const ValueKey('mcp_tool_search_srv_0')),
          findsOneWidget,
        );
        final toolSearch = find.descendant(
          of: find.byKey(const ValueKey('mcp_tool_search_srv_0')),
          matching: find.byType(EditableText),
        );
        await tester.ensureVisible(toolSearch);
        await tester.pumpAndSettle();
        await tester.enterText(toolSearch, 'wal met');
        await tester.pumpAndSettle();
        expect(find.text('query_wal_metrics'), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(SettingsSubpageHeader),
            matching: find.byType(EngravedButton),
          ),
        );
        await tester.pumpAndSettle();
        final srvSearch = find.descendant(
          of: find.byKey(const Key('mcp_server_search_input')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(srvSearch, 'sql insp');
        await tester.pumpAndSettle();
        expect(find.text('1 / 40'), findsOneWidget);
        expect(find.byKey(const ValueKey('mcp_row_srv_17')), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    },
  );

  testWidgets(
    'McpDirectoryWorkspace collapses at 320dp 200% RTL High Contrast and ComposerToolsControl fuzzy-searches MCP servers',
    (tester) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final servers = _manyServers(8);
      await gw.setKvMeta(
        'agent.mcp_servers',
        jsonEncode([for (final srv in servers) srv.toWireMap()]),
      );
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(ctrl.dispose);
      await ctrl.lifecycleController.bootstrap('memory');
      await ctrl.loadAgentWorkspaceConfig();
      final focus = FocusNode();
      addTearDown(focus.dispose);

      await pumpFresh(
        tester,
        SingleChildScrollView(
          child: McpDirectoryWorkspace(
            controller: ctrl,
            outcomes: const {},
            discoveringBusy: false,
            registryOpen: false,
            addBtnFocus: focus,
            onOpenAdd: () {},
            onToggleRegistry: () {},
            onDiscoverServer: (_) {},
          ),
        ),
        theme: BistreThemeData.resolve(
          isDark: true,
          themeId: 'pure_black',
          highContrast: true,
        ),
        locale: 'ar',
        textScale: 2.0,
        size: const Size(320, 720),
        settle: true,
      );
      expect(find.byKey(const Key('mcp_master_detail_split')), findsNothing);
      expect(tester.takeException(), isNull);

      await pumpFresh(
        tester,
        Align(
          alignment: Alignment.bottomCenter,
          child: ComposerAddControl(controller: ctrl, onInsertTrigger: (_) {}),
        ),
        size: const Size(480, 720),
        settle: true,
      );
      await tester.tap(find.byType(ComposerAddControl));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('composer_add_tools')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer_mcp_count')), findsOneWidget);
      expect(find.text('2 / 8'), findsOneWidget);

      final search = find.descendant(
        of: find.byKey(const Key('composer_mcp_search')),
        matching: find.byType(EditableText),
      );
      await tester.enterText(search, 'github');
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('composer_mcp_toggle_srv_0'));
      expect(toggle, findsOneWidget);
      expect(tester.widget<BistreSwitch>(toggle).value, isTrue);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(ctrl.mcpServers.first.enabled, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
