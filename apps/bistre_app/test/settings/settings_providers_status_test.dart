import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/controls/bistre_controls.dart';
import 'package:bistre_app/design/overlays/bistre_modal_dialog.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/features/settings/agent/agent_tools_settings_view.dart';
import 'package:bistre_app/features/settings/agent/mcp_env_editor.dart';
import 'package:bistre_app/features/settings/agent/mcp_token_row.dart';
import 'package:bistre_app/features/settings/appearance/shortcuts_settings_view.dart';
import 'package:bistre_app/features/settings/providers/provider_api_keys_section.dart';
import 'package:bistre_app/features/settings/providers/provider_subpages.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_rows.dart';
import 'package:bistre_app/features/settings/providers/providers_settings_view.dart';
import 'package:bistre_app/features/shell/chrome/shortcuts_overlay.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/features/sidebar/folio_sidebar_rows.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/studio_fixtures.dart';
import '../support/test_helpers.dart';
import 'settings_display_a11y_test_cases.dart';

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
        expect(t.widget<QuillInput>(keyInput).errorText, reqErr);
        expect(t.widget<QuillInput>(valInput).errorText, reqErr);
        expect(_hasLiveRegion(_in(keyInput, find.text(reqErr))), isTrue);

        await t.enterText(_in(keyInput, find.byType(EditableText)), 'TOKEN');
        await t.pump();
        expect(t.widget<QuillInput>(keyInput).errorText, isNull);
        expect(t.widget<QuillInput>(valInput).errorText, reqErr);
        await t.enterText(_in(valInput, find.byType(EditableText)), 'secret');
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
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_a11y_labels');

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
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_test');

      final ollama = await ctrl.providerCatalogController.createProvider(
        name: 'Ollama',
        dialect: 'custom_openai',
        baseUrl: 'http://127.0.0.1:11434/v1',
        defaultModel: '',
        iconSlug: 'ollama',
      );
      final imported = await ctrl.providerCatalogController
          .importProviderShareCode('bistre1:local');
      final deepseek = await ctrl.providerCatalogController.createProvider(
        name: 'DeepSeek',
        dialect: 'custom_openai',
        baseUrl: 'https://api.deepseek.com/v1',
        defaultModel: '',
        iconSlug: 'deepseek',
      );
      final groq = await ctrl.providerCatalogController.createProvider(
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
      await c.lifecycleController.bootstrap('/tmp/bistre_test');

      await c.fetchModelsForProvider('openai');
      expect(
        c.providers.firstWhere((p) => p.id == 'openai').defaultModel,
        kTestChatModel,
      );
      expect(c.settings.activeModelId, kTestChatModel);

      // Even if provider defaultModel is empty, an explicit activeModelId is kept.
      await gw.updateProvider(providerId: 'openai', defaultModel: '');
      c.catalog.providers = await gw.listProviders();
      await c.applySettingMutation(
        const EngineSettingMutation.textValue(
          'active_model_id',
          kTestLocalModel,
        ),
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
    'ProviderModelConfigSubpage binds inline errorText, focuses first invalid, and fits 320dp 200% RTL',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final c = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      addTearDown(() async {
        c.dispose();
        await gw.shutdown();
      });
      await c.lifecycleController.bootstrap('/tmp/bistre_test');

      ModelConfigOverride? saved;
      final provider = c.providers.firstWhere((p) => p.id == 'openai');
      final l2 = await pumpFresh(
        t,
        SingleChildScrollView(
          child: ProviderModelConfigSubpage(
            controller: c,
            provider: provider,
            modelId: kTestChatModel,
            config: const ModelConfigOverride(),
            onBack: () {},
            onSaveOverride: (cfg) => saved = cfg,
          ),
        ),
        size: const Size(720, 1400),
        settle: true,
      );
      String? err(Finder f) => t.widget<QuillInput>(f).errorText;
      bool foc(Finder f) => t.widget<QuillInput>(f).focusNode.hasFocus;
      Future<void> type(Finder f, String v) =>
          t.enterText(_in(f, find.byType(EditableText)), v);
      final ctxIn = _quillWithLabel(l2.t(L10nKey.settingsModelContextLimit));
      final repIn = _quillWithLabel(l2.t(L10nKey.settingsModelReplyLimit));
      final prcIn = _quillWithLabel(l2.t(L10nKey.settingsModelPriceInput));
      await type(ctxIn, '0');
      await type(prcIn, '-1');
      final save = find.widgetWithText(
        EngravedButton,
        l2.t(L10nKey.threadSave),
      );
      await tapVisible(t, save);
      expect(
        (saved == null, err(ctxIn) != null, err(repIn) == null),
        (true, true, true),
      );
      expect((err(prcIn) != null, foc(ctxIn)), (true, true));
      await type(ctxIn, '128000');
      await t.pump();
      expect((err(ctxIn) == null, err(prcIn) != null), (true, true));
      await tapVisible(t, save);
      expect(foc(prcIn), isTrue);
      await type(prcIn, '2.50');
      await t.pump();
      expect(err(prcIn), isNull);
      await tapVisible(t, save);
      expect((saved?.contextLimit, saved?.inputPerMillion), (128000, '2.50'));
    },
  );

  testWidgets(
    'Vertical drill-down hubs reset scroll, route palette/anchors, and adapt at 200%',
    (t) async {
      await withShell(t, (s) async {
        final c = s.controller;
        Finder f(L10nKey k) => find.text(s.t(k));
        await openSettingsTab(t, c, SettingsTab.agent);
        expect(
          find.byKey(const ValueKey<String>('agent_subtab_segmented')),
          findsNothing,
        );
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentMcp));
        expect(
          find.byKey(const Key('mcp_servers_empty_state')),
          findsOneWidget,
        );
        await _tapSubTab(t, f(L10nKey.settingsBack));
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentWorkspaceTools));
        final sc = find
            .descendant(
              of: find.byType(AgentToolsSettingsView),
              matching: find.byType(Scrollable),
            )
            .first;
        await t.drag(sc, const Offset(0, -40));
        await t.pumpAndSettle();
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pumpAndSettle();
        expect(c.settingsOpen, isTrue);
        await _tapSubTab(t, f(L10nKey.settingsSubtabAgentMcp));
        expect(
          t
              .state<ScrollableState>(
                find
                    .descendant(
                      of: find.byType(AgentToolsSettingsView),
                      matching: find.byType(Scrollable),
                    )
                    .first,
              )
              .position
              .pixels,
          0.0,
        );

        await openSettingsTab(t, c, SettingsTab.data, sectionKey: 'updates');
        final feed = _inputPlaceholder(s.t(L10nKey.placeholderOwnerRepo));
        await scrollSettingsTo(t, feed);
        await t.enterText(feed, 'custom/draft-repo');
        await tapScrolled(t, f(L10nKey.settingsBack));
        await _tapSubTab(t, f(L10nKey.settingsSubtabUpdatesStorageBackup));
        await _tapSubTab(t, f(L10nKey.settingsBack));
        await _tapSubTab(t, f(L10nKey.settingsSubtabUpdatesUpdates));
        expect(find.text('custom/draft-repo'), findsOneWidget);

        c.closeSettings();
        await t.pumpAndSettle();
        c.toggleCommandPalette();
        await t.pumpAndSettle();
        await t.enterText(find.byType(EditableText).last, 'shortcuts');
        await t.pumpAndSettle();
        await _tapSubTab(t, find.text(s.t(L10nKey.shortcutShortcuts)).last);
        expect(find.byType(ShortcutsOverlay), findsOneWidget);
        await _tapSubTab(t, find.text(s.t(L10nKey.shortcutsCustomize)));
        expect(c.settingsTab, SettingsTab.general);
        expect(c.pendingSettingsSectionKey, isNull);
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
      });

      await withShell(t, layout: ShellLayout.phone, scale: 2.0, (s) async {
        configureTestView(t, const Size(320, 844), textScale: 2.0);
        await openSettingsTab(t, s.controller, SettingsTab.general);
        await tapScrolled(t, find.text(s.t(L10nKey.settingsTabShortcuts)));
        expect(find.byType(ShortcutsSettingsView), findsOneWidget);
        expect(t.takeException(), isNull);
        await _tapSubTab(t, find.text(s.t(L10nKey.settingsTitle)).first);
        expect(find.byType(ShortcutsSettingsView), findsNothing);
      });
    },
  );

  testWidgets('Pressing Enter in ProviderApiKeyVaultCard saves non-empty key', (
    t,
  ) async {
    final gw = wireShareCodeGateway();
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    final apiKeyCtrl = TextEditingController();
    final apiKeyFocus = FocusNode();
    var reloaded = 0;
    addTearDown(() async {
      apiKeyCtrl.dispose();
      apiKeyFocus.dispose();
      ctrl.dispose();
      await gw.shutdown();
    });
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_enter_save_key');

    await pumpFresh(
      t,
      ProviderApiKeyVaultCard(
        controller: ctrl,
        provider: _syntheticProvider(id: 'openai', isReady: false),
        storedKeys: const <String>[],
        revealedIndices: const <int>{},
        apiKeyCtrl: apiKeyCtrl,
        apiKeyFocus: apiKeyFocus,
        showKey: false,
        autoFetchModels: false,
        onToggleShowKey: () {},
        onToggleRevealIndex: (_) {},
        onFlushUnsavedConfig: () async {},
        onReloadStoredKeys: () async => reloaded++,
        onClearRevealed: () {},
      ),
      size: const Size(640, 600),
      settle: true,
    );

    final input = find.byKey(const Key('provider_api_key_input'));
    expect(t.widget<QuillInput>(input).submitOnEnter, isTrue);

    await t.enterText(_in(input, find.byType(EditableText)), 'sk-enter-9988');
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();

    expect(gw.callsTo('setProviderApiKey'), hasLength(1));
    expect(reloaded, 1);
    expect(apiKeyCtrl.text, isEmpty);
  });

  testWidgets(
    'ProviderAdvancedSubpage rejects malformed headers and extra body JSON inline',
    (t) async {
      final gw = RecordingStubGateway(seedConnectedOpenAi: true);
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final headersCtrl = TextEditingController();
      final bodyCtrl = TextEditingController();
      final headersFocus = FocusNode();
      final bodyFocus = FocusNode();
      addTearDown(() async {
        headersCtrl.dispose();
        bodyCtrl.dispose();
        headersFocus.dispose();
        bodyFocus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap(
        '/tmp/bistre_adv_json_validation',
      );

      final provider = ctrl.providers.firstWhere((p) => p.id == 'openai');
      final l10n = await pumpFresh(
        t,
        SingleChildScrollView(
          child: ProviderAdvancedSubpage(
            controller: ctrl,
            provider: provider,
            initialConfig: const ProviderAdvancedConfig(),
            headersCtrl: headersCtrl,
            headersFocus: headersFocus,
            bodyCtrl: bodyCtrl,
            bodyFocus: bodyFocus,
            onBack: () {},
            onSaved: (_) {},
          ),
        ),
        size: const Size(720, 1400),
        settle: true,
      );

      final headersIn = _quillWithLabel(l10n.t(L10nKey.providerHeadersLabel));
      final bodyIn = _quillWithLabel(l10n.t(L10nKey.providerExtraBodyLabel));
      final saveBtn = find.byKey(const Key('provider_overrides_save'));

      await t.enterText(_in(headersIn, find.byType(EditableText)), '{bad');
      await t.pump();
      expect(
        t.widget<QuillInput>(headersIn).errorText,
        l10n.t(L10nKey.providerHeadersInvalidJson),
      );
      expect(t.widget<EngravedButton>(saveBtn).onPressed, isNull);
      expect(gw.callsTo('saveProviderOverrides'), isEmpty);

      await t.enterText(
        _in(headersIn, find.byType(EditableText)),
        '{"Authorization":"Bearer x"}',
      );
      await t.pump();
      expect(
        t.widget<QuillInput>(headersIn).errorText,
        l10n.t(L10nKey.diagProviderHeadersInvalid),
      );
      expect(t.widget<EngravedButton>(saveBtn).onPressed, isNull);

      await t.enterText(
        _in(headersIn, find.byType(EditableText)),
        '{"X-Trace":"bistre"}',
      );
      await t.enterText(_in(bodyIn, find.byType(EditableText)), '[1, 2]');
      await t.pump();
      expect(t.widget<QuillInput>(headersIn).errorText, isNull);
      expect(
        t.widget<QuillInput>(bodyIn).errorText,
        l10n.t(L10nKey.diagProviderBodyInvalid),
      );
      expect(t.widget<EngravedButton>(saveBtn).onPressed, isNull);

      await t.enterText(
        _in(bodyIn, find.byType(EditableText)),
        '{"temperature":0.4}',
      );
      await t.pump();
      expect(t.widget<QuillInput>(bodyIn).errorText, isNull);
      expect(t.widget<EngravedButton>(saveBtn).onPressed, isNotNull);

      await tapVisible(t, saveBtn);
      expect(gw.callsTo('saveProviderOverrides'), hasLength(1));
    },
  );

  testWidgets(
    'ProviderApiKeyVaultCard guards stored key remove and single key clear with inline two-press confirmation',
    (t) async {
      final gw = wireShareCodeGateway()
        ..on<String?>('getProviderApiKey', (_) => 'sk-primary-123456');
      final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
      final apiKeyCtrl = TextEditingController();
      final apiKeyFocus = FocusNode();
      var reloaded = 0;
      addTearDown(() async {
        apiKeyCtrl.dispose();
        apiKeyFocus.dispose();
        ctrl.dispose();
        await gw.shutdown();
      });
      await ctrl.lifecycleController.bootstrap('/tmp/bistre_key_two_press');

      Future<BistreLocalizationController> mountCard(
        List<String> keys, {
        double scale = 1.0,
        String locale = 'en',
        BistreThemeData? theme,
      }) => pumpFresh(
        t,
        SingleChildScrollView(
          child: ProviderApiKeyVaultCard(
            controller: ctrl,
            provider: _syntheticProvider(id: 'openai'),
            storedKeys: keys,
            revealedIndices: const <int>{},
            apiKeyCtrl: apiKeyCtrl,
            apiKeyFocus: apiKeyFocus,
            showKey: false,
            autoFetchModels: false,
            onToggleShowKey: () {},
            onToggleRevealIndex: (_) {},
            onFlushUnsavedConfig: () async {},
            onReloadStoredKeys: () async => reloaded++,
            onClearRevealed: () {},
          ),
        ),
        size: const Size(390, 640),
        textScale: scale,
        locale: locale,
        theme: theme ?? BistreThemeData.warmSepia,
      );

      final l10n = await mountCard(const <String>['sk-primary-123456']);
      final rmBtn = find.byKey(const ValueKey<String>('provider_key_remove_0'));
      await t.tap(rmBtn);
      await t.pump();
      expect(find.byType(BistreModalDialog), findsNothing);
      expect(find.text(l10n.t(L10nKey.skillsRemoveConfirm)), findsOneWidget);
      expect(gw.callsTo('clearProviderApiKey'), isEmpty);
      expect(t.takeException(), isNull);

      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      expect(find.text(l10n.t(L10nKey.skillsRemoveConfirm)), findsNothing);

      await t.tap(rmBtn);
      await t.pump();
      await t.tap(rmBtn);
      await t.pumpAndSettle();
      expect(gw.callsTo('clearProviderApiKey'), hasLength(1));

      await mountCard(
        const <String>[],
        scale: 2.0,
        locale: 'ar',
        theme: BistreThemeData.warmDark,
      );
      final clearBtn = find.byKey(const Key('provider_api_key_clear'));
      await t.tap(clearBtn);
      await t.pump();
      expect(find.byType(BistreModalDialog), findsNothing);
      expect(gw.callsTo('clearProviderApiKey'), hasLength(1));
      expect(t.takeException(), isNull);

      await t.tap(clearBtn);
      await t.pumpAndSettle();
      expect(gw.callsTo('clearProviderApiKey'), hasLength(2));
      expect(reloaded, 2);
    },
  );

  registerSettingsDisplayA11yTests();
}

Future<void> _tapSubTab(WidgetTester t, Finder f) async {
  await t.tap(f);
  await t.pumpAndSettle(const Duration(milliseconds: 250));
}

Finder _inputPlaceholder(String p) => find.descendant(
  of: find.byWidgetPredicate((w) => w is QuillInput && w.placeholder == p),
  matching: find.byType(EditableText),
);
