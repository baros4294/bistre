import 'dart:convert' show jsonDecode;

import 'engine_harness_records.dart';
import 'engine_render_projection.dart';
import 'engine_settings_record.dart';
import 'engine_thread_records.dart';
import 'engine_todo_context_records.dart';

export 'engine_prompt_record.dart'
    show EnginePromptGateway, EnginePromptTemplate, FrbPromptRpcMixin;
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

  static EngineRestoreDatabaseResult fromJson(Map<String, Object?> m) =>
      EngineRestoreDatabaseResult(
        safetyBackupPath: jsonStr(m, 'safety_backup_path'),
        schemaVersion: jsonInt(m, 'schema_version'),
        threadCount: jsonInt(m, 'thread_count'),
        nodeCount: jsonInt(m, 'node_count'),
        restoredAttachments: jsonInt(m, 'restored_attachments'),
        restoredProviders: jsonInt(m, 'restored_providers'),
      );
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

  EngineThreadGoal.fromJson(Map<String, Object?> m)
    : objective = jsonStr(m, 'objective'),
      completed = jsonBool(m, 'completed'),
      summary = jsonStr(m, 'summary'),
      verification = jsonStr(m, 'verification'),
      status = jsonStr(m, 'status', 'active'),
      checkCount = jsonInt(m, 'check_count'),
      maxChecks = jsonInt(m, 'max_checks', 3),
      updatedAtMs = jsonInt(m, 'updated_at_ms');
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

  EngineChatFile.fromJson(Map<String, Object?> m)
    : nodeId = jsonStr(m, 'node_id'),
      fromUser = jsonBool(m, 'from_user'),
      name = jsonStr(m, 'name'),
      mimeType = jsonStr(m, 'mime_type'),
      sizeBytes = jsonInt(m, 'size_bytes'),
      blobRelPath = jsonStr(m, 'blob_rel_path'),
      createdAtMs = jsonInt(m, 'created_at_ms');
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

  EngineRawExchange.fromJson(Map<String, Object?> m)
    : url = jsonStr(m, 'url'),
      requestBody = jsonStr(m, 'request_body'),
      response = jsonStr(m, 'response'),
      truncated = jsonBool(m, 'truncated');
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

  EngineHealth.fromJson(Map<String, Object?> m)
    : coreVersion = jsonStr(m, 'core_version'),
      schemaVersion = jsonInt(m, 'schema_version'),
      walModeActive = jsonBool(m, 'wal_mode_active'),
      threadCount = jsonInt(m, 'thread_count'),
      nodeCount = jsonInt(m, 'node_count'),
      activeRuns = jsonInt(m, 'active_runs'),
      statusKey = jsonStr(m, 'status_key'),
      vaultState = jsonStr(m, 'vault_state', 'unlocked'),
      vaultDetail = m['vault_detail'] as String?;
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

  EngineStorageStats.fromJson(Map<String, Object?> m)
    : dataDir = jsonStr(m, 'data_dir'),
      dbSizeBytes = jsonInt(m, 'db_size_bytes'),
      coreVersion = jsonStr(m, 'core_version'),
      schemaVersion = jsonInt(m, 'schema_version'),
      walModeActive = jsonBool(m, 'wal_mode_active'),
      threadCount = jsonInt(m, 'thread_count'),
      nodeCount = jsonInt(m, 'node_count'),
      activeRuns = jsonInt(m, 'active_runs');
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

  EngineUpdateCheck.fromJson(Map<String, Object?> m)
    : currentVersion = jsonStr(m, 'current_version'),
      latestVersion = jsonStr(m, 'latest_version'),
      updateAvailable = jsonBool(m, 'update_available'),
      track = jsonStr(m, 'track'),
      ownershipMode = jsonStr(m, 'ownership_mode'),
      signatureVerified = jsonBool(m, 'signature_verified'),
      activeRunsBlocking = jsonBool(m, 'active_runs_blocking'),
      releaseNotes = jsonStr(m, 'release_notes'),
      downloadUrl = jsonStr(m, 'download_url'),
      sha256Hex = jsonStr(m, 'sha256_hex'),
      downloadSizeBytes = jsonInt(m, 'download_size_bytes'),
      checkedAtMs = jsonInt(m, 'checked_at_ms');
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

  EngineProvider.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      name = jsonStr(m, 'name'),
      dialect = jsonStr(m, 'dialect'),
      baseUrl = jsonStr(m, 'base_url'),
      defaultModel = jsonStr(m, 'default_model'),
      keyHint = jsonStr(m, 'key_hint'),
      hasApiKey = jsonBool(m, 'has_api_key'),
      isEnabled = jsonBool(m, 'is_enabled'),
      isBuiltin = jsonBool(m, 'is_builtin'),
      useServerStateCache = jsonBool(m, 'use_server_state_cache'),
      iconSlug = jsonStr(m, 'icon_slug'),
      customIconPath = jsonStr(m, 'custom_icon_path'),
      createdAtMs = jsonInt(m, 'created_at_ms'),
      updatedAtMs = jsonInt(m, 'updated_at_ms'),
      isLocal = jsonBool(m, 'is_local'),
      requiresApiKey = jsonBool(m, 'requires_api_key', true);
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

  EngineProviderModel.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      displayName = jsonStr(m, 'display_name'),
      catalog = m['catalog'] is Map<Object?, Object?>
          ? EngineModelCatalogInfo.fromJson(
              (m['catalog']! as Map<Object?, Object?>).cast<String, Object?>(),
            )
          : null;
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

  EngineAssistant.fromJson(Map<String, Object?> m)
    : id = jsonStr(m, 'id'),
      name = jsonStr(m, 'name'),
      roleSubtitle = jsonStr(m, 'role_subtitle'),
      systemPrompt = jsonStr(m, 'system_prompt'),
      defaultMode = jsonStr(m, 'default_mode', 'act'),
      badgeCode = jsonStr(m, 'badge_code'),
      iconSlug = jsonStr(m, 'icon_slug'),
      defaultProviderId = jsonStr(m, 'default_provider_id'),
      defaultModelId = jsonStr(m, 'default_model_id'),
      temperatureMilli = jsonOptInt(m, 'temperature_milli'),
      maxOutputTokens = jsonOptInt(m, 'max_output_tokens'),
      topPMilli = jsonOptInt(m, 'top_p_milli'),
      isBuiltin = jsonBool(m, 'is_builtin'),
      createdAtMs = jsonInt(m, 'created_at_ms');
}

/// Pipelined startup payload collapsing initial WAL reads into one RPC.
class EngineBootSnapshot {
  const EngineBootSnapshot({
    required this.health,
    required this.settings,
    required this.providers,
    required this.assistants,
    required this.threads,
    this.uiPrefsJson,
    this.defaultModelsJson,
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
  final String? uiPrefsJson, defaultModelsJson, activeThreadId;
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

  static EngineThreadGoal? _decodeGoalJson(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, Object?>
          ? EngineThreadGoal.fromJson(decoded)
          : null;
    } on FormatException {
      return null;
    }
  }

  static EngineBootSnapshot fromJson(Map<String, Object?> m) =>
      EngineBootSnapshot(
        health: EngineHealth.fromJson(
          m['health'] is Map<String, Object?>
              ? m['health']! as Map<String, Object?>
              : const {'wal_mode_active': true, 'status_key': 'ok'},
        ),
        settings: m['settings'] is Map<String, Object?>
            ? EngineSettings.fromJson(m['settings']! as Map<String, Object?>)
            : const EngineSettings(),
        providers: jsonMapList(m['providers'], EngineProvider.fromJson),
        assistants: jsonMapList(m['assistants'], EngineAssistant.fromJson),
        threads: jsonMapList(m['threads'], EngineThread.fromJson),
        uiPrefsJson: m['ui_prefs_json'] as String?,
        defaultModelsJson: m['default_models_json'] as String?,
        activeThreadId: m['active_thread_id'] as String?,
        activeNodes: jsonMapList(m['active_nodes'], EngineNode.fromJson),
        activeHasEarlierNodes: jsonBool(m, 'active_has_earlier_nodes'),
        activeThreadSpendMicros: jsonOptInt(m, 'active_thread_spend_micros'),
        activePendingSteering: jsonMapList(
          m['active_pending_steering'],
          EngineSteeringMessage.fromJson,
        ),
        activeContextStartPin: m['active_context_start_pin'] as String?,
        activeCheckpoints: jsonMapList(
          m['active_checkpoints'],
          EngineCheckpoint.fromJson,
        ),
        activeDraft: m['active_draft'] as String?,
        activeRenderProjection:
            m['active_render_projection'] is Map<String, Object?>
            ? EngineRenderProjection.fromJson(
                m['active_render_projection']! as Map<String, Object?>,
              )
            : null,
        activeHistoryRev: jsonInt(m, 'active_history_rev'),
        activePinnedNodeIds: jsonStrList(m, 'active_pinned_node_ids'),
        activePinnedNodes: jsonMapList(
          m['active_pinned_nodes'],
          EngineNode.fromJson,
        ),
        activeReplyPrefill: m['active_reply_prefill'] as String?,
        activeSpendLimitMicros: jsonOptInt(m, 'active_spend_limit_micros'),
        activeExcludedNodeIds: jsonStrList(m, 'active_excluded_node_ids'),
        activePersistentOverride: m['active_persistent_override'] as bool?,
        activeTodos: jsonMapList(
          m['active_todos'],
          EngineTodoItemRecord.fromJson,
        ),
        activeBackgroundTasks: jsonMapList(
          m['active_background_tasks'],
          EngineBackgroundTask.fromJson,
        ),
        activeGoal: _decodeGoalJson(m['active_goal_json']),
        eventCursor: jsonInt(m, 'event_cursor'),
      );
}

/// Coalesced text delta slice targeting one assistant node inside a `delta_batch` event.
final class DeltaChunk {
  const DeltaChunk({required this.nodeId, required this.textDelta});
  final String nodeId, textDelta;

  static List<DeltaChunk> coalesceFromJson(Object? raw) {
    if (raw is! List<Object?> || raw.isEmpty) return const [];
    final out = <DeltaChunk>[];
    String? openNode;
    final buf = StringBuffer();
    for (final item in raw) {
      if (item is! Map<String, Object?>) continue;
      final nid = jsonStr(item, 'node_id'), delta = jsonStr(item, 'text_delta');
      if (openNode != null && openNode != nid) {
        out.add(DeltaChunk(nodeId: openNode, textDelta: buf.toString()));
        buf.clear();
      }
      openNode = nid;
      buf.write(delta);
    }
    if (openNode != null)
      out.add(DeltaChunk(nodeId: openNode, textDelta: buf.toString()));
    return out;
  }
}
