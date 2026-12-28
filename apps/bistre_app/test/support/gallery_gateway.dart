/// Deterministic gallery fixture gateway over [RecordingStubGateway].
library;

import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';

import 'fake_context.dart';
import 'gallery_harness.dart' show kRichReply, kWalPatternReply, kWriteReply;
import 'recording_stub_gateway.dart';

/// Fixed timestamp used by gallery scenes for reproducible relative dates.
DateTime galleryClock() => DateTime(2026, 3, 14, 10, 30);

/// Seeded [RecordingStubGateway] preserving the committed Linux gallery baselines.
class GalleryGateway extends RecordingStubGateway {
  GalleryGateway({required bool connected, bool seedConversation = true}) {
    final nowMs = galleryClock().millisecondsSinceEpoch;
    providers
      ..clear()
      ..addAll(_seedProviders(connected));
    assistants
      ..clear()
      ..addAll(_seedAssistants(connected));
    settings = connected
        ? const EngineSettings(
            theme: 'day',
            activeProviderId: 'openai',
            activeModelId: kTestChatModel,
            otaFeedUrl: 'https://releases.bistre.dev/stable/manifest.json',
          )
        : const EngineSettings(theme: 'day');
    if (connected && seedConversation) _seedConversation(nowMs);
    _registerOverrides();
  }

  final List<EngineProject> projects = <EngineProject>[];
  final Map<String, List<EngineGroundingSource>> grounding =
      <String, List<EngineGroundingSource>>{};
  EngineWorkspaceHooksStatus? workspaceHooks;
  int failInitTimes = 0;
  final List<String> deletedThreadIds = <String>[];

  void addSeedProvider(EngineProvider p) => providers.add(p);
  void addSeedThread(EngineThread t) => threads.insert(0, t);
  void addSeedNode(EngineNode n) => nodes.add(n);

  void seedProject() {
    projects.add(
      const EngineProject(
        id: 'p-novel',
        name: 'Harbor novel',
        folderPath: '/books/harbor-novel',
        instructions: 'Keep the narration in past tense. Lyra never learns the ring\'s origin before chapter 9.',
      ),
    );
    for (final id in const ['t-write', 't-3']) {
      final at = threads.indexWhere((t) => t.id == id);
      if (at >= 0) threads[at] = threads[at].withWorkspace('p-novel');
    }
    workspaceHooks = const EngineWorkspaceHooksStatus(
      hooks: [
        EngineWorkspaceHook(
          event: 'post_tool_use',
          command: 'dart format manuscript/',
          toolFilter: 'edit',
        ),
      ],
      digest: 'gallery',
      approved: false,
    );
  }

  void _registerOverrides() {
    on<EngineBootSnapshot>('initAndLoadBootSnapshot', (_) {
      if (failInitTimes > 0) {
        failInitTimes--;
        throw StateError('diag.storage.unavailable');
      }
      return EngineBootSnapshot(
        health: EngineHealth(
          coreVersion: kTestCoreVersion,
          schemaVersion: 5,
          walModeActive: true,
          threadCount: threads.length,
          nodeCount: nodes.length,
          activeRuns: 0,
          statusKey: 'diag.ok',
        ),
        settings: settings,
        providers: List<EngineProvider>.unmodifiable(providers),
        assistants: List<EngineAssistant>.unmodifiable(assistants),
        threads: List<EngineThread>.unmodifiable(threads),
      );
    });
    on<EngineHealth>('init', (_) {
      if (failInitTimes > 0) {
        failInitTimes--;
        throw StateError('diag.storage.unavailable');
      }
      return EngineHealth(
        coreVersion: kTestCoreVersion,
        schemaVersion: 5,
        walModeActive: true,
        threadCount: threads.length,
        nodeCount: nodes.length,
        activeRuns: 0,
        statusKey: 'diag.ok',
      );
    });
    on<void>('deleteThread', (c) => deletedThreadIds.add(c.arg(0)! as String));
    on<List<EngineNode>>('listNodes', (c) => nodesOf(c.arg(0)! as String));
    on<List<EngineGroundingSource>>(
      'listThreadGrounding',
      (c) => grounding[c.arg(0)! as String] ?? const [],
    );
    on<EngineWorkspaceHooksStatus?>(
      'workspaceHooksStatus',
      (_) => workspaceHooks,
    );
    on<List<EngineProviderModel>>(
      'fetchProviderModels',
      (_) => const [
        EngineProviderModel(
          id: kTestChatModel,
          displayName: kTestChatModelName,
        ),
        EngineProviderModel(
          id: kTestMiniModel,
          displayName: kTestMiniModelName,
        ),
        EngineProviderModel(
          id: kTestReasoningModel,
          displayName: 'Test Reasoning Model',
        ),
      ],
    );
    on<List<String>>('getProviderApiKeys', (_) => const []);
    on<EngineModelCatalogInfo?>('lookupModelCatalogInfo', (_) => null);
    on<int>('getWalletDailySpendMicros', (_) => 1420000);
    on<EngineStorageStats>(
      'getStorageStats',
      (_) => EngineStorageStats(
        dataDir: r'c:\baros4294\bistre\.bistre-dev',
        dbSizeBytes: 348160,
        coreVersion: kTestCoreVersion,
        schemaVersion: 6,
        walModeActive: true,
        threadCount: threads.length,
        nodeCount: 7,
        activeRuns: 1,
      ),
    );
    on<List<EngineAgentRun>>('listAgentRuns', (_) => _kRuns);
    on<EnginePowerGuardStatus>('powerGuardStatus', (_) => _kPowerGuard);
    on<List<EngineMemoryEntry>>('listMemoryEntries', (_) => _kMemories);
    on<List<EngineSkillIndex>>('discoverSkills', (_) => _kSkills);
    on<List<EngineCronJob>>('listCronJobs', (_) => _kCron);
  }

  void _seedConversation(int nowMs) {
    threads.addAll(<EngineThread>[
      EngineThread(
        id: 't-1',
        workspaceId: 'ws',
        title: 'Refactor SQLite WAL actor',
        mode: 'chat',
        assistantId: 'custom_rust',
        isPinned: true,
        temperatureMilli: 400,
        maxOutputTokens: 4096,
        createdAtMs: nowMs - 600000,
        updatedAtMs: nowMs - 60000,
      ),
      EngineThread(
        id: 't-2',
        workspaceId: 'ws',
        title: 'Q4 product roadmap notes',
        mode: 'chat',
        createdAtMs: nowMs - 90000000,
        updatedAtMs: nowMs - 86400000,
      ),
      EngineThread(
        id: 't-3',
        workspaceId: 'ws',
        title: 'Vietnamese & Arabic UI review',
        mode: 'chat',
        createdAtMs: nowMs - 400000000,
        updatedAtMs: nowMs - 345600000,
      ),
      EngineThread(
        id: 't-rich',
        workspaceId: 'ws',
        title: 'Architecture & Benchmark Report',
        mode: 'code',
        createdAtMs: nowMs - 450000000,
        updatedAtMs: nowMs - 400000000,
      ),
      EngineThread(
        id: 't-write',
        workspaceId: 'ws',
        title: 'The Sunken Library',
        mode: 'write',
        createdAtMs: nowMs - 500000000,
        updatedAtMs: nowMs - 450000000,
      ),
    ]);
    nodes.addAll(<EngineNode>[
      EngineNode(
        id: 'n-1',
        threadId: 't-1',
        role: 'user',
        content: 'How should we keep SQLite WAL checkpoints fast without blocking UI reads?',
        createdAtMs: nowMs - 500000,
      ),
      EngineNode(
        id: 'n-2a',
        threadId: 't-1',
        parentId: 'n-1',
        role: 'assistant',
        content: 'Keep one dedicated writer thread behind a bounded channel and open short-lived read connections.',
        createdAtMs: nowMs - 400000,
        providerMetaJson: _meta(
          kTestChatModel,
          'OpenAI',
          'openai',
          312,
          96,
          1420,
        ),
      ),
      EngineNode(
        id: 'n-2b',
        threadId: 't-1',
        parentId: 'n-1',
        role: 'assistant',
        content: kWalPatternReply,
        createdAtMs: nowMs - 300000,
        providerMetaJson: _meta(
          kTestProModel,
          'Google Gemini',
          'gemini',
          418,
          246,
          3180,
          thinking: 'Checking WAL reader starvation edge cases:\n1. Dedicated single-writer thread avoids write-write SQLITE_BUSY.\n2. Dropping short-lived reader handles unblocks wal_checkpoint(TRUNCATE).',
          thinkingMs: 2400,
        ),
      ),
      EngineNode(
        id: 'n-rich-1',
        threadId: 't-rich',
        role: 'user',
        content: 'Summarize Bistre layer footprints with an equation and architecture flow.',
        createdAtMs: nowMs - 440000000,
      ),
      EngineNode(
        id: 'n-rich-2',
        threadId: 't-rich',
        parentId: 'n-rich-1',
        role: 'assistant',
        content: kRichReply,
        createdAtMs: nowMs - 430000000,
        providerMetaJson: _meta(
          kTestChatModel,
          'OpenAI',
          'openai',
          510,
          312,
          2480,
        ),
      ),
      EngineNode(
        id: 'n-write-1',
        threadId: 't-write',
        role: 'user',
        content: '*Avery sets the salt-crusted brass case beside the lantern.* "Rowan left this at the third bollard. Does the inner ring match Lock 7?"',
        createdAtMs: nowMs - 490000000,
      ),
      EngineNode(
        id: 'n-write-2',
        threadId: 't-write',
        parentId: 'n-write-1',
        role: 'assistant',
        content: kWriteReply,
        createdAtMs: nowMs - 480000000,
        providerMetaJson: _meta(
          kTestChatModel,
          'Anthropic',
          'claude',
          690,
          190,
          3900,
        ),
      ),
    ]);
  }
}

String _meta(
  String m,
  String p,
  String icon,
  int i,
  int o,
  int c, {
  String? thinking,
  int? thinkingMs,
}) => jsonEncode({
  'model_id': m,
  'provider_name': p,
  'icon_slug': icon,
  'input_tokens': i,
  'output_tokens': o,
  'cost_micros': c,
  'thinking_text': ?thinking,
  'thinking_duration_ms': ?thinkingMs,
});

List<EngineProvider> _seedProviders(bool c) => <EngineProvider>[
  EngineProvider(
    id: 'openai',
    name: 'OpenAI',
    dialect: 'openai',
    baseUrl: 'https://api.openai.com/v1',
    defaultModel: c ? kTestChatModel : '',
    keyHint: c ? '••••8a4f' : '',
    hasApiKey: c,
    isEnabled: true,
    isBuiltin: true,
    useServerStateCache: false,
    iconSlug: 'openai',
    createdAtMs: 1,
    updatedAtMs: 1,
  ),
  EngineProvider(
    id: 'google_gemini',
    name: 'Google Gemini',
    dialect: 'gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
    defaultModel: c ? kTestProModel : '',
    keyHint: c ? '••••9c2d' : '',
    hasApiKey: c,
    isEnabled: true,
    isBuiltin: true,
    useServerStateCache: false,
    iconSlug: 'gemini',
    createdAtMs: 2,
    updatedAtMs: 2,
  ),
  const EngineProvider(
    id: 'anthropic',
    name: 'Anthropic',
    dialect: 'anthropic',
    baseUrl: 'https://api.anthropic.com/v1',
    defaultModel: kTestChatModel,
    keyHint: '',
    hasApiKey: false,
    isEnabled: true,
    isBuiltin: true,
    useServerStateCache: false,
    iconSlug: 'claude',
    createdAtMs: 3,
    updatedAtMs: 3,
  ),
  if (c)
    const EngineProvider(
      id: 'deepseek',
      name: 'DeepSeek',
      dialect: 'custom_openai',
      baseUrl: 'https://api.deepseek.com/v1',
      defaultModel: kTestReasoningModel,
      keyHint: '••••ds01',
      hasApiKey: true,
      isEnabled: true,
      isBuiltin: false,
      useServerStateCache: false,
      iconSlug: 'deepseek',
      createdAtMs: 4,
      updatedAtMs: 4,
    ),
];

List<EngineAssistant> _seedAssistants(bool c) => <EngineAssistant>[
  const EngineAssistant(
    id: 'default_assistant',
    name: 'Default',
    roleSubtitle: 'General local-first assistant',
    systemPrompt: '',
    defaultMode: 'chat',
    badgeCode: 'DF',
    isBuiltin: true,
    createdAtMs: 1,
  ),
  if (c)
    const EngineAssistant(
      id: 'custom_rust',
      name: 'Rust Architect',
      roleSubtitle: 'Systems architecture & perf review',
      systemPrompt: 'Review Rust and Dart changes with strict soundness and zero-allocation discipline.',
      defaultMode: 'chat',
      badgeCode: 'RA',
      iconSlug: 'claude',
      defaultProviderId: 'openai',
      defaultModelId: kTestChatModel,
      temperatureMilli: 300,
      maxOutputTokens: 4096,
      isBuiltin: false,
      createdAtMs: 2,
    ),
];

const _kRuns = [
  EngineAgentRun(
    id: 'run-1',
    threadId: 't-code',
    mode: 'code',
    status: EngineRunStatus.running,
    stepIndex: 3,
    maxSteps: 24,
    unattendedPolicy: 'pause_and_notify',
    lastHeartbeatMs: 1700000000000,
    costMicros: 14200,
    createdAtMs: 1700000000000,
    updatedAtMs: 1700000005000,
  ),
];
const _kPowerGuard = EnginePowerGuardStatus(
  keepAwakeActive: true,
  daemonConnected: true,
  sleepPreventedReason: 'Active agent run',
  activeRunCount: 1,
);
const _kMemories = [
  EngineMemoryEntry(
    id: 'mem-1',
    scope: 'global',
    scopeId: 'default',
    key: 'style',
    content: 'Prefer concise Rust solutions with zero unwrap calls.',
    pinned: true,
  ),
];
const _kSkills = [
  EngineSkillIndex(
    name: 'fullstack-architect',
    description: 'Layer boundaries, UI craft, and engineering gates.',
    path: '.agents/skills/fullstack-architect/SKILL.md',
  ),
];
const _kCron = [
  EngineCronJob(
    id: 'cron-1',
    name: 'Morning codebase digest',
    scheduleExpr: '0 9 * * *',
    prompt: 'Summarize overnight commits and open issues.',
  ),
];

/// Seeds additional third-party providers for gallery provider-list captures.
void seedExtraGalleryProviders(GalleryGateway gw) {
  const extras =
      <(String, String, String, String, String, String, String, int)>[
        (
          'openrouter',
          'OpenRouter',
          'openrouter',
          'https://openrouter.ai/api/v1',
          kTestChatModel,
          '••••or01',
          'openrouter',
          5,
        ),
        (
          'ollama',
          'Ollama Local',
          'custom_openai',
          'http://127.0.0.1:11434/v1',
          kTestLocalModel,
          '',
          'ollama',
          6,
        ),
        (
          'mistral',
          'Mistral',
          'custom_openai',
          'https://api.mistral.ai/v1',
          kTestMiniModel,
          '••••ms02',
          'mistral',
          7,
        ),
      ];
  for (final (id, name, dialect, url, model, hint, icon, ts) in extras) {
    if (gw.providers.any((e) => e.id == id)) continue;
    gw.addSeedProvider(
      EngineProvider(
        id: id,
        name: name,
        dialect: dialect,
        baseUrl: url,
        defaultModel: model,
        keyHint: hint,
        hasApiKey: hint.isNotEmpty,
        isEnabled: true,
        isBuiltin: false,
        useServerStateCache: false,
        iconSlug: icon,
        createdAtMs: ts,
        updatedAtMs: ts,
      ),
    );
  }
}
