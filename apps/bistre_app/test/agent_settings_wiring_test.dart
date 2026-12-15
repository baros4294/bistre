import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/shell_harness.dart';

void main() {
  testWidgets(
    'agent settings exposes web_search permission, MCP server toggle, and Refresh tools label',
    (tester) async {
      final shell = await ShellHarness.pump(tester);
      final ctrl = shell.controller;

      await ctrl.addMcpServer(
        const EngineMcpServerConfig(
          id: 'mcp_stdio_1',
          name: 'Local Files',
          transport: 'stdio',
          command: 'npx -y @modelcontextprotocol/server-filesystem',
        ),
      );
      ctrl.openSettings(SettingsTab.agent);
      await tester.pumpAndSettle();

      // 1. Both stdio and http MCP servers expose Refresh tools (not Load models).
      final discover = find.text(shell.t(L10nKey.settingsAgentMcpDiscover));
      await scrollSettingsTo(tester, discover);
      expect(discover, findsOneWidget);
      expect(
        find.text(shell.t(L10nKey.providerActionLoadModels)),
        findsNothing,
      );

      // 2. Per-MCP-server enable switch toggles enabled in kv_meta.
      final mcpSwitch = find.byKey(
        const ValueKey<String>('mcp_enabled_mcp_stdio_1'),
      );
      await scrollSettingsTo(tester, mcpSwitch);
      expect(mcpSwitch, findsOneWidget);
      await tester.tap(mcpSwitch);
      await tester.pumpAndSettle();

      expect(ctrl.mcpServers.single.enabled, isFalse);
      final stored = await shell.gateway.getKvMeta('agent.mcp_servers');
      final decoded = jsonDecode(stored!) as List<dynamic>;
      expect((decoded.single as Map<String, dynamic>)['enabled'], isFalse);

      // 3. Per-tool permissions list includes web_search and persists its state.
      final webSearchPermRow = find.byKey(
        const ValueKey<String>('tool_perm_row_web_search'),
      );
      await scrollSettingsTo(tester, webSearchPermRow);
      expect(webSearchPermRow, findsOneWidget);
      await tester.ensureVisible(webSearchPermRow);
      await tester.pumpAndSettle();
      final offChip = find.descendant(
        of: webSearchPermRow,
        matching: find.text(shell.t(L10nKey.settingsAgentPermOff)),
      );
      await tester.tap(offChip);
      await tester.pumpAndSettle();

      expect(ctrl.toolPermissions['web_search'], 'off');

      // 4. Keyless Web Search selector switches between Free (`auto`) and SearXNG (`searxng:<url>`).
      final webSearchDropdown = find.byKey(
        const ValueKey<String>('web_search_provider_dropdown'),
      );
      expect(webSearchDropdown, findsOneWidget);
      await tester.ensureVisible(webSearchDropdown);
      await tester.pumpAndSettle();
      await tester.tap(webSearchDropdown);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
          matching: find.text(shell.t(L10nKey.settingsAgentWebFree)),
        ),
      );
      await tester.pumpAndSettle();
      expect(ctrl.webSearchEndpoint, 'auto');

      await tester.tap(webSearchDropdown);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey<String>('bistre_dropdown_menu')),
          matching: find.text(shell.t(L10nKey.settingsAgentWebSearxng)),
        ),
      );
      await tester.pumpAndSettle();
      final webCard = find.byType(WebSearchSettingsCard);
      await tester.enterText(
        find.descendant(of: webCard, matching: find.byType(EditableText)).first,
        'http://127.0.0.1:8080',
      );
      await tester.tap(
        find
            .descendant(
              of: webCard,
              matching: find.text(shell.t(L10nKey.threadSave)),
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(ctrl.webSearchEndpoint, 'searxng:http://127.0.0.1:8080');

      await tester.pump(const Duration(seconds: 9));
    },
  );

  testWidgets(
    'Android Phone use and Termux setup modals render cleanly on phone 200% text and Arabic RTL',
    (tester) async {
      for (final cfg in <(String, double)>[('en', 2.0), ('ar', 1.0)]) {
        final shell = await ShellHarness.pump(
          tester,
          layout: ShellLayout.phone,
          locale: cfg.$1,
          textScale: cfg.$2,
        );
        final ctx = tester.element(find.byType(Navigator).first);
        final phoneFuture = showAndroidPhoneUseSetupModal(
          ctx,
          controller: shell.controller,
        );
        await tester.pumpAndSettle();
        expect(
          find.text(shell.t(L10nKey.settingsAgentPhoneUseModalTitle)),
          findsOneWidget,
        );
        expect(
          find.text(shell.t(L10nKey.settingsAgentPhoneUseOpenSettings)),
          findsOneWidget,
        );
        Navigator.of(ctx).pop();
        await phoneFuture;
        await tester.pumpAndSettle();

        final termuxFuture = showAndroidTermuxSetupModal(
          ctx,
          controller: shell.controller,
          showReinstallHint: true,
        );
        await tester.pumpAndSettle();
        expect(
          find.text(shell.t(L10nKey.settingsAgentTermuxModalTitle)),
          findsOneWidget,
        );
        expect(
          find.text(shell.t(L10nKey.settingsAgentTermuxCopyCmd)),
          findsOneWidget,
        );
        Navigator.of(ctx).pop();
        await termuxFuture;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    },
  );
}
