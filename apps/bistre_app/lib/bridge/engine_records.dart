import '../features/shell/controller/ui_display_prefs.dart';
import 'default_models_config.dart';
import 'engine_harness_records.dart';
import 'engine_render_projection.dart';
import 'engine_settings_record.dart';
import 'engine_thread_records.dart';
import 'engine_todo_context_records.dart';

export 'default_models_config.dart';
export 'engine_settings_record.dart';
export 'engine_thread_records.dart';
export 'engine_todo_context_records.dart';

/// Summary returned after restoring a local SQLite backup.
class EngineRestoreDatabaseResult {
  const EngineRestoreDatabaseResult({
    required this.safetyBackupPath,
    required this.schemaVersion,
    required this.threadCount,
    required this.nodeCount,
    this.restoredAttachments = 0,
    this.restoredProviders = 0,
  });

  final String safetyBackupPath;
  final int schemaVersion, threadCount, nodeCount, restoredAttachments;
  final int restoredProviders;
}

class EngineThreadGoal {
  const EngineThreadGoal({
    required this.objective,
    required this.completed,
    this.summary = '',
    this.verification = '',
    this.status = 'active',
    this.checkCount = 0,
    this.maxChecks = 3,
    this.updatedAtMs = 0,
  });

  final String objective, summary, verification, status;
  final bool completed;
  final int checkCount, maxChecks, updatedAtMs;
}

class EngineChatFile {
  const EngineChatFile({
    required this.nodeId,
    required this.fromUser,
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
    required this.blobRelPath,
    required this.createdAtMs,
  });

  final String nodeId, name, mimeType, blobRelPath;
  final bool fromUser;
  final int sizeBytes, createdAtMs;

  EngineNodeAttachment get attachment => EngineNodeAttachment(
    name: name,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    blobRelPath: blobRelPath,
  );
}

class EngineRawExchange {
  const EngineRawExchange({
    required this.url,
    required this.requestBody,
    required this.response,
    required this.truncated,
  });

  final String url, requestBody, response;
  final bool truncated;
}

class EngineHealth {
  const EngineHealth({
    required this.coreVersion,
    required this.schemaVersion,
    required this.walModeActive,
    required this.threadCount,
    required this.nodeCount,
    required this.activeRuns,
    required this.statusKey,
    this.vaultState = 'unlocked',
    this.vaultDetail,
  });

  final String coreVersion, statusKey, vaultState;
  final String? vaultDetail;
  final int schemaVersion, threadCount, nodeCount, activeRuns;
  final bool walModeActive;
}

class EngineStorageStats {
  const EngineStorageStats({
    required this.dataDir,
    required this.dbSizeBytes,
    required this.coreVersion,
    required this.schemaVersion,
    required this.walModeActive,
    required this.threadCount,
    required this.nodeCount,
    required this.activeRuns,
  });

  final String dataDir, coreVersion;
  final int dbSizeBytes, schemaVersion, threadCount, nodeCount, activeRuns;
  final bool walModeActive;
}

class EngineUpdateCheck {
  const EngineUpdateCheck({
    required this.currentVersion,
    required this.latestVersion,
    required this.updateAvailable,
    required this.track,
    required this.ownershipMode,
    required this.signatureVerified,
    required this.activeRunsBlocking,
    required this.releaseNotes,
    required this.downloadUrl,
    required this.sha256Hex,
    required this.downloadSizeBytes,
    required this.checkedAtMs,
  });

  final String currentVersion, latestVersion, track, ownershipMode;
  final String releaseNotes, downloadUrl, sha256Hex;
  final bool updateAvailable, signatureVerified, activeRunsBlocking;
  final int downloadSizeBytes, checkedAtMs;
}

class EngineProvider {
  const EngineProvider({
    required this.id,
    required this.name,
    required this.dialect,
    required this.baseUrl,
    required this.defaultModel,
    required this.keyHint,
    required this.hasApiKey,
    required this.isEnabled,
    required this.isBuiltin,
    required this.useServerStateCache,
    this.iconSlug = '',
    this.customIconPath = '',
    required this.createdAtMs,
    required this.updatedAtMs,
    this.isLocal = false,
    this.requiresApiKey = true,
  });

  final String id, name, dialect, baseUrl, defaultModel, keyHint;
  final String iconSlug, customIconPath;
  final bool isLocal, requiresApiKey, hasApiKey, isEnabled, isBuiltin;
  final bool useServerStateCache;
  final int createdAtMs, updatedAtMs;

  bool get hasCredentials => hasApiKey || !requiresApiKey;
  bool get isReady => isEnabled && hasCredentials;
}

class EngineProviderModel {
  const EngineProviderModel({
    required this.id,
    required this.displayName,
    this.catalog,
  });
  final String id, displayName;
  final EngineModelCatalogInfo? catalog;

  EngineProviderModel withCatalog(EngineModelCatalogInfo? next) =>
      EngineProviderModel(id: id, displayName: displayName, catalog: next);
}

class EngineAssistant {
  const EngineAssistant({
    required this.id,
    required this.name,
    required this.roleSubtitle,
    required this.systemPrompt,
    required this.defaultMode,
    required this.badgeCode,
    this.iconSlug = '',
    this.defaultProviderId = '',
    this.defaultModelId = '',
    this.temperatureMilli,
    this.maxOutputTokens,
    this.topPMilli,
    required this.isBuiltin,
    required this.createdAtMs,
  });

  final String id, name, roleSubtitle, systemPrompt, defaultMode, badgeCode;
  final String iconSlug, defaultProviderId, defaultModelId;
  final int? temperatureMilli, maxOutputTokens, topPMilli;
  final bool isBuiltin;
  final int createdAtMs;
}

/// Pipelined startup payload collapsing initial WAL reads into one RPC.
class EngineBootSnapshot {
  const EngineBootSnapshot({
    required this.health,
    required this.settings,
    required this.providers,
    required this.assistants,
    required this.threads,
    this.uiPrefs = const UiDisplayPrefs(),
    this.uiSidebarTab,
    this.defaultModels = const DefaultModelsConfig(),
    this.activeThreadId,
    this.activeNodes = const [],
    this.activeHasEarlierNodes = false,
    this.activeThreadSpendMicros,
    this.activePendingSteering = const [],
    this.activeContextStartPin,
    this.activeCheckpoints = const [],
    this.activeDraft,
    this.activeRenderProjection,
    this.activeHistoryRev = 0,
    this.activePinnedNodeIds = const [],
    this.activePinnedNodes = const [],
    this.activeReplyPrefill,
    this.activeSpendLimitMicros,
    this.activeExcludedNodeIds = const [],
    this.activePersistentOverride,
    this.activeTodos = const [],
    this.activeBackgroundTasks = const [],
    this.activeGoal,
    this.eventCursor = 0,
  });

  final EngineHealth health;
  final EngineSettings settings;
  final List<EngineProvider> providers;
  final List<EngineAssistant> assistants;
  final List<EngineThread> threads;
  final UiDisplayPrefs uiPrefs;
  final String? uiSidebarTab, activeThreadId;
  final DefaultModelsConfig defaultModels;
  final List<EngineNode> activeNodes;
  final bool activeHasEarlierNodes;
  final int? activeThreadSpendMicros;
  final List<EngineSteeringMessage> activePendingSteering;
  final String? activeContextStartPin, activeDraft;
  final List<EngineCheckpoint> activeCheckpoints;
  final EngineRenderProjection? activeRenderProjection;
  final int activeHistoryRev;
  final List<String> activePinnedNodeIds;
  final List<EngineNode> activePinnedNodes;
  final String? activeReplyPrefill;
  final int? activeSpendLimitMicros;
  final List<String> activeExcludedNodeIds;
  final bool? activePersistentOverride;
  final List<EngineTodoItemRecord> activeTodos;
  final List<EngineBackgroundTask> activeBackgroundTasks;
  final EngineThreadGoal? activeGoal;
  final int eventCursor;
}

/// Coalesced text delta slice targeting one assistant node inside a `delta_batch` event.
final class DeltaChunk {
  const DeltaChunk({required this.nodeId, required this.textDelta});
  final String nodeId, textDelta;
}
