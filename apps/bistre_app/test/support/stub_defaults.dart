import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';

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
  return switch (name) {
    'subscribeEvents' => gw.eventStream,
    'dialectDescriptors' => kTestDialectDescriptors,
    'defaultTitlePrompt' => kTestDefaultTitlePrompt,
    'resolveProviderEndpoint' => resolveTestEndpoint(
      c.arg(0)! as String,
      c.arg(1)! as String,
    ),
    'init' || 'getHealth' => gw.gated(name, () => testHealth(gw)),
    'getStorageStats' => gw.gated(name, () => testStorageStats(gw)),
    'loadSettings' ||
    'resetUserSettings' ||
    'importSettingsJson' => gw.gated(name, () => gw.settings),
    'saveSettings' => gw.gated(
      name,
      () => gw.settings = c.arg(0)! as EngineSettings,
    ),
    'getKvMeta' => gw.gated<String?>(
      name,
      () => gw.kvMeta[c.arg(0)! as String],
    ),
    'setKvMeta' => gw.gated<void>(
      name,
      () => gw.kvMeta[c.arg(0)! as String] = c.arg(1)! as String,
    ),
    'listProviders' => gw.gated(
      name,
      () => List<EngineProvider>.unmodifiable(gw.providers),
    ),
    'createProvider' => gw.gated(name, () => _createProvider(gw, c)),
    'updateProvider' => gw.gated(name, () => _updateProvider(gw, c)),
    'setProviderApiKey' => gw.gated(name, () => _setApiKey(gw, c, has: true)),
    'clearProviderApiKey' => gw.gated(
      name,
      () => _setApiKey(gw, c, has: false),
    ),
    'getProviderApiKeys' => gw.gated(
      name,
      () => gw.providers.any((p) => p.id == c.arg(0) && p.hasApiKey)
          ? const <String>['sk-test-primary-key']
          : const <String>[],
    ),
    'deleteProvider' => gw.gated<void>(
      name,
      () => gw.providers.removeWhere((p) => p.id == c.arg(0)),
    ),
    'listAssistants' => gw.gated(
      name,
      () => List<EngineAssistant>.unmodifiable(gw.assistants),
    ),
    'listThreads' => gw.gated(name, () => _sortedThreads(gw)),
    'createThread' => gw.gated(name, () => _createThread(gw, c)),
    'updateThread' => gw.gated(name, () => _updateThread(gw, c)),
    'deleteThread' => gw.gated<void>(
      name,
      () => _deleteThread(gw, c.arg(0)! as String),
    ),
    'moveThreadsToProjectBatch' => gw.gated<int>(
      name,
      () => _moveThreadsToProjectBatch(
        gw,
        (c.arg(0)! as List<Object?>).cast<String>(),
        c.arg(1) as String?,
      ),
    ),
    'setThreadsPinnedBatch' => gw.gated<int>(
      name,
      () => _setThreadsPinnedBatch(
        gw,
        (c.arg(0)! as List<Object?>).cast<String>(),
        c.arg(1)! as bool,
      ),
    ),
    'deleteThreadsBatch' => gw.gated<int>(
      name,
      () =>
          _deleteThreadsBatch(gw, (c.arg(0)! as List<Object?>).cast<String>()),
    ),
    'listNodes' => gw.gated(name, () => gw.nodesOf(c.arg(0)! as String)),
    'listNodesWindow' => gw.gated(
      name,
      () => windowNodes(
        gw.nodesOf(c.named['threadId']! as String),
        c.named['beforeNodeId'] as String?,
        c.named['limit']! as int,
      ),
    ),
    'listNodesWindowAround' => gw.gated(
      name,
      () => stubWindowAround(
        gw.nodesOf(c.named['threadId']! as String),
        c.named['anchorNodeId']! as String,
        c.named['before'] as int? ?? 30,
        c.named['after'] as int? ?? 30,
      ),
    ),
    'listThreadSummary' => gw.gated(
      name,
      () => stubThreadSummary(gw, c.arg(0)! as String),
    ),
    'listPinnedNodes' => gw.gated(
      name,
      () => stubPinnedNodes(gw, c.arg(0)! as String),
    ),
    'listTreeOutline' => gw.gated(
      name,
      () => stubTreeOutline(gw.nodesOf(c.arg(0)! as String)),
    ),
    'appendNode' => gw.gated(name, () => _appendNode(gw, c)),
    'deleteNode' => gw.gated<void>(
      name,
      () => gw.nodes.removeWhere(
        (n) => n.threadId == c.named['threadId'] && n.id == c.named['nodeId'],
      ),
    ),
    'clearThreadMessages' => gw.gated<void>(
      name,
      () => gw.nodes.removeWhere((n) => n.threadId == c.arg(0)),
    ),
    'sendAndStreamReply' ||
    'sendAndStreamReplyWithAttachments' => gw.gated(name, () => _send(gw, c)),
    'steerActiveRunNow' => gw.gated(name, () => _send(gw, c, key: 'content')),
    'regenerateReply' ||
    'regenerateReplyGuided' => gw.gated(name, () => _regen(gw, c)),
    'continueTurn' => gw.gated(name, () => _continue(gw, c)),
    'saveDraft' => gw.gated<void>(
      name,
      () => gw.drafts[c.arg(0)! as String] = c.arg(1)! as String,
    ),
    'loadDraft' => gw.gated<String?>(
      name,
      () => gw.drafts[c.arg(0)! as String],
    ),
    'searchNodes' => gw.gated(name, () => stubSearchNodes(gw, c)),
    'contextBreakdown' => gw.gated(
      name,
      () => estimateFakeBreakdown(
        gw.nodesOf(c.arg(0)! as String),
        c.arg(1)! as String,
        c.named['draft'] as String? ?? '',
      ),
    ),
    'getThreadSpendMicros' => gw.gated(
      name,
      () => gw
          .nodesOf(c.arg(0)! as String)
          .fold<int>(0, (s, n) => s + (n.usageMeta?.costMicros ?? 0)),
    ),
    'threadHistoryRev' => gw.gated(
      name,
      () => gw.nodesOf(c.arg(0)! as String).length,
    ),
    'exportThread' => gw.gated(name, () => '# Export (${c.named['format']})'),
    'stageUpdate' || 'reinstallUpdate' => gw.gated(
      name,
      () => '.bistre-dev/updates/bistre-${c.arg(0)}.zip',
    ),
    'shutdown' => gw.gated<void>(name, gw.closeEvents),
    _ => gw.gated<Null>(name, () => null),
  };
}

String _keyHint(String key) => key.isEmpty
    ? ''
    : '••••${key.substring(key.length > 4 ? key.length - 4 : 0)}';

EngineProvider _copyProvider(
  EngineProvider o,
  int ts, {
  String? name,
  String? baseUrl,
  String? defaultModel,
  String? keyHint,
  bool? hasApiKey,
  bool? isEnabled,
  bool? useServerStateCache,
  String? iconSlug,
  String? customIconPath,
}) => EngineProvider(
  id: o.id,
  name: name ?? o.name,
  dialect: o.dialect,
  baseUrl: baseUrl ?? o.baseUrl,
  defaultModel: defaultModel ?? o.defaultModel,
  keyHint: keyHint ?? o.keyHint,
  hasApiKey: hasApiKey ?? o.hasApiKey,
  isEnabled: isEnabled ?? o.isEnabled,
  isBuiltin: o.isBuiltin,
  useServerStateCache: useServerStateCache ?? o.useServerStateCache,
  iconSlug: iconSlug ?? o.iconSlug,
  customIconPath: customIconPath ?? o.customIconPath,
  createdAtMs: o.createdAtMs,
  updatedAtMs: ts,
);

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

int _moveThreadsToProjectBatch(
  RecordingStubGateway gw,
  List<String> ids,
  String? projectId,
) {
  final target = (projectId == null || projectId.trim().isEmpty)
      ? 'ws-default'
      : projectId.trim();
  return _mapThreads(gw, ids, (t) => t.withWorkspace(target));
}

int _setThreadsPinnedBatch(
  RecordingStubGateway gw,
  List<String> ids,
  bool isPinned,
) => _mapThreads(
  gw,
  ids,
  (t) => EngineThread(
    id: t.id,
    workspaceId: t.workspaceId,
    title: t.title,
    mode: t.mode,
    topic: t.topic,
    assistantId: t.assistantId,
    isPinned: isPinned,
    activeHeadNodeId: t.activeHeadNodeId,
    providerIdOverride: t.providerIdOverride,
    modelIdOverride: t.modelIdOverride,
    systemPromptOverride: t.systemPromptOverride,
    temperatureMilli: t.temperatureMilli,
    maxOutputTokens: t.maxOutputTokens,
    topPMilli: t.topPMilli,
    createdAtMs: t.createdAtMs,
    updatedAtMs: ++gw.clock,
  ),
);

int _mapThreads(
  RecordingStubGateway gw,
  List<String> ids,
  EngineThread Function(EngineThread) fn,
) {
  final unique = ids.toSet();
  var count = 0;
  for (var i = 0; i < gw.threads.length; i++) {
    if (!unique.contains(gw.threads[i].id)) continue;
    gw.threads[i] = fn(gw.threads[i]);
    count++;
  }
  return count;
}

int _deleteThreadsBatch(RecordingStubGateway gw, List<String> ids) {
  var deleted = 0;
  for (final id in ids.toSet()) {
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
  final p = EngineProvider(
    id: 'provider-${gw.providers.length + 1}',
    name: c.named['name']! as String,
    dialect: c.named['dialect']! as String,
    baseUrl: c.named['baseUrl']! as String,
    defaultModel: c.named['defaultModel']! as String,
    keyHint: _keyHint(key),
    hasApiKey: key.isNotEmpty,
    isEnabled: true,
    isBuiltin: false,
    useServerStateCache: false,
    iconSlug: c.named['iconSlug'] as String? ?? 'custom',
    customIconPath: c.named['customIconPath'] as String? ?? '',
    createdAtMs: ts,
    updatedAtMs: ts,
  );
  gw.providers.add(p);
  return p;
}

EngineProvider _updateProvider(RecordingStubGateway gw, StubCall c) {
  final i = gw.providers.indexWhere((p) => p.id == c.named['providerId']);
  return gw.providers[i] = _copyProvider(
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
  return gw.providers[i] = _copyProvider(
    gw.providers[i],
    ++gw.clock,
    keyHint: has ? _keyHint(key) : '',
    hasApiKey: has && key.isNotEmpty,
  );
}
