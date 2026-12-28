import 'dart:typed_data';

import 'engine_catalog_rpc.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'engine_render_projection.dart';
import 'engine_thread_snapshot.dart';
import 'vault_rpc_mixin.dart';

export 'engine_render_projection.dart';
export 'engine_thread_snapshot.dart';

/// Engine lifecycle, streaming event bus, active runs, steering, background tasks,
/// power guard, approvals, host actions, and diagnostics (`SessionStore`).
abstract interface class EngineSessionGateway implements EngineVaultGateway {
  Future<EngineHealth> init(String dataDir);
  Future<EngineBootSnapshot> initAndLoadBootSnapshot(
    String dataDir, {
    int nodeWindowLimit = 24,
  });
  Future<EngineBootSnapshot?> loadBootSnapshot({int nodeWindowLimit = 24});
  Future<EngineHealth> getHealth();
  Stream<BistreEvent> subscribeEvents();
  Future<void> reconnectEventStream();
  Future<void> shutdown();
  Future<List<EngineAgentRun>> listAgentRuns({
    String? threadId,
    bool onlyActive = false,
    int limit = 50,
  });
  Future<List<EngineUnreadDoneEntry>> listUnreadDoneSummary();
  Future<EngineAgentRun> resolveIndeterminateRun({
    required String runId,
    required bool confirmCompleted,
  });
  Future<EngineSteeringMessage> enqueueSteering({
    required String threadId,
    required String content,
    String lane = 'steer',
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    List<EngineResolvedContextItem> contextItems =
        const <EngineResolvedContextItem>[],
  });
  Future<List<EngineSteeringMessage>> listPendingSteering(String threadId);
  Future<void> deleteSteering(String steeringId);
  Future<EngineSteeringMessage?> promoteSteering(String steeringId);
  Future<EngineSteeringMessage?> takeSteeringMessage(
    String threadId, {
    String? steeringId,
  });
  Future<List<EngineBackgroundTask>> listBackgroundTasks({
    String? threadId,
    int limit = 50,
  });
  Future<bool> killBackgroundTask(String taskId);
  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String taskId);
  Future<EnginePowerGuardStatus> powerGuardStatus();
  Future<int> notifyPowerEvent(String eventKind, {bool? onAc});
  Future<EnginePowerGuardStatus> setAndroidPowerState({
    required bool fgsActive,
    required bool batteryUnrestricted,
  });
  Future<List<BistreEvent>> pendingToolApprovals();
  Future<bool> respondToolApproval({
    required String threadId,
    required String runId,
    required String callId,
    required String decision,
    String? feedback,
    bool saveAllowlist = false,
  });
  Future<bool> respondHostAction({
    required String requestId,
    required bool ok,
    required String outputText,
    String? imageBase64,
  });
  Future<String> getDiagnosticLog();
  Future<void> clearDiagnosticLog();
}

/// Threads, DAG nodes, windowed paging, turns, drafts, FTS5 search, compaction,
/// pins, grounding, checkpoints, goals, workspace hooks, and chat export (`ThreadStore`).
abstract interface class EngineThreadGateway {
  Future<EngineThread> createThread(
    String title,
    String mode, {
    String? topic,
    String? assistantId,
    String? projectId,
  });
  Future<EngineThread> updateThread({
    required String threadId,
    String? title,
    bool? isPinned,
    String? topic,
    String? mode,
    String? assistantId,
    String? providerIdOverride,
    bool clearProviderOverride = false,
    String? modelIdOverride,
    bool clearModelOverride = false,
    String? systemPromptOverride,
    bool clearSystemPromptOverride = false,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  });
  Future<void> deleteThread(String threadId);
  Future<int> setThreadsPinnedBatch(List<String> threadIds, bool isPinned);
  Future<int> deleteThreadsBatch(List<String> threadIds);
  Future<List<EngineThread>> listThreads();
  Future<List<EngineThread>> listThreadsPage({
    required int limit,
    required int offset,
  }) async {
    final all = await listThreads();
    if (offset >= all.length || limit <= 0) return const <EngineThread>[];
    final end = offset + limit;
    return all.sublist(offset, end > all.length ? all.length : end);
  }

  Future<EngineNode> appendNode({
    required String threadId,
    String? parentId,
    required String role,
    required String content,
  });
  Future<List<EngineNode>> listNodes(String threadId);
  Future<EngineRenderProjection> getThreadRenderProjection(
    EngineRenderProjectionRequest request,
  );
  Future<EngineThreadSnapshot> loadThreadSnapshot(
    EngineThreadSnapshotRequest request,
  );
  Future<EngineUnfoldBranchResult> unfoldBranch(
    EngineUnfoldBranchRequest request,
  );
  Future<List<EngineNode>> listNodesWindow({
    required String threadId,
    String? beforeNodeId,
    required int limit,
  });
  Future<List<EngineNode>> listNodesWindowAround({
    required String threadId,
    required String anchorNodeId,
    int before = 30,
    int after = 30,
  });
  Future<EngineThreadSummary> listThreadSummary(String threadId);
  Future<List<EngineNode>> listPinnedNodes(String threadId);
  Future<List<EngineTreeOutlineNode>> listTreeOutline(String threadId);
  Future<int> getThreadSpendMicros(String threadId);
  Future<int> threadHistoryRev(String threadId);
  Future<EngineNode> sendAndStreamReply({
    required String threadId,
    String? parentId,
    required String userContent,
  });
  Future<EngineNode> sendAndStreamReplyWithAttachments({
    required String threadId,
    String? parentId,
    required String userContent,
    required List<EngineAttachmentInput> attachments,
  });
  Future<EngineNode> sendAndStreamReplyWithContext({
    required String threadId,
    String? parentId,
    required String userContent,
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    required List<EngineResolvedContextItem> contextItems,
  });
  Future<String> continueTurn({
    required String threadId,
    required String assistantNodeId,
  });
  Future<String> regenerateReply({
    required String threadId,
    required String userNodeId,
  });
  Future<String> regenerateReplyGuided({
    required String threadId,
    required String userNodeId,
    required String guidance,
    String? providerId,
    String? modelId,
  });
  Future<EngineNode> editUserNodeAndStream({
    required String threadId,
    required String nodeId,
    required String newContent,
  });
  Future<EngineNode> editReply({
    required String threadId,
    required String nodeId,
    required String content,
  });
  Future<void> deleteNode({required String threadId, required String nodeId});
  Future<EngineThread> forkThread({
    required String threadId,
    required String nodeId,
  });
  Future<void> deleteFromNode({
    required String threadId,
    required String nodeId,
  });
  Future<void> clearThreadMessages(String threadId);
  Future<List<String>> setNodeExcluded({
    required String threadId,
    required String nodeId,
    required bool excluded,
  });
  Future<List<String>> listExcludedNodes(String threadId);
  Future<String> askSideQuestion({
    required String threadId,
    required String question,
  });
  Future<EngineThreadGoal?> getThreadGoal(String threadId);
  Future<EngineThreadGoal?> setThreadGoal({
    required String threadId,
    required String objective,
  });
  Future<EngineRawExchange?> rawExchange(String requestId);
  Future<String> draftNextMessage({
    required String threadId,
    required String note,
  });
  Future<bool> cancelActiveRun(String threadId);
  Future<bool> retryRunNow(String threadId);
  Future<void> saveDraft(String threadId, String text);
  Future<String?> loadDraft(String threadId);
  Future<List<EngineSearchHit>> searchNodes(
    String query, {
    String? threadId,
    int limit = 20,
    String? workspaceId,
    String? role,
    int? createdAfterMs,
    int? createdBeforeMs,
  });
  Future<EngineContextBreakdown> contextBreakdown(
    String threadId,
    String leafNodeId, {
    String draft = '',
  });
  Future<EnginePruneThreadContextResult> pruneThreadContext({
    required String threadId,
    int keepRecentTurns = 4,
    int? targetTokens,
  });
  Future<void> allowUnpricedOnce(String threadId);
  Future<EngineWorkspaceHooksStatus?> workspaceHooksStatus(
    String workspaceRoot,
  );
  Future<void> approveWorkspaceHooks(String workspaceRoot, String digest);
  Future<List<EngineGroundingSource>> listThreadGrounding(String threadId);
  Future<EngineResolveContextResponse> resolveContextMentions(
    String threadId,
    List<EngineContextMentionRequest> mentions,
  );
  Future<List<EngineTodoItemRecord>> listTodosForBranch(
    String threadId, {
    String? headNodeId,
  });
  Future<String> rewindCheckpoint({
    required String workspaceRoot,
    required String checkpointId,
  });
  Future<List<EngineCheckpoint>> listCheckpoints(
    String threadId, {
    int limit = 50,
  });
  Future<Uint8List?> getCheckpointBlob(String checkpointId);
  Future<String?> setContextStartPin({
    required String threadId,
    String? nodeId,
  });
  Future<String?> getContextStartPin(String threadId);
  Future<EngineThread> generateThreadTitle(String threadId);
  Future<EngineNode> translateNode({
    required String threadId,
    required String nodeId,
    String? targetLanguage,
  });
  Future<EngineInspectedRequest> inspectNextRequest({
    required String threadId,
    required String draft,
  });
  Future<String> exportThread({
    required String threadId,
    required String format,
    String? branchScope,
    bool? includeThinking,
    bool? includeTools,
  });
  Future<int> importThreadsJson(String rawJson);
  Future<int> exportChatsZip(String destPath);
  Future<int> importChatsZip(String srcPath);
}

/// Providers, models, assistants, projects, wallet/prices, storage, OTA updates,
/// skills, MCP, memory, and scheduled jobs (`CatalogStore`).
abstract interface class EngineCatalogGateway
    implements EngineModelCatalogGateway {
  Future<List<EngineProvider>> listProviders();
  Future<EngineProvider> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    required String customIconPath,
    String? apiKey,
  });
  Future<EngineProvider> updateProvider({
    required String providerId,
    String? name,
    String? baseUrl,
    String? defaultModel,
    bool? isEnabled,
    bool? useServerStateCache,
    String? iconSlug,
    String? customIconPath,
  });
  Future<EngineProvider> setProviderApiKey({
    required String providerId,
    required String apiKey,
  });
  Future<EngineProvider> clearProviderApiKey(String providerId);
  Future<List<String>> getProviderApiKeys(String providerId);
  Future<void> deleteProvider(String providerId);
  Future<String> exportProviderShareCode({
    required String providerId,
    bool includeApiKey = false,
  });
  Future<EngineProvider> importProviderShareCode(String code);
  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  });
  List<EngineDialectDescriptor> dialectDescriptors();
  List<EngineProviderPreset> providerPresets();
  String defaultTitlePrompt();
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  );
  Future<void> refreshPrices();
  Future<int?> modelContextTokens(String providerId, String model);
  Future<List<EngineAssistant>> listAssistants();
  Future<EngineAssistant> createAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    required String defaultMode,
    required String badgeCode,
  });
  Future<EngineAssistant> updateAssistant({
    required String assistantId,
    String? name,
    String? roleSubtitle,
    String? systemPrompt,
    String? defaultMode,
    String? badgeCode,
    String? iconSlug,
    String? defaultProviderId,
    String? defaultModelId,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  });
  Future<void> deleteAssistant(String assistantId);
  Future<int> moveThreadsToProjectBatch(
    List<String> threadIds,
    String? projectId,
  );
  Future<EngineStorageStats> getStorageStats();
  Future<List<EngineStorageFileEntry>> listStorageFiles();
  Future<bool> deleteStorageFile(String relPath);
  Future<int> cleanUnusedStorageFiles();
  Future<void> backupDatabase(String destPath);
  Future<EngineRestoreDatabaseResult> restoreDatabase(String srcPath);
  Future<void> requestDataWipe();
  Future<bool> cancelDataWipe();
  Future<bool> dataWipePending();
  Future<int> getWalletDailySpendMicros();
  Future<EngineUpdateCheck> checkForUpdates({String? feedUrlOverride});
  Future<String> stageUpdate(String expectedVersion);
  Future<String> reinstallUpdate(String expectedVersion);
  Future<String?> pendingUpdateVersion();
  Future<String> installStagedUpdate();
  Future<List<EngineChatFile>> listChatFiles(String threadId);
  Future<List<EngineSkillIndex>> listAppSkills();
  Future<List<EngineSkillStateEntry>> listSkillsState({String? threadId});
  Future<EngineSkillStateEntry> setSkillEnabled({
    required String slug,
    required bool enabled,
    String? threadId,
  });
  Future<EngineSkillIndex> installSkill(String source);
  Future<EngineSkillIndex> saveReplyAsSkill({
    required String threadId,
    required String nodeId,
  });
  Future<void> removeAppSkill(String skillPath);
  Future<List<EngineSkillIndex>> discoverSkills({String? threadId});
  Future<String> loadSkillBody(String skillPath, {String? threadId});
  Future<void> setMcpToken({required String serverId, required String token});
  Future<bool> hasMcpToken(String serverId);
  Future<EngineMcpDiscoveryReport> discoverMcpServer(
    EngineMcpServerConfig server,
  );
  Future<EngineMcpRegistryPage> searchMcpRegistry(
    String query, {
    String? cursor,
  });
  Future<List<EngineMemoryEntry>> listMemoryEntries({String? scope});
  Future<EngineMemoryEntry> upsertMemoryEntry({
    String? id,
    required String scope,
    required String scopeId,
    required String key,
    required String content,
    bool pinned = false,
  });
  Future<void> deleteMemoryEntry(String entryId);
  Future<List<EngineCronJob>> listCronJobs();
  Future<EngineCronJob> upsertCronJob(EngineCronJob job);
  Future<void> deleteCronJob(String jobId);
  Future<String> startScheduledRun(EngineCronJob job);
}

/// Speech synthesis, live voice sessions, dictation transcription, and media pricing
/// overrides (`MediaVoiceStore`).
abstract interface class EngineMediaGateway {
  Future<List<int>> synthesizeSpeech({
    required String providerId,
    required String modelId,
    required String text,
    String? voice,
  });
  Future<String> startLiveVoiceSession({
    required String providerId,
    required String modelId,
    required String voice,
    required String systemPrompt,
  });
  Future<void> sendLiveVoicePcmChunk({
    required String sessionId,
    required String pcmBase64,
  });
  Future<void> stopLiveVoiceSession(String sessionId);
  Future<String> transcribeDictationAudio(List<int> wavBytes);
}

/// Persistent app settings and key-value preferences (`UiPrefsStore`).
abstract interface class EnginePrefsGateway
    implements EngineSettingsProjectionGateway {
  Future<EngineSettings> loadSettings();
  Future<EngineSettings> saveSettings(EngineSettings settings);
  Future<String> exportSettingsJson();
  Future<EngineSettings> importSettingsJson(
    String rawJson, {
    bool allowLoosening = false,
  });
  Future<EngineSettings> resetUserSettings();
  Future<String?> getKvMeta(String key);
  Future<void> setKvMeta(String key, String value);
}

/// Composite transport interface composing the five narrow domain gateways and isolating
/// Flutter widgets from native FFI loading during widget tests.
abstract interface class BistreEngineGateway
    implements
        EngineSessionGateway,
        EngineRewindGateway,
        EngineSubagentGateway,
        EngineThreadGateway,
        EngineCatalogGateway,
        EngineMediaGateway,
        EnginePrefsGateway {}
