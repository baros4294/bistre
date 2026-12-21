import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/mcp_env_editor.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/providers/provider_api_keys_section.dart';
import 'package:bistre_app/features/settings/providers/provider_share_import.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/shell/screen/split_secondary_pane.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/features/studio/studio_overview_sections.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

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

  testWidgets(
    'Keyless local providers auto-fetch models while cloud presets require an API key first',
    (t) async {
      final gw = RecordingStubGateway();
      gw.on<List<EngineProviderModel>>(
        'fetchProviderModels',
        (_) => const <EngineProviderModel>[
          EngineProviderModel(id: kTestLocalModel, displayName: 'Local Model'),
        ],
      );
      gw.on<EngineProvider>('importProviderShareCode', (_) {
        const imported = EngineProvider(
          id: 'imported-lmstudio',
          name: 'LM Studio',
          dialect: 'custom_openai',
          baseUrl: 'http://127.0.0.1:1234/v1',
          defaultModel: '',
          keyHint: '',
          isLocal: true,
          requiresApiKey: false,
          hasApiKey: false,
          isEnabled: true,
          isBuiltin: false,
          useServerStateCache: false,
          iconSlug: 'lmstudio',
          createdAtMs: 20,
          updatedAtMs: 20,
        );
        gw.providers.add(imported);
        return imported;
      });
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.bootstrap('/tmp/bistre_test');

      final ollama = await ctrl.createProvider(
        name: 'Ollama',
        dialect: 'custom_openai',
        baseUrl: 'http://127.0.0.1:11434/v1',
        defaultModel: '',
        iconSlug: 'ollama',
      );
      final imported = await ctrl.importProviderShareCode('bistre1:local');
      final deepseek = await ctrl.createProvider(
        name: 'DeepSeek',
        dialect: 'custom_openai',
        baseUrl: 'https://api.deepseek.com/v1',
        defaultModel: '',
        iconSlug: 'deepseek',
      );
      final groq = await ctrl.createProvider(
        name: 'Groq',
        dialect: 'custom_openai',
        baseUrl: 'https://api.groq.com/openai/v1',
        defaultModel: '',
        iconSlug: 'groq',
      );
      await t.pump();

      expect(ctrl.modelsForProvider(ollama!.id).map((m) => m.id), [
        kTestLocalModel,
      ]);
      expect(ctrl.modelsForProvider(imported!.id).map((m) => m.id), [
        kTestLocalModel,
      ]);
      expect(deepseek!.requiresApiKey, isTrue);
      expect(deepseek.isReady, isFalse);
      expect(groq!.requiresApiKey, isTrue);
      expect(groq.isReady, isFalse);
      expect(gw.callsTo('fetchProviderModels'), hasLength(2));

      final l = await pumpFresh(
        t,
        ProvidersSettingsView(controller: ctrl),
        size: const Size(1280, 960),
        settle: true,
      );
      await tapSettled(t, find.text('DeepSeek').first);
      final testBtn = t.widget<EngravedButton>(
        find.widgetWithText(
          EngravedButton,
          l.t(L10nKey.settingsProviderTestAction),
        ),
      );
      expect(testBtn.onPressed, isNull);

      await ctrl.saveProviderApiKey(deepseek.id, 'sk-deepseek-test-1234');
      await t.pumpAndSettle();
      expect(
        ctrl.providers.firstWhere((p) => p.id == deepseek.id).isReady,
        isTrue,
      );
      expect(gw.callsTo('fetchProviderModels'), hasLength(3));
    },
  );

  testWidgets(
    'fetching models preserves existing defaultModel and explicit activeModelId',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true)
        ..on<List<EngineProviderModel>>(
          'fetchProviderModels',
          (_) => const <EngineProviderModel>[
            EngineProviderModel(
              id: kTestReasoningModel,
              displayName: 'Test Reasoning',
            ),
          ],
        );
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_test');

      await c.fetchModelsForProvider('openai');
      expect(
        c.providers.firstWhere((p) => p.id == 'openai').defaultModel,
        kTestChatModel,
      );
      expect(c.settings.activeModelId, kTestChatModel);

      // Even if provider defaultModel is empty, an explicit activeModelId is kept.
      await gw.updateProvider(providerId: 'openai', defaultModel: '');
      c.catalog.providers = await gw.listProviders();
      await c.updateSettings(
        c.settings.copyWith(activeModelId: kTestLocalModel),
      );
      await c.fetchModelsForProvider('openai');
      expect(
        c.providers.firstWhere((p) => p.id == 'openai').defaultModel,
        kTestReasoningModel,
      );
      expect(c.settings.activeModelId, kTestLocalModel);
    },
  );

  testWidgets(
    'ProviderModelConfigSubpage marks invalid numeric fields per-field, focuses first invalid, and fits 320dp 200% RTL',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.bootstrap('/tmp/bistre_model_cfg_test');
      final provider = c.providers.first;
      ModelConfigOverride? saved;

      Widget wrap(
        BistreLocalizationController l10n, {
        double width = 720,
        double scale = 1.0,
      }) => MediaQuery(
        data: MediaQueryData(
          size: Size(width, 900),
          textScaler: TextScaler.linear(scale),
        ),
        child: Directionality(
          textDirection: l10n.textDirection,
          child: BistreLocalizations(
            controller: l10n,
            child: BistreTheme(
              data: BistreThemeData.warmSepia,
              child: Overlay(
                initialEntries: <OverlayEntry>[
                  OverlayEntry(
                    builder: (_) => FocusScope(
                      autofocus: true,
                      child: SingleChildScrollView(
                        child: ProviderModelConfigSubpage(
                          controller: c,
                          provider: provider,
                          modelId: kTestChatModel,
                          config: const ModelConfigOverride(),
                          onBack: () {},
                          onSaveOverride: (cfg) => saved = cfg,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      final l10n = loadShellCatalogs();
      await t.pumpWidget(wrap(l10n));
      await t.pumpAndSettle();

      final inputs = find.byType(QuillInput);
      final editables = find.byType(EditableText);
      final saveBtn = find.widgetWithText(
        EngravedButton,
        l10n.t(L10nKey.threadSave),
      );
      await t.enterText(editables.at(0), '0');
      await t.enterText(editables.at(2), '-5');
      await tapVisible(t, saveBtn);

      expect(saved, isNull);
      expect(t.widget<QuillInput>(inputs.at(0)).hasError, isTrue);
      expect(t.widget<QuillInput>(inputs.at(1)).hasError, isFalse);
      expect(t.widget<QuillInput>(inputs.at(2)).hasError, isTrue);
      expect(
        find.text(l10n.t(L10nKey.settingsModelInvalidLimit)),
        findsOneWidget,
      );
      expect(
        find.text(l10n.t(L10nKey.settingsModelInvalidPrice)),
        findsOneWidget,
      );
      expect(t.widget<QuillInput>(inputs.at(0)).focusNode.hasFocus, isTrue);

      // Editing field 0 clears only field 0; field 2 keeps its error.
      await t.enterText(editables.at(0), '128000');
      await t.pumpAndSettle();
      expect(t.widget<QuillInput>(inputs.at(0)).hasError, isFalse);
      expect(t.widget<QuillInput>(inputs.at(2)).hasError, isTrue);

      await tapVisible(t, saveBtn);
      expect(t.widget<QuillInput>(inputs.at(2)).focusNode.hasFocus, isTrue);

      await t.enterText(editables.at(2), '2.50');
      await tapVisible(t, saveBtn);
      expect(saved?.contextLimit, 128000);
      expect(saved?.inputPerMillion, '2.50');
    },
  );

  testWidgets(
    'ProviderFieldRow inline error fits 320dp width at 200% text scale in RTL',
    (t) async {
      await t.binding.setSurfaceSize(const Size(320, 400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final ar = loadShellCatalogs()..setLocale('ar');
      final narrowCtrl = TextEditingController(text: 'bad');
      final narrowFocus = FocusNode();
      addTearDown(() {
        narrowCtrl.dispose();
        narrowFocus.dispose();
      });
      await t.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 400),
            textScaler: TextScaler.linear(2.0),
          ),
          child: Directionality(
            textDirection: ar.textDirection,
            child: BistreLocalizations(
              controller: ar,
              child: BistreTheme(
                data: BistreThemeData.warmSepia,
                child: Overlay(
                  initialEntries: <OverlayEntry>[
                    OverlayEntry(
                      builder: (_) => SingleChildScrollView(
                        child: ProviderFieldRow(
                          label: ar.t(L10nKey.settingsModelContextLimit),
                          ctrl: narrowCtrl,
                          focus: narrowFocus,
                          placeholder: '128000',
                          errorText: ar.t(L10nKey.settingsModelInvalidLimit),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(
        find.text(ar.t(L10nKey.settingsModelInvalidLimit)),
        findsOneWidget,
      );
    },
  );
}
