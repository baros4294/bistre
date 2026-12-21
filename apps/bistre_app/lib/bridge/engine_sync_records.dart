import 'dart:convert';

import 'api.dart' as frb;
import 'engine_settings_record.dart';

/// Non-secret snapshot sync configuration and status returned by `get_sync_config` /
/// `save_sync_config`. Passwords, S3 secret keys, and cached passphrases stay in the OS vault.
class EngineSyncConfig {
  const EngineSyncConfig({
    this.backend = 'disabled',
    this.endpoint = '',
    this.remotePrefix = 'bistre',
    this.username = '',
    this.bucket = '',
    this.region = 'us-east-1',
    this.includeProviders = false,
    this.rememberPassphrase = false,
    this.hasCredentials = false,
    this.hasCachedPassphrase = false,
    this.deviceId = '',
    this.lastSyncedRevision = 0,
    this.lastSyncedAtMs = 0,
    this.lastSyncedHash = '',
  });

  final String backend;
  final String endpoint;
  final String remotePrefix;
  final String username;
  final String bucket;
  final String region;
  final bool includeProviders;
  final bool rememberPassphrase;
  final bool hasCredentials;
  final bool hasCachedPassphrase;
  final String deviceId;
  final int lastSyncedRevision;
  final int lastSyncedAtMs;
  final String lastSyncedHash;

  static EngineSyncConfig fromJson(Map<String, Object?> m) => EngineSyncConfig(
    backend: jsonStr(m, 'backend', 'disabled'),
    endpoint: jsonStr(m, 'endpoint'),
    remotePrefix: jsonStr(m, 'remote_prefix', 'bistre'),
    username: jsonStr(m, 'username'),
    bucket: jsonStr(m, 'bucket'),
    region: jsonStr(m, 'region', 'us-east-1'),
    includeProviders: jsonBool(m, 'include_providers'),
    rememberPassphrase: jsonBool(m, 'remember_passphrase'),
    hasCredentials: jsonBool(m, 'has_credentials'),
    hasCachedPassphrase: jsonBool(m, 'has_cached_passphrase'),
    deviceId: jsonStr(m, 'device_id'),
    lastSyncedRevision: jsonInt(m, 'last_synced_revision'),
    lastSyncedAtMs: jsonInt(m, 'last_synced_at_ms'),
    lastSyncedHash: jsonStr(m, 'last_synced_hash'),
  );
}

/// Input payload for updating snapshot sync settings and optional vault-stored credentials.
class EngineSyncConfigInput {
  const EngineSyncConfigInput({
    required this.backend,
    required this.endpoint,
    required this.remotePrefix,
    required this.username,
    required this.bucket,
    required this.region,
    required this.includeProviders,
    required this.rememberPassphrase,
    this.secret,
    this.clearSecret = false,
    this.cachedPassphrase,
    this.clearCachedPassphrase = false,
  });

  final String backend;
  final String endpoint;
  final String remotePrefix;
  final String username;
  final String bucket;
  final String region;
  final bool includeProviders;
  final bool rememberPassphrase;
  final String? secret;
  final bool clearSecret;
  final String? cachedPassphrase;
  final bool clearCachedPassphrase;

  Map<String, Object?> toJson() => <String, Object?>{
    'backend': backend,
    'endpoint': endpoint,
    'remote_prefix': remotePrefix,
    'username': username,
    'bucket': bucket,
    'region': region,
    'include_providers': includeProviders,
    'remember_passphrase': rememberPassphrase,
    'secret': secret,
    'clear_secret': clearSecret,
    'cached_passphrase': cachedPassphrase,
    'clear_cached_passphrase': clearCachedPassphrase,
  };
}

/// Remote manifest JSON written beside encrypted snapshot objects for conflict detection.
class EngineRemoteSyncManifest {
  const EngineRemoteSyncManifest({
    required this.formatVersion,
    required this.revision,
    required this.deviceId,
    required this.timestampMs,
    required this.schemaVersion,
    required this.snapshotObject,
    required this.contentHash,
    required this.ciphertextBytes,
    required this.includesProviders,
  });

  final int formatVersion;
  final int revision;
  final String deviceId;
  final int timestampMs;
  final int schemaVersion;
  final String snapshotObject;
  final String contentHash;
  final int ciphertextBytes;
  final bool includesProviders;

  static EngineRemoteSyncManifest fromJson(Map<String, Object?> m) =>
      EngineRemoteSyncManifest(
        formatVersion: jsonInt(m, 'format_version', 1),
        revision: jsonInt(m, 'revision'),
        deviceId: jsonStr(m, 'device_id'),
        timestampMs: jsonInt(m, 'timestamp_ms'),
        schemaVersion: jsonInt(m, 'schema_version'),
        snapshotObject: jsonStr(m, 'snapshot_object'),
        contentHash: jsonStr(m, 'content_hash'),
        ciphertextBytes: jsonInt(m, 'ciphertext_bytes'),
        includesProviders: jsonBool(m, 'includes_providers'),
      );
}

/// Summary returned after restoring a local SQLite backup or unpacked sync snapshot.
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
  final int schemaVersion;
  final int threadCount;
  final int nodeCount;
  final int restoredAttachments;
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

/// Result of testing connectivity to the configured WebDAV or S3 sync backend.
class EngineSyncTestResult {
  const EngineSyncTestResult({
    required this.reachable,
    required this.hasRemoteSnapshot,
    this.remoteManifest,
  });

  final bool reachable;
  final bool hasRemoteSnapshot;
  final EngineRemoteSyncManifest? remoteManifest;

  static EngineSyncTestResult fromJson(Map<String, Object?> m) {
    final rawManifest = m['remote_manifest'];
    return EngineSyncTestResult(
      reachable: jsonBool(m, 'reachable'),
      hasRemoteSnapshot: jsonBool(m, 'has_remote_snapshot'),
      remoteManifest: rawManifest is Map<String, Object?>
          ? EngineRemoteSyncManifest.fromJson(rawManifest)
          : null,
    );
  }
}

/// Outcome of pushing an encrypted workspace snapshot to the remote backend.
class EngineSyncPushResult {
  const EngineSyncPushResult({
    required this.status,
    this.manifest,
    this.remoteManifest,
  });

  final String status;
  final EngineRemoteSyncManifest? manifest;
  final EngineRemoteSyncManifest? remoteManifest;

  bool get isConflict => status == 'conflict';

  static EngineSyncPushResult fromJson(Map<String, Object?> m) {
    final rawManifest = m['manifest'];
    final rawRemote = m['remote_manifest'];
    return EngineSyncPushResult(
      status: jsonStr(m, 'status'),
      manifest: rawManifest is Map<String, Object?>
          ? EngineRemoteSyncManifest.fromJson(rawManifest)
          : null,
      remoteManifest: rawRemote is Map<String, Object?>
          ? EngineRemoteSyncManifest.fromJson(rawRemote)
          : null,
    );
  }
}

/// Outcome of pulling and restoring an encrypted workspace snapshot from the remote backend.
class EngineSyncPullResult {
  const EngineSyncPullResult({required this.manifest, required this.restore});

  final EngineRemoteSyncManifest manifest;
  final EngineRestoreDatabaseResult restore;

  static EngineSyncPullResult fromJson(Map<String, Object?> m) =>
      EngineSyncPullResult(
        manifest: EngineRemoteSyncManifest.fromJson(
          m['manifest']! as Map<String, Object?>,
        ),
        restore: EngineRestoreDatabaseResult.fromJson(
          m['restore']! as Map<String, Object?>,
        ),
      );
}

/// Mixin implementing database backup, restore, and snapshot sync RPCs on [FrbBistreEngineGateway].
mixin FrbSyncRpcMixin {
  Future<T> _syncObj<T>(
    String method,
    List<Object?> params,
    T Function(Map<String, Object?>) parse,
  ) async {
    final raw = await frb.rpcCall(
      method: method,
      paramsJson: params.isEmpty ? 'null' : jsonEncode(params),
    );
    return parse(jsonDecode(raw)! as Map<String, Object?>);
  }

  Future<void> backupDatabase(String destPath) => frb.rpcCall(
    method: 'backup_database',
    paramsJson: jsonEncode(<Object?>[destPath]),
  );
  Future<EngineRestoreDatabaseResult> restoreDatabase(String srcPath) =>
      _syncObj('restore_database', [
        srcPath,
      ], EngineRestoreDatabaseResult.fromJson);
  Future<EngineSyncConfig> getSyncConfig() =>
      _syncObj('get_sync_config', const [], EngineSyncConfig.fromJson);
  Future<EngineSyncConfig> saveSyncConfig(EngineSyncConfigInput input) =>
      _syncObj('save_sync_config', [input.toJson()], EngineSyncConfig.fromJson);
  Future<EngineSyncTestResult> testSyncConnection() =>
      _syncObj('test_sync_connection', const [], EngineSyncTestResult.fromJson);
  Future<EngineSyncPushResult> pushSyncSnapshot({
    String? passphrase,
    bool forceOverwrite = false,
  }) => _syncObj('push_sync_snapshot', [
    passphrase,
    forceOverwrite,
  ], EngineSyncPushResult.fromJson);
  Future<EngineSyncPullResult> pullSyncSnapshot({String? passphrase}) =>
      _syncObj('pull_sync_snapshot', [
        passphrase,
      ], EngineSyncPullResult.fromJson);
}
