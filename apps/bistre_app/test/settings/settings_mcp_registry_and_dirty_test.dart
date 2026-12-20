import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/mcp_env_editor.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/providers/budget_safety_settings_view.dart';
import 'package:bistre_app/features/settings/providers/model_picker_field.dart';
import 'package:bistre_app/features/settings/providers/provider_api_keys_section.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart';
import 'package:bistre_app/features/settings/shell/settings_helpers.dart';
import 'package:bistre_app/features/settings/shell/settings_rows.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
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
}
