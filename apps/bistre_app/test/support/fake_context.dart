import 'dart:async';
import 'dart:convert';

import 'package:bistre_app/bridge/bistre_engine.dart';

import 'recording_stub_gateway.dart';

/// Timeless synthetic version fixtures shared across Flutter tests and goldens.
const String kTestCoreVersion = '0.0.0-dev';
const String kTestNextVersion = '0.0.0-next';
const int kTestSchemaVersion = 15;
const String kTestDefaultTitlePrompt =
    'Write a short title for this conversation.';

/// Timeless synthetic model fixture identifiers shared across Flutter tests.
const String kTestChatModel = 'test-chat-model';
const String kTestChatModelName = 'Test Chat Model';
const String kTestMiniModel = 'test-chat-mini';
const String kTestMiniModelName = 'Test Chat Mini';
const String kTestReasoningModel = 'test-reasoning-model';
const String kTestTtsModel = 'test-tts-model';
const String kTestProModel = 'test-pro-model';
const String kTestLocalModel = 'test-local-model';

const List<EngineDialectDescriptor> kTestDialectDescriptors = [
  EngineDialectDescriptor(
    id: 'openai',
    defaultBaseUrl: 'https://api.openai.com/v1',
    endpointPath: '/responses',
    requiresApiKey: true,
  ),
  EngineDialectDescriptor(
    id: 'google_gemini',
    defaultBaseUrl: 'https://generativelanguage.googleapis.com',
    endpointPath: '/v1beta/interactions',
    requiresApiKey: true,
  ),
  EngineDialectDescriptor(
    id: 'anthropic',
    defaultBaseUrl: 'https://api.anthropic.com/v1',
    endpointPath: '/messages',
    requiresApiKey: true,
  ),
  EngineDialectDescriptor(
    id: 'custom_openai',
    defaultBaseUrl: 'http://127.0.0.1:11434/v1',
    endpointPath: '/chat/completions',
    requiresApiKey: false,
  ),
];

/// Built-in starter providers matching `bistre-storage` (`schema.rs`).
List<EngineProvider> starterProviders({bool seedConnectedOpenAi = false}) {
  EngineProvider p(
    String id,
    String name,
    String dialect,
    String url,
    String icon,
    int ts, {
    bool connected = false,
  }) => EngineProvider(
    id: id,
    name: name,
    dialect: dialect,
    baseUrl: url,
    defaultModel: connected ? kTestChatModel : '',
    keyHint: connected ? '••••4242' : '',
    hasApiKey: connected,
    isEnabled: true,
    isBuiltin: true,
    useServerStateCache: false,
    iconSlug: icon,
    createdAtMs: ts,
    updatedAtMs: ts,
  );
  return <EngineProvider>[
    p(
      'openai',
      'OpenAI',
      'openai',
      'https://api.openai.com/v1',
      'openai',
      1,
      connected: seedConnectedOpenAi,
    ),
    p(
      'google_gemini',
      'Google Gemini',
      'google_gemini',
      'https://generativelanguage.googleapis.com',
      'gemini',
      2,
    ),
    p(
      'anthropic',
      'Anthropic',
      'anthropic',
      'https://api.anthropic.com/v1',
      'claude',
      3,
    ),
    p(
      'openrouter',
      'OpenRouter',
      'custom_openai',
      'https://openrouter.ai/api/v1',
      'openrouter',
      4,
    ),
  ];
}

const EngineAssistant kDefaultAssistant = EngineAssistant(
  id: 'default_assistant',
  name: 'Default',
  roleSubtitle: '',
  systemPrompt: '',
  defaultMode: 'chat',
  badgeCode: 'DF',
  isBuiltin: true,
  createdAtMs: 1,
);

const List<EngineProviderModel> kDefaultModels = [
  EngineProviderModel(id: kTestChatModel, displayName: kTestChatModelName),
  EngineProviderModel(
    id: kTestReasoningModel,
    displayName: kTestReasoningModel,
  ),
];

const EngineModelCatalogInfo kDefaultCatalogInfo = EngineModelCatalogInfo(
  contextWindow: 1048576,
  maxOutputTokens: 65536,
  inputPerMtokMicros: 300000,
  outputPerMtokMicros: 2500000,
  cachedInputPerMtokMicros: 75000,
  cacheWritePerMtokMicros: 18750,
  cacheWrite1hPerMtokMicros: 1250000,
  reasoning: true,
);

const EngineUpdateCheck kDefaultUpdateCheck = EngineUpdateCheck(
  currentVersion: kTestCoreVersion,
  latestVersion: kTestNextVersion,
  updateAvailable: true,
  track: 'track_b',
  ownershipMode: 'self_managed',
  signatureVerified: true,
  activeRunsBlocking: false,
  releaseNotes: 'Bug fixes and performance improvements.',
  downloadUrl: 'https://example.invalid/bistre-$kTestNextVersion.zip',
  sha256Hex: '0000',
  downloadSizeBytes: 12400000,
  checkedAtMs: 1700000000000,
);

/// Test fake of core's context breakdown: ~4 chars/token over leaf ancestry.
EngineContextBreakdown estimateFakeBreakdown(
  List<EngineNode> nodes,
  String leafNodeId,
  String draft,
) {
  final byId = <String, EngineNode>{for (final n in nodes) n.id: n};
  var chars = 0;
  var turns = 0;
  for (
    var n = byId[leafNodeId], hops = 0;
    n != null && hops <= nodes.length;
    n = n.parentId == null ? null : byId[n.parentId!], hops++
  ) {
    chars += n.content.length;
    turns++;
  }
  final hist = (chars + 3) ~/ 4;
  final draftToks = (draft.trim().length + 3) ~/ 4;
  return EngineContextBreakdown(
    categories: [
      EngineContextCategory(kind: 'messages', tokens: hist, count: turns),
      if (draftToks > 0)
        EngineContextCategory(kind: 'draft', tokens: draftToks),
    ],
    totalSent: hist + draftToks,
    limitTokens: 128000,
    reserveTokens: 19200,
  );
}

List<EngineNode> windowNodes(List<EngineNode> t, String? before, int limit) {
  var end = t.length;
  if (before != null) {
    end = t.indexWhere((n) => n.id == before);
    if (end < 0) throw StateError('diag.storage.not_found');
  }
  final cap = limit.clamp(1, 500);
  return t.sublist(end > cap ? end - cap : 0, end);
}

EngineResolvedEndpoint resolveTestEndpoint(String dialect, String baseUrl) {
  final d = kTestDialectDescriptors.firstWhere(
    (x) => x.id == dialect,
    orElse: () => kTestDialectDescriptors.last,
  );
  final raw = baseUrl.trim().isEmpty ? d.defaultBaseUrl : baseUrl.trim();
  final base = raw.endsWith('/') ? raw.substring(0, raw.length - 1) : raw;
  return EngineResolvedEndpoint(
    chatUrl: '$base${d.endpointPath}',
    modelsUrl: '$base${d.id == 'google_gemini' ? '/v1beta/models' : '/models'}',
  );
}

String scheduleSimulatedReply(
  RecordingStubGateway gw,
  int seq,
  String threadId,
  String parentId,
) {
  final id = 'reply-$seq';
  final body = 'Reply draft #$seq\n\n```rust\nfn main() {}\n```';
  scheduleMicrotask(() {
    final node = EngineNode(
      id: id,
      threadId: threadId,
      parentId: parentId,
      role: 'assistant',
      content: body,
      createdAtMs: ++gw.clock,
      providerMetaJson: jsonEncode({
        'model_id': kTestChatModel,
        'provider_name': 'OpenAI',
        'icon_slug': 'openai',
        'input_tokens': 140,
        'output_tokens': 48,
        'cost_micros': 1250,
      }),
    );
    gw.nodes.add(node);
    try {
      gw
        ..emit(RunStartedEvent(threadId: threadId, nodeId: id))
        ..emit(DeltaBatchEvent(threadId: threadId, nodeId: id, textDelta: body))
        ..emit(NodeCommittedEvent(node))
        ..emit(
          RunFinishedEvent(threadId: threadId, nodeId: id, cancelled: false),
        );
    } on StateError {
      // Event stream already closed by test teardown.
    }
  });
  return id;
}

EngineHealth testHealth(RecordingStubGateway gw) => EngineHealth(
  coreVersion: kTestCoreVersion,
  schemaVersion: kTestSchemaVersion,
  walModeActive: true,
  threadCount: gw.threads.length,
  nodeCount: gw.nodes.length,
  activeRuns: 0,
  statusKey: 'diag.ok',
);

EngineStorageStats testStorageStats(RecordingStubGateway gw) =>
    EngineStorageStats(
      dataDir: '.bistre-dev',
      dbSizeBytes: 65536,
      coreVersion: kTestCoreVersion,
      schemaVersion: kTestSchemaVersion,
      walModeActive: true,
      threadCount: gw.threads.length,
      nodeCount: gw.nodes.length,
      activeRuns: 0,
    );
