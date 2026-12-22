import 'engine_settings_record.dart';
import 'engine_thread_records.dart' show frbRpcObj, frbRpcRaw;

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

  final String backend, endpoint, remotePrefix, username, bucket, region;
  final String deviceId, lastSyncedHash;
  final bool includeProviders, rememberPassphrase, hasCredentials;
  final bool hasCachedPassphrase;
  final int lastSyncedRevision, lastSyncedAtMs;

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

  final String backend, endpoint, remotePrefix, username, bucket, region;
  final bool includeProviders, rememberPassphrase, clearSecret;
  final bool clearCachedPassphrase;
  final String? secret, cachedPassphrase;

  Map<String, Object?> toJson() => {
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

  final int formatVersion, revision, timestampMs, schemaVersion;
  final int ciphertextBytes;
  final String deviceId, snapshotObject, contentHash;
  final bool includesProviders;

  static EngineRemoteSyncManifest? tryFromJson(Object? raw) =>
      raw is Map<String, Object?> ? fromJson(raw) : null;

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

/// Result of testing connectivity to the configured WebDAV or S3 sync backend.
class EngineSyncTestResult {
  const EngineSyncTestResult({
    required this.reachable,
    required this.hasRemoteSnapshot,
    this.remoteManifest,
  });

  final bool reachable, hasRemoteSnapshot;
  final EngineRemoteSyncManifest? remoteManifest;

  static EngineSyncTestResult fromJson(Map<String, Object?> m) =>
      EngineSyncTestResult(
        reachable: jsonBool(m, 'reachable'),
        hasRemoteSnapshot: jsonBool(m, 'has_remote_snapshot'),
        remoteManifest: EngineRemoteSyncManifest.tryFromJson(
          m['remote_manifest'],
        ),
      );
}

/// Outcome of pushing an encrypted workspace snapshot to the remote backend.
class EngineSyncPushResult {
  const EngineSyncPushResult({
    required this.status,
    this.manifest,
    this.remoteManifest,
  });

  final String status;
  final EngineRemoteSyncManifest? manifest, remoteManifest;

  bool get isConflict => status == 'conflict';

  static EngineSyncPushResult fromJson(Map<String, Object?> m) =>
      EngineSyncPushResult(
        status: jsonStr(m, 'status'),
        manifest: EngineRemoteSyncManifest.tryFromJson(m['manifest']),
        remoteManifest: EngineRemoteSyncManifest.tryFromJson(
          m['remote_manifest'],
        ),
      );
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
  Future<void> backupDatabase(String destPath) =>
      frbRpcRaw('backup_database', [destPath]);
  Future<EngineRestoreDatabaseResult> restoreDatabase(String srcPath) =>
      frbRpcObj('restore_database', EngineRestoreDatabaseResult.fromJson, [
        srcPath,
      ]);
  Future<EngineSyncConfig> getSyncConfig() =>
      frbRpcObj('get_sync_config', EngineSyncConfig.fromJson);
  Future<EngineSyncConfig> saveSyncConfig(EngineSyncConfigInput input) =>
      frbRpcObj('save_sync_config', EngineSyncConfig.fromJson, [
        input.toJson(),
      ]);
  Future<EngineSyncTestResult> testSyncConnection() =>
      frbRpcObj('test_sync_connection', EngineSyncTestResult.fromJson);
  Future<EngineSyncPushResult> pushSyncSnapshot({
    String? passphrase,
    bool forceOverwrite = false,
  }) => frbRpcObj('push_sync_snapshot', EngineSyncPushResult.fromJson, [
    passphrase,
    forceOverwrite,
  ]);
  Future<EngineSyncPullResult> pullSyncSnapshot({String? passphrase}) =>
      frbRpcObj('pull_sync_snapshot', EngineSyncPullResult.fromJson, [
        passphrase,
      ]);
}
