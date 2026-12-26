import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/recording_stub_gateway.dart';

EngineProvider _provider(
  String id, {
  String defaultModel = 'gpt-4o',
  bool enabled = true,
  bool hasKey = true,
}) => EngineProvider(
  id: id,
  name: id,
  dialect: 'openai',
  baseUrl: 'https://api.example.com/v1',
  defaultModel: defaultModel,
  isEnabled: enabled,
  isBuiltin: false,
  hasApiKey: hasKey,
  keyHint: hasKey ? 'sk-...1234' : '',
  useServerStateCache: false,
  createdAtMs: 1,
  updatedAtMs: 1,
);

EngineAssistant _assistant(
  String id, {
  String name = 'Helper',
  String badge = 'HP',
  String providerId = '',
  String modelId = '',
}) => EngineAssistant(
  id: id,
  name: name,
  roleSubtitle: 'Specialist',
  systemPrompt: 'You help.',
  defaultMode: 'act',
  badgeCode: badge,
  defaultProviderId: providerId,
  defaultModelId: modelId,
  isBuiltin: false,
  createdAtMs: 1,
);

EngineThread _thread(
  String id, {
  String title = 'Chat',
  String topic = 'general',
  bool pinned = false,
  String assistantId = 'default_assistant',
  String? providerOverride,
  String? modelOverride,
  int updatedAtMs = 100,
}) => EngineThread(
  id: id,
  workspaceId: 'w1',
  title: title,
  mode: 'act',
  topic: topic,
  assistantId: assistantId,
  isPinned: pinned,
  providerIdOverride: providerOverride,
  modelIdOverride: modelOverride,
  createdAtMs: 1,
  updatedAtMs: updatedAtMs,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Rust ShellReducer resolves provider, model, and assistant precedence',
    () {
      final adapter = ShellStateAdapter();
      addTearDown(adapter.dispose);
      expect(adapter.isNativeAttached, isTrue);

      adapter.syncCatalog(
        providers: <EngineProvider>[
          _provider('openai'),
          _provider('anthropic', defaultModel: 'claude-3-7-sonnet'),
        ],
        assistants: <EngineAssistant>[
          _assistant('default_assistant', name: 'Bistre', badge: 'BI'),
          _assistant(
            'coder',
            name: 'Coder',
            badge: 'CD',
            providerId: 'anthropic',
            modelId: 'claude-sonnet-4',
          ),
        ],
        defaultModels: const DefaultModelsConfig(
          globalProviderId: 'openai',
          globalModelId: 'gpt-4.1',
        ),
        fallbackAssistantId: 'default_assistant',
      );
      adapter.syncThreads(
        threads: <EngineThread>[
          _thread('t1', title: 'Plain'),
          _thread('t2', title: 'Assist', assistantId: 'coder'),
          _thread(
            't3',
            title: 'Override',
            assistantId: 'coder',
            providerOverride: 'openai',
            modelOverride: 'o3-mini',
          ),
        ],
        activeThreadId: 't1',
      );

      expect(adapter.current.activeProviderId, 'openai');
      expect(adapter.current.activeModelId, 'gpt-4.1');
      expect(adapter.current.readyProviderCount, 2);
      expect(adapter.current.hasConfiguredProvider, isTrue);

      adapter.setActiveThread('t2');
      expect(adapter.current.activeAssistantId, 'coder');
      expect(adapter.current.activeProviderId, 'anthropic');
      expect(adapter.current.activeModelId, 'claude-sonnet-4');

      adapter.setActiveThread('t3');
      expect(adapter.current.activeProviderId, 'openai');
      expect(adapter.current.activeModelId, 'o3-mini');
    },
  );

  test(
    'ShellStateAdapter isolates scoped ValueListenable slices per command',
    () {
      final adapter = ShellStateAdapter();
      addTearDown(adapter.dispose);

      var headerTicks = 0, sidebarTicks = 0, composerTicks = 0;
      var bannerTicks = 0, chromeTicks = 0;
      adapter.headerSlice.addListener(() => headerTicks++);
      adapter.sidebarSlice.addListener(() => sidebarTicks++);
      adapter.composerSlice.addListener(() => composerTicks++);
      adapter.bannerSlice.addListener(() => bannerTicks++);
      adapter.chromeSlice.addListener(() => chromeTicks++);

      adapter.setSidebarFilter('rust');
      expect(sidebarTicks, 1);
      expect(headerTicks, 0);
      expect(composerTicks, 0);
      expect(bannerTicks, 0);
      expect(chromeTicks, 0);

      // Repeating the same filter is a no-op delta (changedSlices == 0).
      final noop = adapter.setSidebarFilter('rust');
      expect(noop.changedSlices, 0);
      expect(sidebarTicks, 1);

      adapter.setChromePanel(settingsOpen: true, settingsTab: 'appearance');
      expect(chromeTicks, 1);
      expect(sidebarTicks, 1);
      expect(composerTicks, 0);

      adapter.setDiagnostic(
        scope: 'settings',
        rawError: 'Bad state: diag.provider.auth_failed: reason=bad_key',
      );
      expect(bannerTicks, 1);
      expect(
        adapter.current.banner.settingsDiagnostic?.key,
        'diag.provider.auth_failed',
      );
      expect(adapter.current.banner.settingsDiagnostic?.reason, 'bad_key');
      expect(adapter.current.banner.activeDiagnostic, isNull);
      expect(sidebarTicks, 1);
    },
  );

  test('ShellStateAdapter projects sidebar filters, pinned items, runs, and composer readiness', () {
    final adapter = ShellStateAdapter();
    addTearDown(adapter.dispose);

    adapter.syncCatalog(
      providers: <EngineProvider>[_provider('openai')],
      assistants: <EngineAssistant>[
        _assistant('a1', name: 'Rustacean', badge: 'RS'),
        _assistant('a2', name: 'Writer', badge: 'WR'),
      ],
      defaultModels: const DefaultModelsConfig(),
    );
    adapter.syncThreads(
      threads: <EngineThread>[
        _thread('t1', title: 'Rust FFI', pinned: true),
        _thread('t2', title: 'Weekly Notes', topic: 'planning'),
      ],
      activeThreadId: 't1',
      pinnedNodes: <EngineNode>[
        const EngineNode(
          id: 'n1',
          threadId: 't1',
          role: 'assistant',
          content: 'Rust reducer snapshot',
          createdAtMs: 1,
        ),
        const EngineNode(
          id: 'n2',
          threadId: 't1',
          role: 'assistant',
          content: 'Grocery checklist',
          createdAtMs: 2,
        ),
      ],
      loadedNodesSpendMicros: 4200,
    );
    adapter.setBootState(BootState.ready);
    adapter.setModelCapabilities(
      providerId: 'openai',
      modelId: 'gpt-4o',
      contextLimit: 128000,
      supportsVision: true,
      supportsTools: true,
      supportsThinking: true,
    );
    adapter.syncRuns(
      runs: <EngineAgentRun>[
        const EngineAgentRun(
          id: 'r1',
          threadId: 't1',
          mode: 'act',
          status: 'running',
          stepIndex: 1,
          maxSteps: 8,
          unattendedPolicy: 'pause_and_notify',
          lastHeartbeatMs: 10,
          costMicros: 0,
          createdAtMs: 1,
          updatedAtMs: 10,
        ),
        const EngineAgentRun(
          id: 'r2',
          threadId: 't2',
          mode: 'act',
          status: 'running',
          stepIndex: 1,
          maxSteps: 8,
          unattendedPolicy: 'pause_and_notify',
          lastHeartbeatMs: 10,
          costMicros: 0,
          createdAtMs: 1,
          updatedAtMs: 10,
        ),
        const EngineAgentRun(
          id: 'r3',
          threadId: 't2',
          parentRunId: 'r2',
          mode: 'act',
          status: 'running',
          stepIndex: 1,
          maxSteps: 8,
          unattendedPolicy: 'pause_and_notify',
          lastHeartbeatMs: 10,
          costMicros: 0,
          createdAtMs: 1,
          updatedAtMs: 10,
        ),
      ],
      pendingStartThreadIds: const <String>[],
      unreadDoneThreadIds: const <String>['t2'],
      pendingSteeringCount: 2,
      eventStreamDisconnected: false,
    );

    expect(adapter.current.activeThreadSpendMicros, 4200);
    expect(adapter.current.banner.isActiveThreadStreaming, isTrue);
    expect(adapter.current.banner.backgroundStreamingCount, 1);
    expect(adapter.current.banner.activeRunCount, 3);
    expect(adapter.current.composer.canSubmit, isTrue);
    expect(adapter.current.composer.supportsVision, isTrue);
    expect(adapter.current.composer.activeContextLimit, 128000);
    expect(adapter.current.composer.pendingSteeringCount, 2);

    adapter.setSidebarFilter('rust');
    expect(adapter.current.sidebar.filteredThreadIds, <String>['t1']);
    expect(adapter.current.sidebar.pinnedThreadIds, <String>['t1']);
    expect(adapter.current.sidebar.filteredPinnedNodeIds, <String>['n1']);
    expect(adapter.current.sidebar.filteredAssistantIds, <String>['a1']);
  });

  test('FolioController synchronizes shell slices with Rust ShellReducer on bootstrap', () async {
    final gw = RecordingStubGateway(seedConnectedOpenAi: true);
    final t1 = gw.seedThread(title: 'Alpha', updatedAtMs: 20);
    gw.seedThread(title: 'Beta', updatedAtMs: 10);
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(() async {
      ctrl.dispose();
      await gw.shutdown();
    });

    await ctrl.lifecycleController.bootstrap('/tmp/shell_reducer_test');
    expect(ctrl.shellState.isNativeAttached, isTrue);
    expect(ctrl.shellState.current.activeThreadId, t1.id);
    expect(ctrl.shellState.current.hasConfiguredProvider, isTrue);
    expect(ctrl.filteredThreads.length, 2);

    ctrl.setSidebarFilter('beta');
    expect(ctrl.filteredThreads.map((t) => t.title).toList(), <String>['Beta']);

    ctrl.setSidebarFilter('');
    expect(ctrl.filteredThreads.length, 2);
  });
}
