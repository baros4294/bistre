import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/mcp_env_editor.dart';
import 'package:bistre_app/features/settings/agent/mcp_import_dialog.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/provider_api_keys_section.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_helpers.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/controller/mcp_json_import.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:bistre_app/platform/pasted_file_staging.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);
Finder _quillWithLabel(String label) => find.byWidgetPredicate(
  (w) => w is QuillInput && w.semanticsLabel == label,
  description: 'QuillInput(semanticsLabel: "$label")',
);
bool _hasLiveRegion(Finder textFinder) => find
    .ancestor(
      of: textFinder,
      matching: find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.liveRegion == true,
      ),
    )
    .evaluate()
    .isNotEmpty;
Widget _settingsTestHost(BistreLocalizationController l10n, Widget child) =>
    WidgetsApp(
      color: const Color(0xFF000000),
      builder: (_, _) => BistreTheme(
        data: BistreThemeData.warmSepia,
        child: BistreLocalizations(
          controller: l10n,
          child: Overlay(
            initialEntries: [
              OverlayEntry(builder: (_) => SingleChildScrollView(child: child)),
            ],
          ),
        ),
      ),
    );

EngineProvider _syntheticProvider({
  String id = 'p1',
  String name = 'OpenAI',
  bool isReady = true,
}) => EngineProvider(
  id: id,
  name: name,
  dialect: 'openai',
  baseUrl: 'https://api.openai.com/v1',
  defaultModel: 'test-chat-model',
  isEnabled: true,
  hasApiKey: isReady,
  keyHint: '',
  isBuiltin: false,
  useServerStateCache: false,
  createdAtMs: 1000,
  updatedAtMs: 1000,
);

void main() {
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
        for (final label in <String>[
          s.l10n.t(L10nKey.providerKeyRemove, <String, Object?>{
            'label': s.t(L10nKey.providerKeyPrimaryBadge),
          }),
          s.t(L10nKey.settingsProviderRemoveModel),
        ]) {
          final btn = iconButtonByLabel(label);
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

  testWidgets(
    'importMcpJsonText seals stdio env on wire, strips heap plaintext, and saves Bearer token',
    (t) async {
      final savedTokens = <String, String>{};
      final wirePayloads = <String>[];
      final gw = RecordingStubGateway()
        ..on<void>('setMcpToken', (c) {
          savedTokens[c.named['serverId']! as String] =
              c.named['token']! as String;
        });
      await withShell(t, gw: gw, (s) async {
        final prevCount = gw.calls
            .where(
              (c) => c.method == 'setKvMeta' && c.arg(0) == 'agent.mcp_servers',
            )
            .length;
        final count = await s.controller.importMcpJsonText(
          jsonEncode(<String, Object?>{
            'mcpServers': <String, Object?>{
              'local-tools': <String, Object?>{
                'command': 'npx',
                'args': <String>['-y', 'demo-mcp'],
                'env': <String, Object?>{
                  'REGION': 'us-east',
                  'API_KEY': 'secret-1',
                  'EMPTY_VAL': '',
                },
              },
              'remote-auth': <String, Object?>{
                'url': 'https://mcp.example/v1',
                'headers': <String, Object?>{
                  'authorization': 'Bearer tok_abc_123',
                  'X-Custom-Header': 'ignored',
                },
              },
              'remote-basic': <String, Object?>{
                'url': 'https://basic.example/mcp',
                'headers': <String, Object?>{
                  'Authorization': 'Basic dXNlcjpwYXNz',
                },
              },
            },
          }),
        );
        expect(count, 3);
        final servers = s.controller.mcpServers;
        expect(servers[0].transport, 'stdio');
        expect(servers[0].enabled, isFalse);
        expect(servers[0].env, isEmpty);
        expect(servers[0].envSecretKeys, <String>['API_KEY', 'REGION']);
        expect(savedTokens[servers[1].id], 'tok_abc_123');
        expect(savedTokens.containsKey(servers[2].id), isFalse);

        wirePayloads.addAll(
          gw.calls
              .where(
                (c) =>
                    c.method == 'setKvMeta' && c.arg(0) == 'agent.mcp_servers',
              )
              .skip(prevCount)
              .map((c) => c.arg(1) as String),
        );
        final firstWire =
            (jsonDecode(wirePayloads.first) as List<dynamic>).single
                as Map<String, Object?>;
        expect(firstWire['env'], <String, Object?>{
          'REGION': 'us-east',
          'API_KEY': 'secret-1',
        });
        final lastWire =
            (jsonDecode(wirePayloads.last) as List<dynamic>).first
                as Map<String, Object?>;
        expect(lastWire['env'], isNull);
        expect(lastWire['env_secret_keys'], <String>['API_KEY', 'REGION']);
      });
    },
  );

  testWidgets(
    'importMcpJsonText rejects invalid payloads and importMcpJsonFile reads from disk',
    (t) async {
      final savedTokens = <String, String>{};
      final gw = RecordingStubGateway()
        ..on<void>('setMcpToken', (c) {
          savedTokens[c.named['serverId']! as String] =
              c.named['token']! as String;
        });
      final dir = Directory.systemTemp.createTempSync('bistre_mcp_import_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final file = File('${dir.path}/mcp.json')
        ..writeAsStringSync(
          jsonEncode(<String, Object?>{
            'mcpServers': <String, Object?>{
              'disk-stdio': <String, Object?>{
                'command': 'uvx',
                'args': <String>['mcp-server'],
                'env': <String, Object?>{'TOKEN': 'vault-me'},
              },
              'disk-http': <String, Object?>{
                'url': 'https://disk.example/mcp',
                'headers': <String, Object?>{
                  'Authorization': 'Bearer file_tok',
                },
              },
            },
          }),
        );
      await withShell(t, gw: gw, (s) async {
        final oversized = jsonEncode(<String, Object?>{
          'mcpServers': <String, Object?>{
            'huge': <String, Object?>{
              'url': 'https://mcp.example/${'a' * kMaxMcpConfigBytes}',
            },
          },
        });
        expect(await s.controller.importMcpJsonText('{not valid json'), 0);
        expect(await s.controller.importMcpJsonText('{"mcpServers":{}}'), 0);
        expect(await s.controller.importMcpJsonText(oversized), 0);
        expect(s.controller.mcpServers, isEmpty);
        expect(await s.gateway.getKvMeta('agent.mcp_servers'), isNull);

        final androidEntries = parseMcpJsonEntries(
          jsonEncode(<String, Object?>{
            'mcpServers': <String, Object?>{
              'stdio-only': <String, Object?>{'command': 'npx'},
              'http-ok': <String, Object?>{'url': 'https://mcp.example/http'},
            },
          }),
          isAndroid: true,
        );
        expect(androidEntries.length, 1);
        expect(androidEntries.single.server.name, 'http-ok');

        final count = await t.runAsync(
          () => s.controller.importMcpJsonFile(file.path),
        );
        expect(count, 2);
        expect(s.controller.mcpServers[0].env, isEmpty);
        expect(s.controller.mcpServers[0].envSecretKeys, <String>['TOKEN']);
        expect(savedTokens[s.controller.mcpServers[1].id], 'file_tok');
      });
    },
  );

  testWidgets(
    'Import JSON dialog validates errors, imports pasted JSON, and fits phone/RTL',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        final inputKey = find.byKey(
          const ValueKey<String>('mcp_import_json_input'),
        );
        await openSettingsTab(t, c, SettingsTab.agent);
        final openBtn = find.widgetWithText(
          EngravedButton,
          s.t(L10nKey.settingsAgentImportMcpJson),
        );
        await scrollSettingsTo(t, openBtn);
        await tapScrolled(t, openBtn);

        expect(find.byType(BistreModalDialog), findsOneWidget);
        expect(inputKey, findsOneWidget);
        expect(f(L10nKey.settingsAgentMcpImportChooseFile), findsOneWidget);

        await t.enterText(
          _in(inputKey, find.byType(EditableText)),
          '{bad json',
        );
        await tapSettled(t, f(L10nKey.settingsAgentMcpImportAction));
        expect(f(L10nKey.settingsAgentMcpImportError), findsOneWidget);
        expect(find.byType(BistreModalDialog), findsOneWidget);
        expect(c.mcpServers, isEmpty);

        await t.enterText(
          _in(inputKey, find.byType(EditableText)),
          jsonEncode(<String, Object?>{
            'mcpServers': <String, Object?>{
              'pasted-fs': <String, Object?>{
                'command': 'npx',
                'args': <String>['-y', 'fs-mcp'],
                'env': <String, Object?>{'API_TOKEN': 'secret-val'},
              },
            },
          }),
        );
        await tapSettled(t, f(L10nKey.settingsAgentMcpImportAction));
        expect(find.byType(BistreModalDialog), findsNothing);
        expect(c.mcpServers.single.name, 'pasted-fs');
        expect(c.mcpServers.single.env, isEmpty);
        expect(c.mcpServers.single.envSecretKeys, <String>['API_TOKEN']);
        expect(find.text('pasted-fs'), findsOneWidget);

        for (final (sc, lc) in const [(2.0, 'en'), (1.0, 'ar')]) {
          t.view.physicalSize = ShellLayout.phone.size;
          t.platformDispatcher.textScaleFactorTestValue = sc;
          s.l10n.setLocale(lc);
          await t.pumpAndSettle(const Duration(milliseconds: 250));
          await withNavigatorModal(
            t,
            (ctx) => showMcpImportDialog(ctx, controller: c),
            () {
              expect(find.byType(BistreModalDialog), findsOneWidget);
              expect(f(L10nKey.settingsAgentMcpImportAction), findsOneWidget);
            },
          );
          expect(t.takeException(), isNull);
        }
      });
    },
  );

  testWidgets(
    'Settings wrappers, budget, model picker, and vault inputs expose semantics labels',
    (t) async {
      await withShell(t, (s) async {
        final ctrls = List<TextEditingController>.generate(
          5,
          (_) => TextEditingController(),
        );
        final foci = List<FocusNode>.generate(5, (_) => FocusNode());
        addTearDown(() {
          for (final c in ctrls) {
            c.dispose();
          }
          for (final f in foci) {
            f.dispose();
          }
        });
        await t.pumpWidget(
          _settingsTestHost(
            s.l10n,
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SettingsLabeledInput(
                  label: 'Project name',
                  controller: ctrls[0],
                  focusNode: foci[0],
                  placeholder: 'Optional name',
                  onSubmitted: () {},
                ),
                SettingsInputRow(
                  label: 'Max output tokens',
                  controller: ctrls[1],
                  focusNode: foci[1],
                  placeholder: 'Default',
                  errorText: 'Must be positive',
                ),
                ProviderFieldRow(
                  label: 'Base URL',
                  ctrl: ctrls[2],
                  focus: foci[2],
                  placeholder: 'https://api.example.com',
                ),
                ModelPickerField(
                  controller: s.controller,
                  providerId: '',
                  textController: ctrls[3],
                  focusNode: foci[3],
                  placeholder: 'Select model',
                  semanticsLabel: 'Title model',
                  onSelectedModel: (_) {},
                ),
                ProviderApiKeyVaultCard(
                  controller: s.controller,
                  provider: s.controller.providers.first,
                  storedKeys: const <String>[],
                  revealedIndices: const <int>{},
                  apiKeyCtrl: ctrls[4],
                  apiKeyFocus: foci[4],
                  showKey: false,
                  autoFetchModels: false,
                  onToggleShowKey: () {},
                  onToggleRevealIndex: (_) {},
                  onFlushUnsavedConfig: () async {},
                  onReloadStoredKeys: () async {},
                  onClearRevealed: () {},
                ),
                SizedBox(
                  height: 700,
                  child: BudgetSafetySettingsView(controller: s.controller),
                ),
              ],
            ),
          ),
        );
        expect(_quillWithLabel('Project name'), findsOneWidget);
        expect(_quillWithLabel('Max output tokens'), findsOneWidget);
        expect(_quillWithLabel('Base URL'), findsOneWidget);
        expect(_hasLiveRegion(find.text('Must be positive')), isTrue);
        expect(_quillWithLabel('Title model'), findsOneWidget);
        expect(
          _quillWithLabel(s.t(L10nKey.providerFieldApiKey)),
          findsOneWidget,
        );
        expect(
          _quillWithLabel(s.t(L10nKey.settingsBudgetCustomAmount)),
          findsOneWidget,
        );
        expect(
          _quillWithLabel(s.t(L10nKey.settingsBudgetChatLimit)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets('Sidebar run-state marks use distinct shapes and labels', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      const thread = EngineThread(
        id: 't1',
        workspaceId: 'w1',
        title: 'Design review',
        mode: 'chat',
        createdAtMs: 1000,
        updatedAtMs: 2000,
      );
      const states = <ThreadRunState>[
        ThreadRunState.running,
        ThreadRunState.awaitingApproval,
        ThreadRunState.doneUnread,
        ThreadRunState.failed,
      ];

      final l10n = await pumpFresh(
        tester,
        Column(
          children: [
            for (final st in states)
              ThreadListTile(
                thread: thread,
                runState: st,
                isSelected: false,
                isConfirmingDelete: false,
                isGeneratingTitle: false,
                subtitle: null,
                onTap: () {},
                onTogglePin: () {},
                onRename: () {},
                onRegenerateTitle: () {},
                onRequestDelete: () {},
              ),
          ],
        ),
        size: const Size(480, 480),
        settle: true,
      );

      final marks = tester
          .widgetList<BistreStatusMark>(find.byType(BistreStatusMark))
          .toList();
      expect(marks.map((m) => m.shape).toList(), <BistreStatusShape>[
        BistreStatusShape.ring,
        BistreStatusShape.triangle,
        BistreStatusShape.dot,
        BistreStatusShape.cross,
      ]);
      expect(marks[0].semanticsLabel, l10n.t(L10nKey.sidebarRunRunning));
      expect(marks[1].semanticsLabel, l10n.t(L10nKey.sidebarRunAwaiting));
      expect(marks[2].semanticsLabel, l10n.t(L10nKey.sidebarRunDoneUnread));
      expect(marks[3].semanticsLabel, l10n.t(L10nKey.sidebarRunFailed));
    } finally {
      handle.dispose();
    }
  });

  testWidgets('Provider status marks use distinct shapes and labels', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      final l10n = await pumpFresh(
        tester,
        Column(
          children: [
            ProviderListRow(
              provider: _syntheticProvider(id: 'a', name: 'Active'),
              selected: false,
              isActiveGlobal: true,
              onTap: () {},
            ),
            ProviderListRow(
              provider: _syntheticProvider(id: 'r', name: 'Ready'),
              selected: false,
              isActiveGlobal: false,
              onTap: () {},
            ),
            ProviderListRow(
              provider: _syntheticProvider(
                id: 'u',
                name: 'Unready',
                isReady: false,
              ),
              selected: false,
              isActiveGlobal: false,
              onTap: () {},
            ),
          ],
        ),
        size: const Size(480, 360),
        settle: true,
      );

      final marks = tester
          .widgetList<BistreStatusMark>(find.byType(BistreStatusMark))
          .toList();
      expect(marks.map((m) => m.shape).toList(), <BistreStatusShape>[
        BistreStatusShape.filledCheck,
        BistreStatusShape.ring,
        BistreStatusShape.dash,
      ]);
      expect(marks[0].semanticsLabel, l10n.t(L10nKey.providerStatusActive));
      expect(marks[1].semanticsLabel, l10n.t(L10nKey.providerStatusConnected));
      expect(
        marks[2].semanticsLabel,
        l10n.t(L10nKey.providerStatusNotConnected),
      );
    } finally {
      handle.dispose();
    }
  });

  testWidgets(
    'Studio max-checks stepper buttons have distinct labels in en/vi/ar',
    (tester) async {
      const goal = EngineThreadGoal(
        objective: 'Verify tests',
        completed: false,
        updatedAtMs: 1000,
      );

      for (final locale in const <String>['en', 'vi', 'ar']) {
        final l10n = await pumpFresh(
          tester,
          StudioGoalSection(goal: goal, onClear: () {}, onSave: (_, _) {}),
          locale: locale,
          settle: true,
        );
        await tester.tap(iconButtonByIcon(BistreUiIcon.edit));
        await tester.pumpAndSettle();

        final decLabel = l10n.t(L10nKey.studioGoalDecreaseMaxChecks);
        final incLabel = l10n.t(L10nKey.studioGoalIncreaseMaxChecks);
        expect(decLabel, isNotEmpty);
        expect(incLabel, isNotEmpty);
        expect(decLabel, isNot(equals(incLabel)));
        expect(iconButtonByLabel(decLabel), findsOneWidget);
        expect(iconButtonByLabel(incLabel), findsOneWidget);
      }
    },
  );

  testWidgets(
    'McpEnvEditor and McpTokenRow expose semantics labels and inline errors',
    (t) async {
      await withShell(t, (s) async {
        const srv = EngineMcpServerConfig(
          id: 'srv-1',
          name: 'Local MCP',
          transport: 'stdio',
          command: 'npx',
        );
        s.controller.catalog.mcpServers = const <EngineMcpServerConfig>[srv];

        await t.pumpWidget(
          _settingsTestHost(
            s.l10n,
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                McpEnvEditor(controller: s.controller, server: srv),
                McpTokenRow(controller: s.controller, serverId: 'srv-http'),
              ],
            ),
          ),
        );

        await t.tap(
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpEnvEdit),
          ),
        );
        await t.pumpAndSettle();
        final keyInput = _quillWithLabel(
          s.t(L10nKey.settingsAgentMcpEnvKeyLabel),
        );
        final valInput = _quillWithLabel(
          s.t(L10nKey.settingsAgentMcpEnvValLabel),
        );
        final reqErr = s.t(L10nKey.settingsAgentMcpEnvRequired);
        await t.tap(
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpEnvAdd),
          ),
        );
        await t.pump();
        expect(t.widget<QuillInput>(keyInput).hasError, isTrue);
        expect(t.widget<QuillInput>(valInput).hasError, isTrue);
        expect(_hasLiveRegion(find.text(reqErr)), isTrue);

        await t.enterText(_in(keyInput, find.byType(EditableText)), 'TOKEN');
        await t.pump();
        expect(find.text(reqErr), findsNothing);

        await t.tap(
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentMcpTokenAdd),
          ),
        );
        await t.pump();
        expect(
          _quillWithLabel(s.t(L10nKey.settingsAgentMcpToken)),
          findsOneWidget,
        );
      });
    },
  );

  testWidgets(
    'Provider API key rows and SplitSecondaryPane expose distinct labels',
    (tester) async {
      final gw = wireShareCodeGateway();
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final apiKeyCtrl = TextEditingController();
      final apiKeyFocus = FocusNode();
      addTearDown(() async {
        apiKeyCtrl.dispose();
        apiKeyFocus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_a11y_labels');

      final l10n = await pumpFresh(
        tester,
        ProviderApiKeyVaultCard(
          controller: ctrl,
          provider: _syntheticProvider(),
          storedKeys: const <String>['sk-primary-123456', 'sk-second-654321'],
          revealedIndices: const <int>{1},
          apiKeyCtrl: apiKeyCtrl,
          apiKeyFocus: apiKeyFocus,
          showKey: false,
          autoFetchModels: false,
          onToggleShowKey: () {},
          onToggleRevealIndex: (_) {},
          onFlushUnsavedConfig: () async {},
          onReloadStoredKeys: () async {},
          onClearRevealed: () {},
        ),
        size: const Size(640, 600),
        settle: true,
      );

      final primary = l10n.t(L10nKey.providerKeyPrimaryBadge);
      expect(
        iconButtonByLabel(
          l10n.t(L10nKey.providerKeyShowItem, <String, Object?>{
            'label': primary,
          }),
        ),
        findsOneWidget,
      );
      expect(
        iconButtonByLabel(
          l10n.t(L10nKey.providerKeyHideItem, <String, Object?>{'label': '#2'}),
        ),
        findsOneWidget,
      );
      expect(
        iconButtonByLabel(
          l10n.t(L10nKey.providerKeyRemove, <String, Object?>{
            'label': primary,
          }),
        ),
        findsOneWidget,
      );
      expect(
        iconButtonByLabel(
          l10n.t(L10nKey.providerKeyRemove, <String, Object?>{'label': '#2'}),
        ),
        findsOneWidget,
      );

      final secondThread = gw.seedThread(
        title: 'Reference chat',
        updatedAtMs: 500,
      );
      await ctrl.bootstrap('/tmp/bistre_a11y_labels');
      ctrl.toggleSplitView(secondaryThreadId: secondThread.id);

      final splitL10n = await pumpFresh(
        tester,
        SplitSecondaryPane(controller: ctrl),
        size: const Size(520, 640),
        settle: true,
      );
      expect(
        iconButtonByLabel(splitL10n.t(L10nKey.shellClose)),
        findsOneWidget,
      );
      expect(
        iconButtonByLabel(splitL10n.t(L10nKey.threadCancel)),
        findsNothing,
      );
    },
  );
}
