import 'engine_settings_record.dart';
import 'engine_thread_records.dart';

export 'engine_settings_record.dart' show EngineSettings;
export 'engine_thread_records.dart';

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

  static EngineThreadGoal fromJson(Map<String, Object?> m) => EngineThreadGoal(
    objective: jsonStr(m, 'objective'),
    completed: jsonBool(m, 'completed'),
    summary: jsonStr(m, 'summary'),
    verification: jsonStr(m, 'verification'),
    status: jsonStr(m, 'status', 'active'),
    checkCount: jsonInt(m, 'check_count'),
    maxChecks: jsonInt(m, 'max_checks', 3),
    updatedAtMs: jsonInt(m, 'updated_at_ms'),
  );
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

  static EngineChatFile fromJson(Map<String, Object?> m) => EngineChatFile(
    nodeId: jsonStr(m, 'node_id'),
    fromUser: jsonBool(m, 'from_user'),
    name: jsonStr(m, 'name'),
    mimeType: jsonStr(m, 'mime_type'),
    sizeBytes: jsonInt(m, 'size_bytes'),
    blobRelPath: jsonStr(m, 'blob_rel_path'),
    createdAtMs: jsonInt(m, 'created_at_ms'),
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

  static EngineRawExchange fromJson(Map<String, Object?> m) =>
      EngineRawExchange(
        url: jsonStr(m, 'url'),
        requestBody: jsonStr(m, 'request_body'),
        response: jsonStr(m, 'response'),
        truncated: jsonBool(m, 'truncated'),
      );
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
  });

  final String coreVersion, statusKey;
  final int schemaVersion, threadCount, nodeCount, activeRuns;
  final bool walModeActive;

  static EngineHealth fromJson(Map<String, Object?> m) => EngineHealth(
    coreVersion: jsonStr(m, 'core_version'),
    schemaVersion: jsonInt(m, 'schema_version'),
    walModeActive: jsonBool(m, 'wal_mode_active'),
    threadCount: jsonInt(m, 'thread_count'),
    nodeCount: jsonInt(m, 'node_count'),
    activeRuns: jsonInt(m, 'active_runs'),
    statusKey: jsonStr(m, 'status_key'),
  );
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

  static EngineStorageStats fromJson(Map<String, Object?> m) =>
      EngineStorageStats(
        dataDir: jsonStr(m, 'data_dir'),
        dbSizeBytes: jsonInt(m, 'db_size_bytes'),
        coreVersion: jsonStr(m, 'core_version'),
        schemaVersion: jsonInt(m, 'schema_version'),
        walModeActive: jsonBool(m, 'wal_mode_active'),
        threadCount: jsonInt(m, 'thread_count'),
        nodeCount: jsonInt(m, 'node_count'),
        activeRuns: jsonInt(m, 'active_runs'),
      );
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

  static EngineUpdateCheck fromJson(Map<String, Object?> m) =>
      EngineUpdateCheck(
        currentVersion: jsonStr(m, 'current_version'),
        latestVersion: jsonStr(m, 'latest_version'),
        updateAvailable: jsonBool(m, 'update_available'),
        track: jsonStr(m, 'track'),
        ownershipMode: jsonStr(m, 'ownership_mode'),
        signatureVerified: jsonBool(m, 'signature_verified'),
        activeRunsBlocking: jsonBool(m, 'active_runs_blocking'),
        releaseNotes: jsonStr(m, 'release_notes'),
        downloadUrl: jsonStr(m, 'download_url'),
        sha256Hex: jsonStr(m, 'sha256_hex'),
        downloadSizeBytes: jsonInt(m, 'download_size_bytes'),
        checkedAtMs: jsonInt(m, 'checked_at_ms'),
      );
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

  bool get isReady => isEnabled && (!requiresApiKey || hasApiKey);

  static EngineProvider fromJson(Map<String, Object?> m) => EngineProvider(
    id: jsonStr(m, 'id'),
    name: jsonStr(m, 'name'),
    dialect: jsonStr(m, 'dialect'),
    baseUrl: jsonStr(m, 'base_url'),
    defaultModel: jsonStr(m, 'default_model'),
    keyHint: jsonStr(m, 'key_hint'),
    hasApiKey: jsonBool(m, 'has_api_key'),
    isEnabled: jsonBool(m, 'is_enabled'),
    isBuiltin: jsonBool(m, 'is_builtin'),
    useServerStateCache: jsonBool(m, 'use_server_state_cache'),
    iconSlug: jsonStr(m, 'icon_slug'),
    customIconPath: jsonStr(m, 'custom_icon_path'),
    createdAtMs: jsonInt(m, 'created_at_ms'),
    updatedAtMs: jsonInt(m, 'updated_at_ms'),
    isLocal: jsonBool(m, 'is_local'),
    requiresApiKey: jsonBool(m, 'requires_api_key', true),
  );
}

class EngineProviderModel {
  const EngineProviderModel({required this.id, required this.displayName});
  final String id, displayName;

  static EngineProviderModel fromJson(Map<String, Object?> m) =>
      EngineProviderModel(
        id: jsonStr(m, 'id'),
        displayName: jsonStr(m, 'display_name'),
      );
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

  static EngineAssistant fromJson(Map<String, Object?> m) => EngineAssistant(
    id: jsonStr(m, 'id'),
    name: jsonStr(m, 'name'),
    roleSubtitle: jsonStr(m, 'role_subtitle'),
    systemPrompt: jsonStr(m, 'system_prompt'),
    defaultMode: jsonStr(m, 'default_mode', 'act'),
    badgeCode: jsonStr(m, 'badge_code'),
    iconSlug: jsonStr(m, 'icon_slug'),
    defaultProviderId: jsonStr(m, 'default_provider_id'),
    defaultModelId: jsonStr(m, 'default_model_id'),
    temperatureMilli: jsonOptInt(m, 'temperature_milli'),
    maxOutputTokens: jsonOptInt(m, 'max_output_tokens'),
    topPMilli: jsonOptInt(m, 'top_p_milli'),
    isBuiltin: jsonBool(m, 'is_builtin'),
    createdAtMs: jsonInt(m, 'created_at_ms'),
  );
}
