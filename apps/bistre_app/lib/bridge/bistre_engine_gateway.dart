import 'dart:convert';
import 'dart:typed_data';

import '../platform/vault_key_contract.dart';
import 'api.dart' as frb;
import 'engine_catalog_rpc.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_local_stt_records.dart';
import 'engine_records.dart';
import 'engine_thread_gateway.dart';
import 'engine_usage.dart';
import 'record_bin.dart';

export 'engine_render_projection.dart';
export 'engine_thread_gateway.dart';
export 'engine_thread_snapshot.dart';

/// Runtime vault unlock and confirmed archive/reset gateway surface.
abstract interface class EngineVaultGateway {
  Future<String> unlockVault({String? keyBase64});
  Future<String> resetVault({required bool confirm, String? keyBase64});
}

/// Mixin implementing `unlock_vault`, `reset_vault`, and vault-keyed runtime init.
mixin FrbVaultRpcMixin implements EngineVaultGateway {
  Future<EngineHealth> initRuntimeWithVaultKey(
    String dataDir, {
    Future<AndroidVaultKeyResult>? preloadedKey,
  }) async {
    final keyResult = await (preloadedKey ?? VaultKeyHooks.obtainKey());
    VaultKeyHooks.markDeferredVaultPending(
      keyResult is AndroidVaultKeyDeferred,
    );
    final key = keyResult is AndroidVaultKeyReady ? keyResult.bytes : null;
    try {
      await frb.initRuntime(dataDir: dataDir, vaultKey: key);
      final health = await frbRpcBin('health', decodeHealthBin);
      if (keyResult is AndroidVaultKeyFailure) {
        return EngineHealth(
          coreVersion: health.coreVersion,
          schemaVersion: health.schemaVersion,
          walModeActive: health.walModeActive,
          threadCount: health.threadCount,
          nodeCount: health.nodeCount,
          activeRuns: health.activeRuns,
          statusKey: health.statusKey,
          vaultState: health.vaultState,
          vaultDetail: keyResult.diagnosticDetail,
        );
      }
      return health;
    } finally {
      wipeVaultKeyBytes(key);
    }
  }

  @override
  Future<String> unlockVault({String? keyBase64}) async => frbRpcStr(
    'unlock_vault',
    [keyBase64 ?? await _resolveAndroidVaultKeyBase64()],
  );

  @override
  Future<String> resetVault({required bool confirm, String? keyBase64}) async =>
      frbRpcStr('reset_vault', [
        confirm,
        keyBase64 ?? await _resolveAndroidVaultKeyBase64(),
      ]);

  Future<String?> _resolveAndroidVaultKeyBase64() async =>
      switch (await VaultKeyHooks.obtainKey()) {
        AndroidVaultKeyNotApplicable() || AndroidVaultKeyDeferred() => null,
        AndroidVaultKeyReady(:final bytes) => _encodeAndWipe(bytes),
        AndroidVaultKeyFailure(:final diagnosticDetail) => throw StateError(
          'Android vault key unavailable: $diagnosticDetail',
        ),
      };

  String _encodeAndWipe(Uint8List bytes) {
    try {
      return base64Encode(bytes);
    } finally {
      wipeVaultKeyBytes(bytes);
    }
  }
}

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
  Future<List<EngineRunStep>> listRunSteps(String runId);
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
  Future<WalletSpendBreakdown> walletSpendBreakdown({required int sinceUnixMs});
  Future<String> exportWalletLedger({
    required int sinceUnixMs,
    required String format,
  });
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
    required Uint8List pcmBytes,
  });
  Future<void> stopLiveVoiceSession(String sessionId);
  Future<String> transcribeDictationAudio(List<int> wavBytes);
  Future<EngineLocalSttStatus> localSttStatus();
  Future<EngineLocalSttStatus> localSttDownloadModel(String modelId);
  Future<EngineLocalSttStatus> localSttCancelDownload(String modelId);
  Future<EngineLocalSttStatus> localSttSelectModel(String modelId);
  Future<EngineLocalSttStatus> localSttRemoveModel(String modelId);
  Future<EngineLocalSttStatus> localSttUnload();
}

/// Persistent app settings and key-value preferences (`UiPrefsStore`).
abstract interface class EnginePrefsGateway
    implements EngineSettingsProjectionGateway {
  Future<EngineSettings> loadSettings();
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
