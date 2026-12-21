import 'dart:convert';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';

import '../fixtures/provider_presets_fixture.dart';
import 'fake_context.dart';
import 'recording_stub_gateway.dart';
import 'stub_query_defaults.dart';

export 'fake_context.dart' show scheduleSimulatedReply;

Future<List<T>> _empty<T>(RecordingStubGateway gw, String m) =>
    gw.gated<List<T>>(m, () => const []);
Future<T> _val<T>(RecordingStubGateway gw, String m, T v) =>
    gw.gated<T>(m, () => v);

final Map<String, Object? Function(RecordingStubGateway, String)> _kDefaults = {
  'listProjects': _empty<EngineProject>,
  'loadBootSnapshot': (g, m) => _val<EngineBootSnapshot?>(g, m, null),
  'listAgentRuns': _empty<EngineAgentRun>,
  'listUnreadDoneSummary': _empty<EngineUnreadDoneEntry>,
  'listPendingSteering': _empty<EngineSteeringMessage>,
  'listBackgroundTasks': _empty<EngineBackgroundTask>,
  'listCheckpoints': _empty<EngineCheckpoint>,
  'getCheckpointBlob': (g, m) => _val<Uint8List?>(g, m, null),
  'listThreadGrounding': _empty<EngineGroundingSource>,
  'listExcludedNodes': _empty<String>,
  'listChatFiles': _empty<EngineChatFile>,
  'listAppSkills': _empty<EngineSkillIndex>,
  'discoverWorkspaceSkills': _empty<EngineSkillIndex>,
  'listStorageFiles': _empty<EngineStorageFileEntry>,
  'listMemoryEntries': _empty<EngineMemoryEntry>,
  'listCronJobs': _empty<EngineCronJob>,
  'pendingToolApprovals': _empty<BistreEvent>,
  'getWalletUsageByPurpose': _empty<EnginePurposeUsage>,
  'getWalletSpendBreakdown': (g, m) =>
      _val(g, m, EngineWalletSpendBreakdown.empty),
  'synthesizeSpeech': _empty<int>,
  'fetchProviderModels': (g, m) => _val(g, m, kDefaultModels),
  'lookupModelCatalogInfo': (g, m) =>
      _val<EngineModelCatalogInfo?>(g, m, kDefaultCatalogInfo),
  'modelContextTokens': (g, m) => _val<int?>(g, m, 128000),
  'powerGuardStatus': (g, m) => _val(g, m, const EnginePowerGuardStatus()),
  'checkForUpdates': (g, m) => _val(g, m, kDefaultUpdateCheck),
  'getWalletDailySpendMicros': (g, m) => _val(g, m, 0),
  'notifyPowerEvent': (g, m) => _val(g, m, 0),
  'cleanUnusedStorageFiles': (g, m) => _val(g, m, 0),
  'exportChatsZip': (g, m) => _val(g, m, 0),
  'importThreadsJson': (g, m) => _val(g, m, 1),
  'importChatsZip': (g, m) => _val(g, m, 1),
  'cancelActiveRun': (g, m) => _val(g, m, false),
  'retryRunNow': (g, m) => _val(g, m, false),
  'dataWipePending': (g, m) => _val(g, m, false),
  'hasMcpToken': (g, m) => _val(g, m, false),
  'killBackgroundTask': (g, m) => _val(g, m, false),
  'cancelDataWipe': (g, m) => _val(g, m, false),
  'respondToolApproval': (g, m) => _val(g, m, true),
  'respondHostAction': (g, m) => _val(g, m, true),
  'deleteStorageFile': (g, m) => _val(g, m, true),
  'exportSettingsJson': (g, m) => _val(g, m, '{}'),
  'getDiagnosticLog': (g, m) => _val(g, m, ''),
  'loadSkillBody': (g, m) => _val(g, m, ''),
  'installStagedUpdate': (g, m) => _val(g, m, ''),
  'transcribeDictationAudio': (g, m) => _val(g, m, 'transcribed audio'),
  'rewindCheckpoint': (g, m) => _val(g, m, 'rewound.txt'),
  'startLiveVoiceSession': (g, m) => _val(g, m, 'live_stub_1'),
  'askSideQuestion': (g, m) => _val(g, m, 'Side answer'),
  'draftNextMessage': (g, m) => _val(g, m, 'Drafted message'),
};

/// Default typed responses for [RecordingStubGateway.noSuchMethod].
Object? dispatchStubDefault(RecordingStubGateway gw, String name, StubCall c) {
  if (_kDefaults[name] case final fn?) return fn(gw, name);
  Future<T> g<T>(T Function() fn) => gw.gated<T>(name, fn);
  String s(int i) => c.arg(i)! as String;
  return switch (name) {
    'subscribeEvents' => gw.eventStream,
    'dialectDescriptors' => kTestDialectDescriptors,
    'providerPresets' => kTestProviderPresets,
    'defaultTitlePrompt' => kTestDefaultTitlePrompt,
    'resolveProviderEndpoint' => resolveTestEndpoint(s(0), s(1)),
    'init' || 'getHealth' => g(() => testHealth(gw)),
    'getStorageStats' => g(() => testStorageStats(gw)),
    'loadSettings' ||
    'resetUserSettings' ||
    'importSettingsJson' => g(() => gw.settings),
    'saveSettings' => g(() => gw.settings = c.arg(0)! as EngineSettings),
    'getKvMeta' => g<String?>(() => gw.kvMeta[s(0)]),
    'setKvMeta' => g<void>(() => gw.kvMeta[s(0)] = s(1)),
    'listProviders' => g(() => List<EngineProvider>.unmodifiable(gw.providers)),
    'createProvider' => g(() => _createProvider(gw, c)),
    'updateProvider' => g(() => _updateProvider(gw, c)),
    'setProviderApiKey' => g(() => _setApiKey(gw, c, has: true)),
    'clearProviderApiKey' => g(() => _setApiKey(gw, c, has: false)),
    'getProviderApiKeys' => g(
      () => gw.providers.any((p) => p.id == c.arg(0) && p.hasApiKey)
          ? const <String>['sk-test-primary-key']
          : const <String>[],
    ),
    'deleteProvider' => g<void>(
      () => gw.providers.removeWhere((p) => p.id == c.arg(0)),
    ),
    'listAssistants' => g(
      () => List<EngineAssistant>.unmodifiable(gw.assistants),
    ),
    'listPromptTemplates' => g(() => _listPromptTemplates(gw, c)),
    'savePromptTemplate' => g(() => _savePromptTemplate(gw, c)),
    'deletePromptTemplate' => g<void>(
      () => gw.promptTemplates.removeWhere((p) => p.id == s(0)),
    ),
    'setPromptTemplateHidden' => g(() => _setPromptHidden(gw, c)),
    'incrementPromptTemplateUsage' => g<void>(() => _bumpPromptUsage(gw, s(0))),
    'exportPromptTemplatesJson' => g(() => _exportPromptsJson(gw)),
    'importPromptTemplatesJson' => g(() => _importPromptsJson(gw, s(0))),
    'listThreads' => g(() => _sortedThreads(gw)),
    'createThread' => g(() => _createThread(gw, c)),
    'updateThread' => g(() => _updateThread(gw, c)),
    'deleteThread' => g<void>(() => _deleteThread(gw, s(0))),
    'moveThreadsToProjectBatch' => g(() => _moveBatch(gw, c)),
    'setThreadsPinnedBatch' => g(() => _pinBatch(gw, c)),
    'deleteThreadsBatch' => g(() => _deleteBatch(gw, c)),
    'listNodes' => g(() => gw.nodesOf(s(0))),
    'listNodesWindow' => g(
      () => windowNodes(
        gw.nodesOf(c.named['threadId']! as String),
        c.named['beforeNodeId'] as String?,
        c.named['limit']! as int,
      ),
    ),
    'listNodesWindowAround' => g(
      () => stubWindowAround(
        gw.nodesOf(c.named['threadId']! as String),
        c.named['anchorNodeId']! as String,
        c.named['before'] as int? ?? 30,
        c.named['after'] as int? ?? 30,
      ),
    ),
    'listThreadSummary' => g(() => stubThreadSummary(gw, s(0))),
    'listPinnedNodes' => g(() => stubPinnedNodes(gw, s(0))),
    'listTreeOutline' => g(() => stubTreeOutline(gw.nodesOf(s(0)))),
    'appendNode' => g(() => _appendNode(gw, c)),
    'deleteNode' => g<void>(
      () => gw.nodes.removeWhere(
        (n) => n.threadId == c.named['threadId'] && n.id == c.named['nodeId'],
      ),
    ),
    'clearThreadMessages' => g<void>(
      () => gw.nodes.removeWhere((n) => n.threadId == c.arg(0)),
    ),
    'sendAndStreamReply' ||
    'sendAndStreamReplyWithAttachments' => g(() => _send(gw, c)),
    'steerActiveRunNow' => g(() => _send(gw, c, key: 'content')),
    'regenerateReply' || 'regenerateReplyGuided' => g(() => _regen(gw, c)),
    'continueTurn' => g(() => _continue(gw, c)),
    'saveDraft' => g<void>(() => gw.drafts[s(0)] = s(1)),
    'loadDraft' => g<String?>(() => gw.drafts[s(0)]),
    'searchNodes' => g(() => stubSearchNodes(gw, c)),
    'contextBreakdown' => g(
      () => estimateFakeBreakdown(
        gw.nodesOf(s(0)),
        s(1),
        c.named['draft'] as String? ?? '',
      ),
    ),
    'getThreadSpendMicros' => g(
      () => gw
          .nodesOf(s(0))
          .fold<int>(0, (sum, n) => sum + (n.usageMeta?.costMicros ?? 0)),
    ),
    'threadHistoryRev' => g(() => gw.nodesOf(s(0)).length),
    'exportThread' => g(() => '# Export (${c.named['format']})'),
    'stageUpdate' ||
    'reinstallUpdate' => g(() => '.bistre-dev/updates/bistre-${c.arg(0)}.zip'),
    'shutdown' => g<void>(gw.closeEvents),
    _ => g<Null>(() => null),
  };
}

String _keyHint(String key) => key.isEmpty
    ? ''
    : '••••${key.substring(key.length > 4 ? key.length - 4 : 0)}';

List<EngineThread> _sortedThreads(RecordingStubGateway gw) =>
    List<EngineThread>.of(gw.threads)..sort(
      (a, b) => a.isPinned != b.isPinned
          ? (a.isPinned ? -1 : 1)
          : b.updatedAtMs.compareTo(a.updatedAtMs),
    );

EngineThread _createThread(RecordingStubGateway gw, StubCall c) {
  final ts = ++gw.clock;
  final t = EngineThread(
    id: 'thread-${gw.threads.length + 1}',
    workspaceId: c.named['projectId'] as String? ?? 'ws-default',
    title: c.arg(0)! as String,
    mode: c.arg(1)! as String,
    topic: c.named['topic'] as String? ?? 'general',
    assistantId: c.named['assistantId'] as String? ?? 'default_assistant',
    createdAtMs: ts,
    updatedAtMs: ts,
  );
  gw.threads.add(t);
  return t;
}

EngineThread _updateThread(RecordingStubGateway gw, StubCall c) {
  final i = gw.threads.indexWhere((t) => t.id == c.named['threadId']);
  final o = gw.threads[i];
  return gw.threads[i] = EngineThread(
    id: o.id,
    workspaceId: o.workspaceId,
    title: c.named['title'] as String? ?? o.title,
    mode: c.named['mode'] as String? ?? o.mode,
    topic: c.named['topic'] as String? ?? o.topic,
    assistantId: c.named['assistantId'] as String? ?? o.assistantId,
    isPinned: c.named['isPinned'] as bool? ?? o.isPinned,
    activeHeadNodeId: o.activeHeadNodeId,
    providerIdOverride: c.named['clearProviderOverride'] == true
        ? null
        : (c.named['providerIdOverride'] as String? ?? o.providerIdOverride),
    modelIdOverride: c.named['clearModelOverride'] == true
        ? null
        : (c.named['modelIdOverride'] as String? ?? o.modelIdOverride),
    systemPromptOverride: c.named['clearSystemPromptOverride'] == true
        ? null
        : (c.named['systemPromptOverride'] as String? ??
              o.systemPromptOverride),
    temperatureMilli: c.named['clearTemperature'] == true
        ? null
        : (c.named['temperatureMilli'] as int? ?? o.temperatureMilli),
    maxOutputTokens: c.named['clearMaxOutputTokens'] == true
        ? null
        : (c.named['maxOutputTokens'] as int? ?? o.maxOutputTokens),
    topPMilli: c.named['clearTopP'] == true
        ? null
        : (c.named['topPMilli'] as int? ?? o.topPMilli),
    createdAtMs: o.createdAtMs,
    updatedAtMs: ++gw.clock,
  );
}

void _deleteThread(RecordingStubGateway gw, String id) {
  gw.threads.removeWhere((t) => t.id == id);
  gw.nodes.removeWhere((n) => n.threadId == id);
  gw.drafts.remove(id);
}

int _moveBatch(RecordingStubGateway gw, StubCall c) {
  final raw = c.arg(1) as String?;
  final target = (raw == null || raw.trim().isEmpty)
      ? 'ws-default'
      : raw.trim();
  return _mapThreads(gw, c, (t) => t.withWorkspace(target));
}

int _pinBatch(RecordingStubGateway gw, StubCall c) => _mapThreads(
  gw,
  c,
  (t) => _updateThread(
    gw,
    StubCall('updateThread', const [], {
      'threadId': t.id,
      'isPinned': c.arg(1)! as bool,
    }),
  ),
);

int _mapThreads(
  RecordingStubGateway gw,
  StubCall c,
  EngineThread Function(EngineThread) fn,
) {
  final unique = (c.arg(0)! as List<Object?>).cast<String>().toSet();
  var count = 0;
  for (var i = 0; i < gw.threads.length; i++) {
    if (!unique.contains(gw.threads[i].id)) continue;
    gw.threads[i] = fn(gw.threads[i]);
    count++;
  }
  return count;
}

int _deleteBatch(RecordingStubGateway gw, StubCall c) {
  var deleted = 0;
  for (final id in (c.arg(0)! as List<Object?>).cast<String>().toSet()) {
    if (gw.threads.any((t) => t.id == id)) {
      _deleteThread(gw, id);
      deleted++;
    }
  }
  return deleted;
}

EngineNode _appendNode(RecordingStubGateway gw, StubCall c) {
  final n = gw.seedNode(
    threadId: c.named['threadId']! as String,
    parentId: c.named['parentId'] as String?,
    role: c.named['role']! as String,
    content: c.named['content']! as String,
  );
  gw.emit(NodeCommittedEvent(n));
  return n;
}

EngineNode _send(
  RecordingStubGateway gw,
  StubCall c, {
  String key = 'userContent',
}) {
  if (!gw.providers.any((p) => p.isReady)) {
    throw StateError('diag.provider.not_configured');
  }
  final tid = c.named['threadId']! as String;
  final user = gw.seedNode(
    threadId: tid,
    parentId: c.named['parentId'] as String?,
    role: 'user',
    content: c.named[key]! as String,
  );
  gw.emit(NodeCommittedEvent(user));
  gw.emitSimulatedReply(tid, user.id);
  return user;
}

String _regen(RecordingStubGateway gw, StubCall c) {
  if (!gw.providers.any((p) => p.isReady)) {
    throw StateError('diag.provider.not_configured');
  }
  return gw.emitSimulatedReply(
    c.named['threadId']! as String,
    c.named['userNodeId']! as String,
  );
}

String _continue(RecordingStubGateway gw, StubCall c) {
  if (!gw.providers.any((p) => p.isReady)) {
    throw StateError('diag.provider.not_configured');
  }
  final id = c.named['assistantNodeId']! as String;
  final n = gw.nodes.firstWhere((x) => x.id == id, orElse: () => gw.nodes.last);
  gw.emitSimulatedReply(c.named['threadId']! as String, n.parentId ?? n.id);
  return id;
}

EngineProvider _createProvider(RecordingStubGateway gw, StubCall c) {
  final ts = ++gw.clock;
  final key = (c.named['apiKey'] as String? ?? '').trim();
  final dialect = c.named['dialect']! as String;
  final baseUrl = c.named['baseUrl']! as String;
  final p = EngineProvider(
    id: 'provider-${gw.providers.length + 1}',
    name: c.named['name']! as String,
    dialect: dialect,
    baseUrl: baseUrl,
    defaultModel: c.named['defaultModel']! as String,
    keyHint: _keyHint(key),
    isLocal: isLoopbackTestUrl(baseUrl),
    requiresApiKey: requiresKeyTestEndpoint(dialect, baseUrl),
    hasApiKey: key.isNotEmpty,
    isEnabled: true,
    isBuiltin: false,
    useServerStateCache: false,
    iconSlug: c.named['iconSlug'] as String? ?? 'custom',
    customIconPath: c.named['customIconPath'] as String? ?? '',
    createdAtMs: ts,
    updatedAtMs: ts,
  );
  return (gw.providers..add(p)).last;
}

EngineProvider _updateProvider(RecordingStubGateway gw, StubCall c) {
  final i = gw.providers.indexWhere((p) => p.id == c.named['providerId']);
  return gw.providers[i] = stubCopyProvider(
    gw.providers[i],
    ++gw.clock,
    name: c.named['name'] as String?,
    baseUrl: c.named['baseUrl'] as String?,
    defaultModel: c.named['defaultModel'] as String?,
    isEnabled: c.named['isEnabled'] as bool?,
    useServerStateCache: c.named['useServerStateCache'] as bool?,
    iconSlug: c.named['iconSlug'] as String?,
    customIconPath: c.named['customIconPath'] as String?,
  );
}

EngineProvider _setApiKey(
  RecordingStubGateway gw,
  StubCall c, {
  required bool has,
}) {
  final id = has ? c.named['providerId']! as String : c.arg(0)! as String;
  final i = gw.providers.indexWhere((p) => p.id == id);
  final key = has ? (c.named['apiKey'] as String? ?? '').trim() : '';
  return gw.providers[i] = stubCopyProvider(
    gw.providers[i],
    ++gw.clock,
    keyHint: has ? _keyHint(key) : '',
    hasApiKey: has && key.isNotEmpty,
  );
}

List<EnginePromptTemplate> _listPromptTemplates(
  RecordingStubGateway gw,
  StubCall c,
) {
  final scope = c.named['scope'] as String?;
  final includeHidden = c.named['includeHidden'] as bool? ?? false;
  return List<EnginePromptTemplate>.unmodifiable(<EnginePromptTemplate>[
    for (final p in gw.promptTemplates)
      if ((scope == null || p.scope == scope) && (includeHidden || !p.isHidden))
        p,
  ]);
}

EnginePromptTemplate _savePromptTemplate(RecordingStubGateway gw, StubCall c) {
  final input = c.arg(0)! as EnginePromptTemplate;
  final now = ++gw.clock;
  final id = input.id.trim().isEmpty
      ? 'prompt-${gw.promptTemplates.length + 1}-$now'
      : input.id.trim();
  final saved = input.copyWith(
    id: id,
    isBuiltin: false,
    createdAtMs: input.createdAtMs > 0 ? input.createdAtMs : now,
    updatedAtMs: now,
  );
  final idx = gw.promptTemplates.indexWhere((p) => p.id == id);
  if (idx >= 0) {
    gw.promptTemplates[idx] = saved;
  } else {
    gw.promptTemplates.insert(0, saved);
  }
  return saved;
}

EnginePromptTemplate _setPromptHidden(RecordingStubGateway gw, StubCall c) {
  final id = c.arg(0)! as String;
  final hidden = c.named['isHidden']! as bool;
  final idx = gw.promptTemplates.indexWhere((p) => p.id == id);
  final updated = gw.promptTemplates[idx].copyWith(
    isHidden: hidden,
    updatedAtMs: ++gw.clock,
  );
  return gw.promptTemplates[idx] = updated;
}

void _bumpPromptUsage(RecordingStubGateway gw, String id) {
  final idx = gw.promptTemplates.indexWhere((p) => p.id == id);
  if (idx < 0) return;
  gw.promptTemplates[idx] = gw.promptTemplates[idx].copyWith(
    usageCount: gw.promptTemplates[idx].usageCount + 1,
    updatedAtMs: ++gw.clock,
  );
}

String _exportPromptsJson(RecordingStubGateway gw) =>
    jsonEncode(<String, Object?>{
      'format_version': 1,
      'prompts': <Object?>[
        for (final p in gw.promptTemplates)
          if (!p.isBuiltin) p.toJson(),
      ],
    });

int _importPromptsJson(RecordingStubGateway gw, String raw) {
  final decoded = jsonDecode(raw);
  final list = decoded is Map<String, Object?>
      ? (decoded['prompts'] as List<Object?>? ?? const <Object?>[])
      : (decoded is List<Object?> ? decoded : const <Object?>[]);
  var count = 0;
  for (final item in list) {
    if (item is Map<String, Object?>) {
      final parsed = EnginePromptTemplate.fromJson(item);
      _savePromptTemplate(
        gw,
        StubCall('savePromptTemplate', <Object?>[parsed], const {}),
      );
      count++;
    }
  }
  return count;
}
