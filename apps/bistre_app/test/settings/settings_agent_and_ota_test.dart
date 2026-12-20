import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/agent/schedule_words.dart';
import 'package:bistre_app/features/settings/agent/web_search_settings_card.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/shell/android_setup_modals.dart';
import 'package:bistre_app/features/settings/shell/settings_helpers.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _k(String key) => find.byKey(ValueKey<String>(key));
Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);

void main() {
  test('schedules read as words and engine metrics pluralize singulars', () {
    final l = loadShellCatalogs();
    String w(String s) => scheduleInWords(l, s);
    for (final (g, want) in [
      (w('every 30m'), l.t(L10nKey.automationsEveryMinutes, {'count': 30})),
      (w('0 9 * * *'), l.t(L10nKey.automationsDailyAt, {'time': '09:00'})),
      (w('*/15 * * * *'), l.t(L10nKey.automationsEveryMinutes, {'count': 15})),
      (w('0 9 * * 1'), '0 9 * * 1'),
      (scheduleStatusInWords(l, 'idle'), null),
      (
        scheduleStatusInWords(l, 'diag.provider.auth_failed'),
        l.t(L10nKey.automationsLastFailed),
      ),
    ]) {
      expect(g, want);
    }
    final m = l.t(L10nKey.settingsEngineMetrics, {
      'version': '2.5.0',
      'schema': 15,
      'threads': 1,
      'nodes': 1,
      'runs': 0,
    });
    expect(
      m,
      allOf(
        contains('1 chat'),
        isNot(contains('1 chats')),
        contains('1 message'),
        isNot(contains('1 messages')),
      ),
    );
  });

  testWidgets('Agent tools, MCP switch, and web search on desktop', (t) async {
    await withShell(t, (s) async {
      final c = s.controller;
      Finder f(L10nKey k) => find.text(s.t(k));
      await c.addMcpServer(kStdioLocalFilesMcp);
      await openSettingsTab(t, c, SettingsTab.agent);
      expect(
        find.text(s.t(L10nKey.settingsAgentToolReadFile), skipOffstage: false),
        findsOneWidget,
      );
      expect(find.text('read_file', skipOffstage: false), findsNothing);
      final rRow = _k('tool_perm_row_read_file');
      await t.ensureVisible(rRow);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      expect(
        _in(rRow, find.byType(BistreSegmentedControl<String>)),
        findsOneWidget,
      );
      expect(isControlStacked(t, rRow), isFalse);
      await scrollSettingsTo(t, f(L10nKey.settingsAgentMcpDiscover));
      expect(f(L10nKey.settingsAgentMcpDiscover), findsOneWidget);
      expect(f(L10nKey.providerActionLoadModels), findsNothing);
      await tapScrolled(t, _k('mcp_enabled_mcp_stdio_1'));
      expect(c.mcpServers.single.enabled, isFalse);
      final raw = (await s.gateway.getKvMeta('agent.mcp_servers'))!;
      expect(
        ((jsonDecode(raw) as List<dynamic>).single as Map)['enabled'],
        isFalse,
      );

      final wRow = _k('tool_perm_row_web_search');
      await scrollSettingsTo(t, wRow);
      await tapSettled(t, _in(wRow, f(L10nKey.settingsAgentPermOff)));
      expect(c.toolPermissions['web_search'], 'off');
      final wDd = _k('web_search_provider_dropdown');
      await pickDropdownOption(t, wDd, s.t(L10nKey.settingsAgentWebFree));
      expect(c.webSearchEndpoint, 'auto');
      await pickDropdownOption(t, wDd, s.t(L10nKey.settingsAgentWebSearxng));
      final card = find.byType(WebSearchSettingsCard);
      await t.enterText(
        _in(card, find.byType(EditableText)).first,
        'http://127.0.0.1:8080',
      );
      await tapSettled(t, _in(card, f(L10nKey.threadSave)).first);
      expect(c.webSearchEndpoint, 'searxng:http://127.0.0.1:8080');
    });
  });

  testWidgets('Agent tools on phone and Android setup modals', (t) async {
    await withShell(t, layout: ShellLayout.phone, (s) async {
      await openSettingsTab(t, s.controller, SettingsTab.agent);
      final pRow = _k('tool_perm_row_web_search');
      await t.ensureVisible(pRow);
      await t.pumpAndSettle(const Duration(milliseconds: 250));
      final dd = _k('tool_perm_dropdown_read_file');
      expect(_in(find.byType(AgentToolsSettingsView), dd), findsOneWidget);
      expect(isControlStacked(t, pRow), isFalse);
      await pickDropdownOption(
        t,
        _k('tool_perm_dropdown_web_search'),
        s.t(L10nKey.settingsAgentPermOff),
      );
      expect(s.controller.toolPermissions['web_search'], 'off');
      await scrollSettingsTo(t, _k('agent_unattended_policy_dropdown'));
      expect(_k('agent_unattended_policy_dropdown'), findsOneWidget);
      final ph = _k('agent_phone_use_row');
      await scrollSettingsTo(t, ph);
      expect(isControlStacked(t, ph), isFalse);
      expect(
        t.getRect(_in(ph, find.byType(BistreSwitch))).right,
        greaterThan(t.getRect(ph).left + t.getRect(ph).width * 0.7),
      );
      for (final (lc, sc) in const [('en', 2.0), ('ar', 1.0)]) {
        t.platformDispatcher.textScaleFactorTestValue = sc;
        s.l10n.setLocale(lc);
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        Finder f(L10nKey k) => find.text(s.t(k));
        await withNavigatorModal(
          t,
          (ctx) => showAndroidPhoneUseSetupModal(ctx, controller: s.controller),
          () {
            expect(f(L10nKey.settingsAgentPhoneUseModalTitle), findsOneWidget);
            expect(
              f(L10nKey.settingsAgentPhoneUseOpenSettings),
              findsOneWidget,
            );
          },
        );
        await withNavigatorModal(
          t,
          (ctx) => showAndroidTermuxSetupModal(
            ctx,
            controller: s.controller,
            showReinstallHint: true,
          ),
          () {
            expect(f(L10nKey.settingsAgentTermuxModalTitle), findsOneWidget);
            expect(f(L10nKey.settingsAgentTermuxCopyCmd), findsOneWidget);
          },
        );
        expect(t.takeException(), isNull);
      }
    });
  });

  testWidgets(
    'workspace hooks approve cleanly and MCP Registry reports errors',
    (t) async {
      for (final layout in ShellLayout.values) {
        final gw = wireWorkspaceHooksGateway();
        await withShell(t, layout: layout, gw: gw, (s) async {
          Finder f(L10nKey k) => find.text(s.t(k));
          await s.controller.setWorkspaceRootPath('C:/work/repo');
          await openSettingsTab(t, s.controller, SettingsTab.agent);
          await scrollSettingsTo(t, find.text('cargo fmt --check'));
          expect(find.text('cargo fmt --check'), findsOneWidget);
          expect(f(L10nKey.settingsAgentHooksPending), findsOneWidget);
          await tapScrolled(t, f(L10nKey.settingsAgentHooksAllow));
          final call = gw.callsTo('approveWorkspaceHooks').single;
          expect((call.arg(0), call.arg(1)), ('C:/work/repo', 'abc123'));
          final ok = f(L10nKey.settingsAgentHooksAllowed);
          await scrollSettingsTo(t, ok);
          expect(ok, findsOneWidget);
        });
      }

      await withShell(t, gw: wireMcpRegistryErrorGateway(), (s) async {
        await openSettingsTab(t, s.controller, SettingsTab.agent);
        await tapScrolled(
          t,
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpRegistryOpen),
          ),
        );
        expect(
          find.text(s.t(L10nKey.settingsAgentMcpRegistryFailed)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'MCP Registry browser and auto-shorten work across desktop, phone, and RTL',
    (t) async {
      final gw = wireMcpRegistryGateway(makeMcpEntry);
      await withShell(t, layout: ShellLayout.phone, gw: gw, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        for (final (lo, sc, lc) in const [
          (ShellLayout.phone, 2.0, 'en'),
          (ShellLayout.phone, 1.0, 'ar'),
          (ShellLayout.desktop, 1.0, 'en'),
        ]) {
          c.closeSettings();
          t.view.physicalSize = lo.size;
          t.platformDispatcher.textScaleFactorTestValue = sc;
          s.l10n.setLocale(lc);
          for (final srv in List<EngineMcpServerConfig>.of(c.mcpServers)) {
            await c.removeMcpServer(srv.id);
          }
          c.dismissToast();
          await c.updateSettings(
            c.settings.copyWith(locale: lc, autoCompactAtPercent: 85),
            quiet: true,
          );
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          await openSettingsTab(t, c, SettingsTab.agent);
          final open = find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpRegistryOpen),
          );
          await scrollSettingsTo(t, open);
          expect(find.byType(McpRegistryBrowser), findsNothing);
          await tapScrolled(t, open);
          final br = find.byType(McpRegistryBrowser);
          expect(_in(br, find.text('notes')), findsOneWidget);
          await t.enterText(_in(br, find.byType(EditableText)), 'x');
          await tapSettled(t, f(L10nKey.settingsAgentMcpRegistryFind));
          expect(find.text('notes'), findsNothing);
          expect(find.text('notesx'), findsOneWidget);
          final more = f(L10nKey.settingsAgentMcpRegistryMore);
          await tapScrolled(t, more);
          expect(find.text('files'), findsOneWidget);
          expect(more, findsNothing);
          final add = f(L10nKey.settingsAgentMcpRegistryAdd);
          expect(add, findsNWidgets(2));
          await tapScrolled(t, add.first);
          expect(c.mcpServers.map((x) => (x.name, x.enabled)), [
            ('notesx', false),
          ]);
          expect(f(L10nKey.settingsAgentMcpRegistryAdded), findsOneWidget);
          expect(add, findsOneWidget);

          await openSettingsTab(t, c, SettingsTab.providers, reopen: true);
          final row = find.byType(AutoCompactRow);
          await scrollSettingsTo(t, row);
          expect(c.settings.autoCompactAtPercent, 85);
          final box = _in(row, find.byType(EditableText));
          for (final (typed, saved) in kAutoCompactCases) {
            await submitTextField(t, box, typed);
            expect(
              (
                c.settings.autoCompactAtPercent,
                t.widget<EditableText>(box).controller.text,
              ),
              (saved, '$saved'),
            );
          }
          final sl = _in(row, find.byType(BistreSlider));
          expect(t.widget<BistreSlider>(sl).value, 95);
          expect(
            Directionality.of(t.element(sl)),
            lc == 'ar' ? TextDirection.rtl : TextDirection.ltr,
          );
          final w = t.getSize(sl).width;
          await t.drag(sl, Offset(lc == 'ar' ? w : -w, 0));
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          expect(
            (
              c.settings.autoCompactAtPercent,
              t.widget<EditableText>(box).controller.text,
            ),
            (kAutoCompactMinPercent, '$kAutoCompactMinPercent'),
          );
          final tr = t.getRect(sl);
          final tx = sliderThumbCenterX(t, sl);
          expect(
            lc == 'ar'
                ? tx > tr.right - 16 && tx <= tr.right
                : tx < tr.left + 16 && tx >= tr.left,
            isTrue,
          );
          expect(find.byType(QuillInput), findsWidgets);
          expect(t.takeException(), isNull);
        }
      });
    },
  );

  testWidgets(
    'Entity-specific delete and pin actions expose descriptive semantic labels',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineMemoryEntry>>(
          'listMemoryEntries',
          (_) => const <EngineMemoryEntry>[
            EngineMemoryEntry(
              id: 'm1',
              scope: 'global',
              scopeId: '',
              key: 'k1',
              content: 'Unpinned note',
            ),
            EngineMemoryEntry(
              id: 'm2',
              scope: 'global',
              scopeId: '',
              key: 'k2',
              content: 'Pinned note',
              pinned: true,
            ),
          ],
        )
        ..on<List<EngineCronJob>>(
          'listCronJobs',
          (_) => const <EngineCronJob>[
            EngineCronJob(
              id: 'c1',
              name: 'Morning brief',
              scheduleExpr: '0 9 * * *',
              prompt: 'Summarize inbox',
            ),
          ],
        )
        ..on<List<EngineStorageFileEntry>>(
          'listStorageFiles',
          (_) => const <EngineStorageFileEntry>[
            EngineStorageFileEntry(
              relPath: 'attachments/sample.txt',
              category: 'attachment',
              sizeBytes: 512,
              modifiedMs: 1000,
              deletable: true,
            ),
          ],
        );
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await c.fetchModelsForProvider('openai');
        await c.addWorkspaceFolder('/work/notes');
        await c.addMcpServer(
          const EngineMcpServerConfig(
            id: 'mcp_docs',
            name: 'Docs',
            transport: 'http',
            url: 'https://docs.example/mcp',
          ),
        );
        await openSettingsTab(t, c, SettingsTab.providers);
        for (final k in const [
          L10nKey.providerKeyRemove,
          L10nKey.settingsProviderRemoveModel,
        ]) {
          final btn = iconButtonByLabel(s.t(k));
          await scrollSettingsTo(t, btn.first);
          expect(btn, findsWidgets);
        }

        await openSettingsTab(t, c, SettingsTab.agent);
        for (final k in const [
          L10nKey.settingsAgentRemoveFolder,
          L10nKey.settingsAgentMcpRemove,
          L10nKey.memoryPin,
          L10nKey.memoryUnpin,
          L10nKey.memoryDelete,
          L10nKey.automationsDelete,
        ]) {
          final btn = iconButtonByLabel(s.t(k));
          await scrollSettingsTo(t, btn.first);
          expect(btn, findsWidgets);
        }

        await openSettingsTab(t, c, SettingsTab.updates);
        final delFile = iconButtonByLabel(
          s.t(L10nKey.settingsStorageDeleteFile),
        );
        await scrollSettingsTo(t, delFile);
        expect(delFile, findsOneWidget);
      });
    },
  );

  testWidgets(
    'Settings editors show unsaved bar, discard restores values, and tab switch flushes',
    (t) async {
      Finder inputByPlaceholder(String ph) => _in(
        find.byWidgetPredicate((w) => w is QuillInput && w.placeholder == ph),
        find.byType(EditableText),
      );
      late final RecordingStubGateway gw;
      gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<EngineAssistant>('updateAssistant', (c) {
          final updated = EngineAssistant(
            id: c.named['assistantId']! as String,
            name: c.named['name']! as String,
            roleSubtitle: c.named['roleSubtitle'] as String? ?? '',
            systemPrompt: c.named['systemPrompt'] as String? ?? '',
            defaultMode: 'chat',
            badgeCode: 'DF',
            isBuiltin: true,
            createdAtMs: 1,
          );
          gw.assistants[0] = updated;
          return updated;
        });
      await withShell(t, gw: gw, (s) async {
        final c = s.controller;
        await openSettingsTab(t, c, SettingsTab.providers);
        final nameIn = inputByPlaceholder(
          s.t(L10nKey.providerFieldNamePlaceholder),
        );
        await scrollSettingsTo(t, nameIn);
        expect(find.byType(SettingsDirtyBar), findsNothing);
        await t.enterText(nameIn, 'OpenAI Draft');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.byType(SettingsDirtyBar), findsOneWidget);

        await tapScrolled(t, find.text(s.t(L10nKey.settingsDiscardChanges)));
        expect(find.byType(SettingsDirtyBar), findsNothing);
        expect(t.widget<EditableText>(nameIn).controller.text, 'OpenAI');

        await t.enterText(nameIn, 'OpenAI Renamed');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.byType(SettingsDirtyBar), findsOneWidget);
        await openSettingsTab(t, c, SettingsTab.assistants);
        expect(
          c.providers.firstWhere((p) => p.id == 'openai').name,
          'OpenAI Renamed',
        );

        final asstName = inputByPlaceholder(
          s.t(L10nKey.settingsAssistantsNamePlaceholder),
        );
        await scrollSettingsTo(t, asstName);
        expect(find.byType(SettingsDirtyBar), findsNothing);
        await t.enterText(asstName, 'Default Renamed');
        await t.pumpAndSettle(const Duration(milliseconds: 250));
        expect(find.byType(SettingsDirtyBar), findsOneWidget);
        await openSettingsTab(t, c, SettingsTab.updates);
        expect(c.assistants.first.name, 'Default Renamed');
      });
    },
  );
}
