import 'dart:convert';
import 'dart:typed_data';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/features/shell/controller/ui_display_prefs.dart';

import '../fixtures/provider_presets_fixture.dart';
import 'fake_context.dart';
import 'recording_stub_gateway.dart';
import 'render_projection_stub.dart';
import 'settings_projection_stub.dart';
import 'stub_query_defaults.dart';
import 'subagent_stub_defaults.dart';

export 'fake_context.dart' show scheduleSimulatedReply;

typedef _Gw = RecordingStubGateway;

Future<List<T>> _empty<T>(_Gw gw, String m) => gw.gated(m, () => const []);
Future<T> Function(_Gw, String) _c<T>(T v) =>
    (g, m) => g.gated(m, () => v);

const EngineLocalSttStatus kDefaultLocalSttStatus = EngineLocalSttStatus(
  models: <EngineLocalSttModel>[
    EngineLocalSttModel(
      id: 'whisper-tiny',
      tier: EngineLocalSttTier.fast,
      displayLabel: 'Whisper Tiny (Q5_1)',
      sizeBytes: 32177911,
      state: EngineLocalSttInstallState.notInstalled,
    ),
    EngineLocalSttModel(
      id: 'whisper-base',
      tier: EngineLocalSttTier.balanced,
      displayLabel: 'Whisper Base (Q5_1)',
      sizeBytes: 59707625,
      state: EngineLocalSttInstallState.notInstalled,
    ),
    EngineLocalSttModel(
      id: 'whisper-small',
      tier: EngineLocalSttTier.highAccuracy,
      displayLabel: 'Whisper Small (Q5_1)',
      sizeBytes: 190085487,
      state: EngineLocalSttInstallState.notInstalled,
    ),
  ],
);

final Map<String, Object? Function(_Gw, String)> _kDefaults = {
  'listProjects': _empty<EngineProject>,
  'loadBootSnapshot': _c<EngineBootSnapshot?>(null),
  'listUnreadDoneSummary': _empty<EngineUnreadDoneEntry>,
  'listPendingSteering': _empty<EngineSteeringMessage>,
  'listBackgroundTasks': _empty<EngineBackgroundTask>,
  'listCheckpoints': _empty<EngineCheckpoint>,
  'getCheckpointBlob': _c<Uint8List?>(null),
  'getCheckpointDiff': _c<String?>(null),
  'listThreadGrounding': _empty<EngineGroundingSource>,
  'resolveContextMentions': _c(const EngineResolveContextResponse()),
  'listChatFiles': _empty<EngineChatFile>,
  'listAppSkills': _empty<EngineSkillIndex>,
  'discoverSkills': _empty<EngineSkillIndex>,
  'listSkillsState': _empty<EngineSkillStateEntry>,
  'listStorageFiles': _empty<EngineStorageFileEntry>,
  'listMemoryEntries': _empty<EngineMemoryEntry>,
  'upsertMemoryEntry': _c(
    const EngineMemoryEntry(
      id: 'mem_stub_1',
      scope: 'global',
      scopeId: 'default',
      key: 'note_stub',
      content: 'Stub memory',
    ),
  ),
  'listCronJobs': _empty<EngineCronJob>,
  'startScheduledRun': _c('scheduled_thread_stub'),
  'pendingToolApprovals': _empty<BistreEvent>,
  'synthesizeSpeech': _empty<int>,
  'fetchProviderModels': _c(kDefaultModels),
  'lookupModelCatalogInfo': _c<EngineModelCatalogInfo?>(kDefaultCatalogInfo),
  'resolveProviderModelCatalog': _c(const <String, EngineModelCatalogInfo>{}),
  'modelContextTokens': _c<int?>(128000),
  'powerGuardStatus': _c(const EnginePowerGuardStatus()),
  'checkForUpdates': _c(kDefaultUpdateCheck),
  'getWalletDailySpendMicros': _c(0),
  'walletUsageByPurpose': _empty<WalletUsageBucket>,
  'walletSpendBreakdown': _c(WalletSpendBreakdown.empty),
  'unlockVault': _c('unlocked'),
  'notifyPowerEvent': _c(0),
  'cleanUnusedStorageFiles': _c(0),
  'exportChatsZip': _c(0),
  'importThreadsJson': _c(1),
  'importChatsZip': _c(1),
  'cancelActiveRun': _c(false),
  'retryRunNow': _c(false),
  'dataWipePending': _c(false),
  'hasMcpToken': _c(false),
  'killBackgroundTask': _c(false),
  'cancelDataWipe': _c(false),
  'respondToolApproval': _c(true),
  'respondToolApprovalScoped': _c(true),
  'respondHostAction': _c(true),
  'deleteStorageFile': _c(true),
  'exportSettingsJson': _c('{}'),
  'getDiagnosticLog': _c(''),
  'loadSkillBody': _c(''),
  'installStagedUpdate': _c(''),
  'transcribeDictationAudio': _c('transcribed audio'),
  'localSttStatus': _c(kDefaultLocalSttStatus),
  'localSttDownloadModel': _c(kDefaultLocalSttStatus),
  'localSttCancelDownload': _c(kDefaultLocalSttStatus),
  'localSttSelectModel': _c(kDefaultLocalSttStatus),
  'localSttRemoveModel': _c(kDefaultLocalSttStatus),
  'localSttUnload': _c(kDefaultLocalSttStatus),
  'rewindCheckpoint': _c('rewound.txt'),
  'previewRewind': _c(const EngineRewindPreview()),
  'executeRewind': _c(const EngineRewindResult()),
  'startLiveVoiceSession': _c('live_stub_1'),
  'askSideQuestion': _c('Side answer'),
  'draftNextMessage': _c('Drafted message'),
};

/// Keeps [gw.agentRuns] aligned with emitted run lifecycle events when tests
/// use the default `listAgentRuns` handler.
void syncStubRunEvent(RecordingStubGateway gw, BistreEvent event) {
  if (event is RunStartedEvent) {
    final ts = ++gw.clock;
    gw.agentRuns.removeWhere((r) => r.threadId == event.threadId && r.isActive);
    gw.agentRuns.insert(
      0,
      EngineAgentRun(
        id: 'stub-run-${event.threadId}-${event.nodeId}',
        threadId: event.threadId,
        rootNodeId: event.nodeId,
        mode: 'act',
        status: EngineRunStatus.running,
        stepIndex: 0,
        maxSteps: 10,
        unattendedPolicy: 'pause_and_notify',
        lastHeartbeatMs: ts,
        costMicros: 0,
        createdAtMs: ts,
        updatedAtMs: ts,
      ),
    );
  } else if (event is RunFinishedEvent) {
    final ts = ++gw.clock;
    final status = event.cancelled
        ? EngineRunStatus.cancelled
        : (event.failed ? EngineRunStatus.failed : EngineRunStatus.completed);
    for (var i = 0; i < gw.agentRuns.length; i++) {
      final r = gw.agentRuns[i];
      if (r.threadId != event.threadId || !r.isActive) continue;
      if (event.nodeId.isNotEmpty &&
          (r.rootNodeId?.isNotEmpty ?? false) &&
          r.rootNodeId != event.nodeId) {
        continue;
      }
      gw.agentRuns[i] = EngineAgentRun(
        id: r.id,
        threadId: r.threadId,
        parentRunId: r.parentRunId,
        rootNodeId: r.rootNodeId,
        mode: r.mode,
        status: status,
        stepIndex: r.stepIndex,
        maxSteps: r.maxSteps,
        unattendedPolicy: r.unattendedPolicy,
        lastHeartbeatMs: ts,
        costMicros: r.costMicros,
        createdAtMs: r.createdAtMs,
        updatedAtMs: ts,
      );
    }
  }
}

/// Default typed responses for [RecordingStubGateway.noSuchMethod].
Object? dispatchStubDefault(RecordingStubGateway gw, String name, StubCall c) {
  if (_kDefaults[name] case final fn?) return fn(gw, name);
  Future<T> g<T>(T Function() fn) => gw.gated<T>(name, fn);
  String s(int i) => c.arg(i)! as String;
  return switch (name) {
    'subscribeEvents' => gw.eventStream,
    'listAgentRuns' => g(() {
      final tid = c.named['threadId'] as String?;
      final act = c.named['onlyActive'] as bool? ?? false;
      final lim = c.named['limit'] as int? ?? 50;
      return gw.agentRuns
          .where(
            (r) => (tid == null || r.threadId == tid) && (!act || r.isActive),
          )
          .take(lim)
          .toList(growable: false);
    }),
    'listRunSteps' => g(() => const <EngineRunStep>[]),
    'dialectDescriptors' => kTestDialectDescriptors,
    'providerPresets' => kTestProviderPresets,
    'defaultTitlePrompt' => kTestDefaultTitlePrompt,
    'resolveProviderEndpoint' => resolveTestEndpoint(s(0), s(1)),
    'init' || 'getHealth' => g(() => testHealth(gw)),
    'initAndLoadBootSnapshot' => g(() {
      final rawUi = gw.kvMeta['settings.ui_prefs'];
      Map<String, Object?>? uiMap;
      if (rawUi != null && rawUi.isNotEmpty) {
        final decoded = jsonDecode(rawUi);
        if (decoded is Map) uiMap = decoded.cast<String, Object?>();
      }
      return EngineBootSnapshot(
        health: testHealth(gw),
        settings: gw.settings,
        providers: List<EngineProvider>.unmodifiable(gw.providers),
        assistants: List<EngineAssistant>.unmodifiable(gw.assistants),
        threads: _sortedThreads(gw).take(20).toList(growable: false),
        uiPrefs: uiMap != null
            ? UiDisplayPrefs.fromWireMap(uiMap)
            : const UiDisplayPrefs(),
        uiSidebarTab: uiMap?['sidebarTab'] as String?,
        defaultModels: _stubDefaultModels(gw),
      );
    }),
    'getStorageStats' => g(() => testStorageStats(gw)),
    'loadSettings' ||
    'resetUserSettings' ||
    'importSettingsJson' => g(() => gw.settings),
    'saveSettings' => g(() => gw.settings = c.arg(0)! as EngineSettings),
    'getSettingsProjection' => g(() => buildStubSettingsProjection(gw)),
    'getThreadRenderProjection' => g(
      () => buildStubRenderProjection(
        gw,
        c.arg(0)! as EngineRenderProjectionRequest,
      ),
    ),
    'loadThreadSnapshot' => gw.gated<EngineThreadSnapshot>(
      name,
      () =>
          buildStubThreadSnapshot(gw, c.arg(0)! as EngineThreadSnapshotRequest),
    ),
    'unfoldBranch' => g(() {
      final req = c.arg(0)! as EngineUnfoldBranchRequest;
      return EngineUnfoldBranchResult(
        threadId: req.threadId,
        foldedBranchHead: req.foldedBranchHead,
        foldNodeId: req.foldNodeId,
      );
    }),
    'applySettingMutation' => g(
      () => applyStubSettingMutation(gw, c.arg(0)! as EngineSettingMutation),
    ),
    'getKvMeta' => g<String?>(() => gw.kvMeta[s(0)]),
    'setKvMeta' => g<void>(() => gw.kvMeta[s(0)] = s(1)),
    'getDefaultModels' => g(() => _stubDefaultModels(gw)),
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
    'createAssistant' => g(() => _createAssistant(gw, c)),
    'updateAssistant' => g(() => _updateAssistant(gw, c)),
    'deleteAssistant' => g<void>(() => _deleteAssistant(gw, s(0))),
    'listThreads' => g(() => _sortedThreads(gw)),
    'listThreadsPage' => g(() {
      final all = _sortedThreads(gw);
      final offset = (c.named['offset'] as int?) ?? 0;
      final limit = (c.named['limit'] as int?) ?? 20;
      if (offset >= all.length || limit <= 0) return <EngineThread>[];
      final end = (offset + limit).clamp(0, all.length);
      return all.sublist(offset, end);
    }),
    'createThread' => g(() => _createThread(gw, c)),
    'updateThread' => g(() => _updateThread(gw, c)),
    'deleteThread' => g<void>(() => _deleteThread(gw, s(0))),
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
    'listTodosForBranch' => g(() => _listTodos(gw, s(0))),
    'createTodo' => g(() => _createTodo(gw, c)),
    'updateTodo' => g(() => _updateTodo(gw, c)),
    'deleteTodo' => g(() => _deleteTodo(gw, s(0))),
    'listExcludedNodes' => g(() => _excludedNodes(gw, s(0))),
    'setNodeExcluded' => g(() => _setNodeExcluded(gw, c)),
    'listTreeOutline' => g(() => stubTreeOutline(gw.nodesOf(s(0)))),
    'appendNode' => g(() => _appendNode(gw, c)),
    'deleteNode' => g<void>(() {
      final tid = c.named['threadId'] as String?;
      final nid = c.named['nodeId'] as String?;
      final idx = gw.nodes.indexWhere((n) => n.threadId == tid && n.id == nid);
      if (idx < 0) return;
      final deleted = gw.nodes.removeAt(idx);
      for (var i = 0; i < gw.nodes.length; i++) {
        final n = gw.nodes[i];
        if (n.threadId == tid && n.parentId == nid) {
          gw.nodes[i] = EngineNode(
            id: n.id,
            threadId: n.threadId,
            parentId: deleted.parentId,
            role: n.role,
            content: n.content,
            providerMetaJson: n.providerMetaJson,
            createdAtMs: n.createdAtMs,
            attachments: n.attachments,
            interrupted: n.interrupted,
            truncated: n.truncated,
          );
        }
      }
    }),
    'sendAndStreamReply' ||
    'sendAndStreamReplyWithAttachments' ||
    'sendAndStreamReplyWithContext' => g(() => _send(gw, c)),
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
    'pruneThreadContext' => g(() => EnginePruneThreadContextResult.empty),
    'getThreadSpendMicros' => g(
      () => gw
          .nodesOf(s(0))
          .fold<int>(0, (sum, n) => sum + (n.usageMeta?.costMicros ?? 0)),
    ),
    'threadHistoryRev' => g(() => gw.nodesOf(s(0)).length),
    'exportThread' => g(() => '# Export (${c.named['format']})'),
    'exportWalletLedger' => g(
      () => (c.named['format'] as String?)?.toLowerCase() == 'json' ? '[]' : 'id,created_at_ms,day_utc,thread_id,provider_id,model_id,purpose,status,input_tokens,output_tokens,cost_micros\n',
    ),
    'resetVault' => g(() {
      if (c.named['confirm'] != true) {
        throw StateError('diag.invalid_input: vault_reset_unconfirmed');
      }
      for (var i = 0; i < gw.providers.length; i++) {
        gw.providers[i] = stubCopyProvider(
          gw.providers[i],
          ++gw.clock,
          keyHint: '',
          hasApiKey: false,
        );
      }
      return 'unlocked';
    }),
    'stageUpdate' ||
    'reinstallUpdate' => g(() => '.bistre-dev/updates/bistre-${c.arg(0)}.zip'),
    'shutdown' => g<void>(gw.closeEvents),
    _ => dispatchSubagentStubDefault(gw, name, c) ?? g<Null>(() => null),
  };
}

DefaultModelsConfig _stubDefaultModels(_Gw gw) {
  final raw = gw.kvMeta['settings.default_models'];
  if (raw == null || raw.trim().isEmpty) return const DefaultModelsConfig();
  final decoded = jsonDecode(raw);
  if (decoded is! Map<Object?, Object?>) return const DefaultModelsConfig();
  final m = decoded.cast<String, Object?>();
  return DefaultModelsConfig(
    globalProviderId: m['globalProviderId'] as String? ?? '',
    globalModelId: m['globalModelId'] as String? ?? '',
    titleFollowGlobal: m['titleFollowGlobal'] as bool? ?? true,
    titleProviderId: m['titleProviderId'] as String? ?? '',
    titleModelId: m['titleModelId'] as String? ?? '',
    titlePromptTemplate: m['titlePromptTemplate'] as String? ?? '',
    summaryFollowGlobal: m['summaryFollowGlobal'] as bool? ?? true,
    summaryProviderId: m['summaryProviderId'] as String? ?? '',
    summaryModelId: m['summaryModelId'] as String? ?? '',
    translationFollowGlobal: m['translationFollowGlobal'] as bool? ?? true,
    translationProviderId: m['translationProviderId'] as String? ?? '',
    translationModelId: m['translationModelId'] as String? ?? '',
    translationTargetLanguage:
        m['translationTargetLanguage'] as String? ?? 'English',
    speechProviderId: m['speechProviderId'] as String? ?? '',
    speechModelId: m['speechModelId'] as String? ?? '',
    sttProviderId: m['sttProviderId'] as String? ?? '',
    sttModelId: m['sttModelId'] as String? ?? '',
  );
}

List<String> _excludedNodes(_Gw gw, String threadId) {
  final raw = gw.kvMeta['__stub_excluded:$threadId'];
  if (raw == null || raw.isEmpty) return const <String>[];
  return (jsonDecode(raw) as List<Object?>).whereType<String>().toList();
}

List<String> _setNodeExcluded(_Gw gw, StubCall c) {
  final tid = c.named['threadId']! as String;
  final nid = c.named['nodeId']! as String;
  final excluded = c.named['excluded']! as bool;
  final set = _excludedNodes(gw, tid).toSet();
  excluded ? set.add(nid) : set.remove(nid);
  final out = set.toList();
  gw.kvMeta['__stub_excluded:$tid'] = jsonEncode(out);
  return out;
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
    id: 'thread-${++gw.threadSeq}',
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
  T? clr<T>(String k, String ck, T? cur) =>
      c.named[ck] == true ? null : (c.named[k] as T? ?? cur);
  return gw.threads[i] = EngineThread(
    id: o.id,
    workspaceId: o.workspaceId,
    title: c.named['title'] as String? ?? o.title,
    mode: c.named['mode'] as String? ?? o.mode,
    topic: c.named['topic'] as String? ?? o.topic,
    assistantId: c.named['assistantId'] as String? ?? o.assistantId,
    isPinned: c.named['isPinned'] as bool? ?? o.isPinned,
    activeHeadNodeId: o.activeHeadNodeId,
    providerIdOverride: clr(
      'providerIdOverride',
      'clearProviderOverride',
      o.providerIdOverride,
    ),
    modelIdOverride: clr(
      'modelIdOverride',
      'clearModelOverride',
      o.modelIdOverride,
    ),
    systemPromptOverride: clr(
      'systemPromptOverride',
      'clearSystemPromptOverride',
      o.systemPromptOverride,
    ),
    temperatureMilli: clr(
      'temperatureMilli',
      'clearTemperature',
      o.temperatureMilli,
    ),
    maxOutputTokens: clr(
      'maxOutputTokens',
      'clearMaxOutputTokens',
      o.maxOutputTokens,
    ),
    topPMilli: clr('topPMilli', 'clearTopP', o.topPMilli),
    createdAtMs: o.createdAtMs,
    updatedAtMs: ++gw.clock,
  );
}

void _deleteThread(RecordingStubGateway gw, String id) {
  gw.threads.removeWhere((t) => t.id == id);
  gw.nodes.removeWhere((n) => n.threadId == id);
  gw.drafts.remove(id);
}

EngineAssistant _createAssistant(_Gw gw, StubCall c) {
  final id = 'custom_${++gw.clock}';
  final created = EngineAssistant(
    id: id,
    name: c.named['name']! as String,
    roleSubtitle: c.named['roleSubtitle'] as String? ?? '',
    systemPrompt: c.named['systemPrompt'] as String? ?? '',
    defaultMode: c.named['defaultMode'] as String? ?? 'act',
    badgeCode: c.named['badgeCode'] as String? ?? '',
    isBuiltin: false,
    createdAtMs: gw.clock,
  );
  gw.assistants.add(created);
  return created;
}

EngineAssistant _updateAssistant(_Gw gw, StubCall c) {
  final id = c.named['assistantId']! as String;
  final i = gw.assistants.indexWhere((a) => a.id == id);
  final o = gw.assistants[i];
  T? clr<T>(String val, String flag, T? cur) =>
      c.named[flag] == true ? null : (c.named[val] as T? ?? cur);
  return gw.assistants[i] = EngineAssistant(
    id: o.id,
    name: c.named['name'] as String? ?? o.name,
    roleSubtitle: c.named['roleSubtitle'] as String? ?? o.roleSubtitle,
    systemPrompt: c.named['systemPrompt'] as String? ?? o.systemPrompt,
    defaultMode: c.named['defaultMode'] as String? ?? o.defaultMode,
    badgeCode: c.named['badgeCode'] as String? ?? o.badgeCode,
    iconSlug: c.named['iconSlug'] as String? ?? o.iconSlug,
    defaultProviderId:
        c.named['defaultProviderId'] as String? ?? o.defaultProviderId,
    defaultModelId: c.named['defaultModelId'] as String? ?? o.defaultModelId,
    temperatureMilli: clr(
      'temperatureMilli',
      'clearTemperature',
      o.temperatureMilli,
    ),
    maxOutputTokens: clr(
      'maxOutputTokens',
      'clearMaxOutputTokens',
      o.maxOutputTokens,
    ),
    topPMilli: clr('topPMilli', 'clearTopP', o.topPMilli),
    isBuiltin: o.isBuiltin,
    createdAtMs: o.createdAtMs,
  );
}

void _deleteAssistant(_Gw gw, String id) {
  if (gw.assistants.length <= 1) {
    throw StateError('diag.invalid_input: cannot_delete_last_assistant');
  }
  final remaining = gw.assistants.where((a) => a.id != id).toList()
    ..sort(
      (a, b) => a.isBuiltin != b.isBuiltin
          ? (a.isBuiltin ? -1 : 1)
          : a.createdAtMs.compareTo(b.createdAtMs),
    );
  final fallbackId = remaining.first.id;
  for (var i = 0; i < gw.threads.length; i++) {
    final o = gw.threads[i];
    if (o.assistantId != id) continue;
    gw.threads[i] = EngineThread(
      id: o.id,
      workspaceId: o.workspaceId,
      title: o.title,
      mode: o.mode,
      topic: o.topic,
      assistantId: fallbackId,
      isPinned: o.isPinned,
      activeHeadNodeId: o.activeHeadNodeId,
      providerIdOverride: o.providerIdOverride,
      modelIdOverride: o.modelIdOverride,
      systemPromptOverride: o.systemPromptOverride,
      temperatureMilli: o.temperatureMilli,
      maxOutputTokens: o.maxOutputTokens,
      topPMilli: o.topPMilli,
      createdAtMs: o.createdAtMs,
      updatedAtMs: o.updatedAtMs,
    );
  }
  gw.assistants.removeWhere((a) => a.id == id);
}

int _pinBatch(_Gw gw, StubCall c) => _mapThreads(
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

int _mapThreads(_Gw gw, StubCall c, EngineThread Function(EngineThread) fn) {
  final ids = (c.arg(0)! as List<Object?>).cast<String>().toSet();
  var count = 0;
  for (var i = 0; i < gw.threads.length; i++) {
    if (ids.contains(gw.threads[i].id)) {
      gw.threads[i] = fn(gw.threads[i]);
      count++;
    }
  }
  return count;
}

int _deleteBatch(_Gw gw, StubCall c) {
  final ids = (c.arg(0)! as List<Object?>).cast<String>().toSet();
  final hits = [
    for (final t in gw.threads)
      if (ids.contains(t.id)) t.id,
  ];
  hits.forEach((id) => _deleteThread(gw, id));
  return hits.length;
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

void _requireReady(_Gw gw) {
  if (!gw.providers.any((p) => p.isReady))
    throw StateError('diag.provider.not_configured');
}

EngineNode _send(_Gw gw, StubCall c, {String key = 'userContent'}) {
  _requireReady(gw);
  final tid = c.named['threadId']! as String;
  final rawContext =
      c.named['contextItems'] as List<EngineResolvedContextItem>? ??
      const <EngineResolvedContextItem>[];
  final chips = <EngineContextChip>[
    for (final item in rawContext)
      if (item.ok && item.content.trim().isNotEmpty)
        EngineContextChip(
          kind: item.kind,
          target: item.target,
          label: item.label.trim().isNotEmpty ? item.label : item.target,
          truncated: item.truncated,
        ),
  ];
  final user = gw.seedNode(
    threadId: tid,
    parentId: c.named['parentId'] as String?,
    role: 'user',
    content: c.named[key]! as String,
    contextChips: chips,
  );
  gw
    ..emit(NodeCommittedEvent(user))
    ..emitSimulatedReply(tid, user.id);
  return user;
}

String _regen(_Gw gw, StubCall c) {
  _requireReady(gw);
  return gw.emitSimulatedReply(
    c.named['threadId']! as String,
    c.named['userNodeId']! as String,
  );
}

String _continue(_Gw gw, StubCall c) {
  _requireReady(gw);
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

EngineProvider _setApiKey(_Gw gw, StubCall c, {required bool has}) {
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

Future<T> _peekStub<T>(
  RecordingStubGateway gw,
  String method,
  List<Object?> pos,
  Map<String, Object?> named,
  T fallback,
) async {
  final fn = gw.rawHandlers[method];
  if (fn == null) return fallback;
  final result = fn(StubCall(method, pos, named));
  return result is Future<T> ? await result : result as T;
}

Future<EngineThreadSnapshot> buildStubThreadSnapshot(
  RecordingStubGateway gw,
  EngineThreadSnapshotRequest req,
) async {
  final tid = req.threadId;
  final all = gw.nodesOf(tid);
  final limit = req.nodeWindowLimit > 0 ? req.nodeWindowLimit : 80;
  final page = windowNodes(all, null, limit + 1);
  final hasEarlier = page.length > limit;
  final nodes = hasEarlier ? page.sublist(1) : page;
  final spend = hasEarlier
      ? await _peekStub<int>(
          gw,
          'getThreadSpendMicros',
          <Object?>[tid],
          const <String, Object?>{},
          all.fold<int>(0, (sum, n) => sum + (n.usageMeta?.costMicros ?? 0)),
        )
      : null;
  final rawPins = gw.kvMeta['thread_pinned_nodes:$tid'];
  final pinnedIds = <String>[];
  if (rawPins != null && rawPins.trim().isNotEmpty) {
    final decoded = jsonDecode(rawPins);
    if (decoded is List) {
      for (final item in decoded) {
        if (item is String) pinnedIds.add(item);
      }
    }
  }
  final pinnedSet = pinnedIds.toSet();
  final pinnedNodes = [
    for (final n in all)
      if (pinnedSet.contains(n.id)) n,
  ];
  final rawLimit = gw.kvMeta['thread_spend_limit:$tid'];
  final rawPersistent = gw.kvMeta['thread_persistent:$tid']?.trim();
  final persistentOverride = switch (rawPersistent) {
    '1' || 'true' => true,
    '0' || 'false' => false,
    _ => null,
  };
  final projReq = EngineRenderProjectionRequest(
    threadId: tid,
    selectedChildren: req.selectedChildren,
    showThinkingCards: req.showThinkingCards,
    showToolCards: req.showToolCards,
    isStreaming: req.isStreaming,
    limit: limit,
  );
  final renderProjection = await _peekStub<EngineRenderProjection>(
    gw,
    'getThreadRenderProjection',
    <Object?>[projReq],
    const <String, Object?>{},
    buildStubRenderProjection(gw, projReq),
  );
  final query = req.searchQuery?.trim();
  final hits = query != null && query.isNotEmpty
      ? stubSearchNodes(
          gw,
          StubCall(
            'searchNodes',
            <Object?>[query],
            <String, Object?>{'threadId': tid, 'limit': 200},
          ),
        )
      : null;
  final steering = await _peekStub<List<EngineSteeringMessage>>(
    gw,
    'listPendingSteering',
    <Object?>[tid],
    const <String, Object?>{},
    const <EngineSteeringMessage>[],
  );
  final pin = await _peekStub<String?>(
    gw,
    'getContextStartPin',
    <Object?>[tid],
    const <String, Object?>{},
    null,
  );
  final checkpoints = await _peekStub<List<EngineCheckpoint>>(
    gw,
    'listCheckpoints',
    <Object?>[tid],
    const <String, Object?>{},
    const <EngineCheckpoint>[],
  );
  final grounding = await _peekStub<List<EngineGroundingSource>>(
    gw,
    'listThreadGrounding',
    <Object?>[tid],
    const <String, Object?>{},
    const <EngineGroundingSource>[],
  );
  final todos = await _peekStub<List<EngineTodoItemRecord>>(
    gw,
    'listTodosForBranch',
    <Object?>[tid],
    <String, Object?>{'headNodeId': nodes.lastOrNull?.id},
    _listTodos(gw, tid),
  );
  final excluded = await _peekStub<List<String>>(
    gw,
    'listExcludedNodes',
    <Object?>[tid],
    const <String, Object?>{},
    const <String>[],
  );
  final goal = await _peekStub<EngineThreadGoal?>(
    gw,
    'getThreadGoal',
    <Object?>[tid],
    const <String, Object?>{},
    null,
  );
  final chatFiles = await _peekStub<List<EngineChatFile>>(
    gw,
    'listChatFiles',
    <Object?>[tid],
    const <String, Object?>{},
    const <EngineChatFile>[],
  );
  final backgroundTasks = await _peekStub<List<EngineBackgroundTask>>(
    gw,
    'listBackgroundTasks',
    const <Object?>[],
    <String, Object?>{'threadId': tid},
    const <EngineBackgroundTask>[],
  );
  final threadSummary = req.includeThreadSummary
      ? await _peekStub<EngineThreadSummary?>(
          gw,
          'listThreadSummary',
          <Object?>[tid],
          const <String, Object?>{},
          null,
        )
      : null;
  final treeOutline = req.includeTreeOutline
      ? await _peekStub<List<EngineTreeOutlineNode>?>(
          gw,
          'listTreeOutline',
          <Object?>[tid],
          const <String, Object?>{},
          null,
        )
      : null;
  return EngineThreadSnapshot(
    threadId: tid,
    nodes: nodes,
    hasEarlierNodes: hasEarlier,
    threadSpendMicros: spend,
    pendingSteering: steering,
    contextStartPin: pin,
    checkpoints: checkpoints,
    draft: gw.drafts[tid],
    pinnedNodeIds: pinnedIds,
    pinnedNodes: pinnedNodes,
    replyPrefill: gw.kvMeta['thread_reply_prefill:$tid'] ?? '',
    spendLimitMicros: int.tryParse((rawLimit ?? '').trim()),
    grounding: grounding,
    todos: todos,
    excludedNodeIds: excluded,
    goal: goal,
    persistentOverride: persistentOverride,
    chatFiles: chatFiles,
    backgroundTasks: backgroundTasks,
    threadSummary: threadSummary,
    treeOutline: treeOutline,
    renderProjection: renderProjection,
    historyRev: all.length,
    searchHits: hits,
  );
}

final Expando<List<EngineTodoItemRecord>> _stubTodosStore =
    Expando<List<EngineTodoItemRecord>>('stubTodos');

List<EngineTodoItemRecord> _todosOf(_Gw gw) =>
    _stubTodosStore[gw] ??= <EngineTodoItemRecord>[];

List<EngineTodoItemRecord> _listTodos(_Gw gw, String threadId) =>
    List<EngineTodoItemRecord>.unmodifiable(
      _todosOf(gw).where((t) => t.threadId == threadId),
    );

EngineTodoItemRecord _createTodo(_Gw gw, StubCall c) {
  final list = _todosOf(gw);
  final tid = c.named['threadId']! as String;
  final title = (c.named['title']! as String).trim();
  if (title.isEmpty) {
    throw StateError('diag.invalid_input: empty_todo_title');
  }
  final ts = ++gw.clock;
  final created = EngineTodoItemRecord(
    id: 'todo-$ts',
    threadId: tid,
    title: title,
    details: c.named['details'] as String? ?? '',
    status: c.named['status'] as String? ?? 'pending',
    priority: c.named['priority'] as int? ?? 0,
    position: c.named['position'] as int? ?? list.length,
    createdAtNodeId: c.named['createdAtNodeId'] as String?,
    completedAtNodeId: c.named['completedAtNodeId'] as String?,
    proofLinks:
        c.named['proofLinks'] as List<EngineTodoProofLink>? ??
        const <EngineTodoProofLink>[],
    createdAtMs: ts,
    updatedAtMs: ts,
  );
  list.add(created);
  return created;
}

EngineTodoItemRecord _updateTodo(_Gw gw, StubCall c) {
  final list = _todosOf(gw);
  final id = c.arg(0)! as String;
  final idx = list.indexWhere((t) => t.id == id);
  if (idx < 0) throw StateError('diag.storage.not_found');
  final prev = list[idx];
  final nextStatus = c.named['status'] as String?;
  final nextCompleted = c.named['completedAtNodeId'] as String?;
  final clearCompleted =
      nextStatus != null && nextStatus != 'completed' && nextCompleted == null;
  final updated = prev.copyWith(
    title: (c.named['title'] as String?)?.trim(),
    details: c.named['details'] as String?,
    status: nextStatus,
    priority: c.named['priority'] as int?,
    position: c.named['position'] as int?,
    completedAtNodeId: nextCompleted,
    clearCompletedAtNodeId: clearCompleted,
    proofLinks: c.named['proofLinks'] as List<EngineTodoProofLink>?,
    updatedAtMs: ++gw.clock,
  );
  list[idx] = updated;
  return updated;
}

bool _deleteTodo(_Gw gw, String id) {
  final list = _todosOf(gw);
  final before = list.length;
  list.removeWhere((t) => t.id == id);
  return list.length < before;
}
