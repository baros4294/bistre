part of 'fake_engine_gateway.dart';

/// Tools, hooks, MCP, memory, schedules, Story Studio, sharing, storage files, and voice of
/// [FakeEngineGateway] (split by responsibility).
mixin _FakeHarnessAndStory implements BistreEngineGateway {
  abstract int _clock;
  abstract EngineSettings _settings;
  List<EngineProvider> get _providers;
  Map<String, String> get _kvMeta;
  Map<String, String> get _contextPins;
  Future<void> _record(String method, Map<String, Object?> args);

  final List<EngineCheckpoint> checkpoints = <EngineCheckpoint>[];

  @override
  Future<void> allowUnpricedOnce(String threadId) =>
      _record('allowUnpricedOnce', <String, Object?>{'threadId': threadId});

  /// The catalog entry reported for every model (`null`: a priced text model).
  EngineModelCatalogInfo? modelInfo;

  /// Hooks reported for any workspace root (`null`: no hooks file).
  EngineWorkspaceHooksStatus? workspaceHooks;

  @override
  List<EngineDialectDescriptor> dialectDescriptors() => kTestDialectDescriptors;

  @override
  String defaultTitlePrompt() => kTestDefaultTitlePrompt;

  /// Web sources per chat id.
  final Map<String, List<EngineGroundingSource>> grounding =
      <String, List<EngineGroundingSource>>{};

  @override
  Future<List<EngineGroundingSource>> listThreadGrounding(
    String threadId,
  ) async {
    await _record('listThreadGrounding', <String, Object?>{
      'threadId': threadId,
    });
    return grounding[threadId] ?? const <EngineGroundingSource>[];
  }

  @override
  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(
    String workspaceRoot,
  ) async => workspaceHooks;

  @override
  Future<void> approveWorkspaceHooks(
    String workspaceRoot,
    String digest,
  ) async {
    await _record('approveWorkspaceHooks', <String, Object?>{
      'workspaceRoot': workspaceRoot,
      'digest': digest,
    });
    final current = workspaceHooks;
    if (current != null && current.digest == digest) {
      workspaceHooks = EngineWorkspaceHooksStatus(
        hooks: current.hooks,
        digest: digest,
        approved: true,
      );
    }
  }

  @override
  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => _record('saveProviderOverrides', <String, Object?>{
    'providerId': providerId,
    'headersJson': headersJson,
    'bodyJson': bodyJson,
  });

  @override
  Future<void> allowUnpricedMediaOnce() =>
      _record('allowUnpricedMediaOnce', <String, Object?>{});

  List<BistreEvent> pendingApprovals = <BistreEvent>[];

  @override
  Future<List<BistreEvent>> pendingToolApprovals() async {
    await _record('pendingToolApprovals', const <String, Object?>{});
    return pendingApprovals;
  }

  @override
  Future<bool> respondToolApproval({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
  }) async {
    await _record('respondToolApproval', <String, Object?>{
      'threadId': threadId,
      'runId': runId,
      'callId': callId,
      'decision': decision,
    });
    return true;
  }

  @override
  Future<String> rewindCheckpoint({
    required String workspaceRoot,
    required String checkpointId,
  }) async => 'rewound.txt';

  @override
  Future<List<EngineCheckpoint>> listCheckpoints(
    String threadId, {
    int limit = 50,
  }) async => checkpoints
      .where((c) => c.threadId == threadId)
      .take(limit)
      .toList(growable: false);

  @override
  Future<String?> setContextStartPin({
    required String threadId,
    String? nodeId,
  }) async {
    if (nodeId == null) {
      _contextPins.remove(threadId);
      return null;
    }
    _contextPins[threadId] = nodeId;
    return nodeId;
  }

  @override
  Future<String?> getContextStartPin(String threadId) async =>
      _contextPins[threadId];

  @override
  Future<EngineMcpDiscoveryReport> discoverMcpServer(
    EngineMcpServerConfig server,
  ) async => const EngineMcpDiscoveryReport(
    negotiatedProtocol: '2026-07-28',
    toolNames: <String>['docs_search'],
  );

  @override
  Future<String?> getKvMeta(String key) async => _kvMeta[key];

  @override
  Future<void> setKvMeta(String key, String value) async {
    _kvMeta[key] = value;
  }

  final List<EngineMemoryEntry> _memories = <EngineMemoryEntry>[];
  final List<EngineCronJob> _cronJobs = <EngineCronJob>[];

  @override
  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope}) async =>
      List<EngineMemoryEntry>.of(_memories);

  @override
  Future<EngineMemoryEntry> upsertMemoryEntry({
    String? id,
    required String scope,
    required String scopeId,
    required String key,
    required String content,
    bool pinned = false,
  }) async {
    final entry = EngineMemoryEntry(
      id: id ?? 'mem-${++_clock}',
      scope: scope,
      scopeId: scopeId,
      key: key,
      content: content,
      pinned: pinned,
      updatedAtMs: _clock,
    );
    _memories.removeWhere((m) => m.id == entry.id);
    _memories.add(entry);
    return entry;
  }

  @override
  Future<void> deleteMemoryEntry(String entryId) async {
    _memories.removeWhere((m) => m.id == entryId);
  }

  @override
  Future<List<EngineSkillIndex>> discoverWorkspaceSkills(
    String workspaceRoot,
  ) async => const <EngineSkillIndex>[];

  @override
  Future<String> loadSkillBody(String workspaceRoot, String skillPath) async =>
      '';

  @override
  Future<List<EngineCronJob>> listCronJobs() async =>
      List<EngineCronJob>.of(_cronJobs);

  @override
  Future<EngineCronJob> upsertCronJob(EngineCronJob job) async {
    final saved = EngineCronJob(
      id: job.id.isEmpty ? 'cron-${++_clock}' : job.id,
      name: job.name,
      scheduleExpr: job.scheduleExpr,
      prompt: job.prompt,
      enabled: job.enabled,
      nextRunMs: job.nextRunMs > 0 ? job.nextRunMs : _clock + 60000,
    );
    _cronJobs.removeWhere((j) => j.id == saved.id);
    _cronJobs.add(saved);
    return saved;
  }

  @override
  Future<void> deleteCronJob(String jobId) async {
    _cronJobs.removeWhere((j) => j.id == jobId);
  }

  @override
  Future<String> transcribeDictationAudio(List<int> wavBytes) async {
    await _record('transcribeDictationAudio', <String, Object?>{
      'bytes': wavBytes.length,
    });
    return 'transcribed audio';
  }

  @override
  Future<List<String>> getProviderApiKeys(String providerId) async {
    final prov = _providers.where((p) => p.id == providerId).firstOrNull;
    if (prov == null || !prov.hasApiKey) return const <String>[];
    return const <String>['sk-test-primary-key'];
  }

  @override
  Future<EngineModelCatalogInfo?> lookupModelCatalogInfo(
    String providerId,
    String modelId,
  ) async =>
      modelInfo ??
      const EngineModelCatalogInfo(
        contextWindow: 1048576,
        maxOutputTokens: 65536,
        inputPerMtokMicros: 300000,
        outputPerMtokMicros: 2500000,
        cachedInputPerMtokMicros: 75000,
        cacheWritePerMtokMicros: 18750,
        cacheWrite1hPerMtokMicros: 1250000,
        reasoning: true,
      );

  @override
  Future<EngineNode> sendAndStreamReplyWithAttachments({
    required String threadId,
    String? parentId,
    required String userContent,
    required List<EngineAttachmentInput> attachments,
  }) => sendAndStreamReply(
    threadId: threadId,
    parentId: parentId,
    userContent: userContent,
  );

  @override
  Future<EngineNode> steerActiveRunNow({
    required String threadId,
    required String content,
  }) => sendAndStreamReply(threadId: threadId, userContent: content);

  @override
  Future<int> importThreadsJson(String rawJson) async => 1;

  @override
  Future<String> exportSettingsJson() async => '{}';

  @override
  Future<EngineSettings> importSettingsJson(
    String rawJson, {
    bool allowLoosening = false,
  }) async {
    await _record('importSettingsJson', <String, Object?>{
      'allowLoosening': allowLoosening,
    });
    if (importLoosensSafety && !allowLoosening) {
      throw StateError('diag.import.loosens_safety');
    }
    return _settings;
  }

  @override
  Future<EngineSettings> resetUserSettings() async {
    await _record('resetUserSettings', const <String, Object?>{});
    return _settings;
  }

  /// When true, an unconfirmed import fails like a file that would loosen safety.
  bool importLoosensSafety = false;

  @override
  Future<List<EngineStorageFileEntry>> listStorageFiles() async =>
      const <EngineStorageFileEntry>[];

  @override
  Future<bool> deleteStorageFile(String relPath) async => true;

  @override
  Future<int> cleanUnusedStorageFiles() async => 0;

  @override
  Future<List<int>> synthesizeSpeech({
    required String providerId,
    required String modelId,
    required String text,
    String? voice,
  }) async => const <int>[];

  @override
  Future<String> startLiveVoiceSession({
    required String providerId,
    required String modelId,
    required String voice,
    required String systemPrompt,
  }) async => 'live_fake_1';

  @override
  Future<void> sendLiveVoicePcmChunk({
    required String sessionId,
    required String pcmBase64,
  }) async {}

  @override
  Future<void> stopLiveVoiceSession(String sessionId) =>
      _record('stopLiveVoiceSession', {'sessionId': sessionId});
}
