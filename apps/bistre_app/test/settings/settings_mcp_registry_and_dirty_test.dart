import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/settings/agent/mcp_registry_browser.dart';
import 'package:bistre_app/features/settings/providers/auto_compact_row.dart';
import 'package:bistre_app/features/settings/providers/provider_api_keys_section.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/shell/settings_helpers.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';

Finder _in(Finder of, Finder m) => find.descendant(of: of, matching: m);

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
