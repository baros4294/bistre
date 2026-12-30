import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint;

import '../platform/vault_key_contract.dart';
import 'api.dart' as ffi_api;
import 'bistre_engine_gateway.dart';
import 'engine_catalog_rpc.dart';
import 'engine_events.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'frb_harness_rpc_mixin.dart';
import 'frb_thread_rpc_mixin.dart';
import 'record_bin.dart';
import 'snapshot_bin.dart';
import 'vault_rpc_mixin.dart';

export 'bistre_engine_gateway.dart';
export 'engine_catalog_rpc.dart';
export 'engine_events.dart';
export 'engine_harness_records.dart';
export 'engine_local_stt_records.dart';
export 'engine_records.dart';
export 'engine_usage.dart';

/// Production FFI gateway backed by direct `dart:ffi` C-ABI bindings and
/// `bistre_core::dispatch_engine_rpc`.
class FrbBistreEngineGateway
    with
        FrbModelCatalogRpcMixin,
        FrbSearchRpcMixin,
        FrbRewindRpcMixin,
        FrbSubagentRpcMixin,
        FrbVaultRpcMixin,
        FrbThreadRpcMixin,
        FrbHarnessRpcMixin
    implements BistreEngineGateway {
  FrbBistreEngineGateway({String? libraryPath}) : _libraryPath = libraryPath;

  final String? _libraryPath;
  bool _libInitialized = false;

  Future<EngineProvider> _provider(String m, [List<Object?> p = const []]) =>
      frbRpcBin(m, decodeProviderBin, p);
  Future<EngineSettings> _settings(String m, [List<Object?> p = const []]) =>
      frbRpcBin(m, decodeSettingsBin, p);

  @override
  Future<EngineHealth> init(String dataDir) async {
    AndroidVaultKeyResult? preloadedKey;
    if (!_libInitialized) {
      preloadedKey =
          VaultKeyHooks.takePrewarmed() ?? await VaultKeyHooks.obtainKey();
      final dlopenWatch = Stopwatch()..start();
      try {
        ffi_api.BistreNativeBridge.ensureInitialized(libraryPath: _libraryPath);
        debugPrint(
          '[BISTRE_PERF] phase=ffi_dlopen epoch_ms=${DateTime.now().millisecondsSinceEpoch} dur_ms=${dlopenWatch.elapsedMilliseconds}',
        );
      } catch (_) {
        if (preloadedKey is AndroidVaultKeyReady) {
          wipeVaultKeyBytes(preloadedKey.bytes);
        }
        rethrow;
      }
      _libInitialized = true;
    }
    return initRuntimeWithVaultKey(
      dataDir,
      preloadedKey: preloadedKey == null ? null : Future.value(preloadedKey),
    );
  }

  /// Non-blocking check consuming an already-completed native C++ prewarmed
  /// `BootSnapshot` synchronously without spawning a Tokio or Dart async hop.
  EngineBootSnapshot? tryTakePrewarmedBootSnapshot(
    String dataDir, {
    int nodeWindowLimit = 24,
  }) {
    if (!_libInitialized) {
      final dlopenWatch = Stopwatch()..start();
      ffi_api.BistreNativeBridge.ensureInitialized(libraryPath: _libraryPath);
      debugPrint(
        '[BISTRE_PERF] phase=ffi_dlopen epoch_ms=${DateTime.now().millisecondsSinceEpoch} dur_ms=${dlopenWatch.elapsedMilliseconds}',
      );
      _libInitialized = true;
    }
    final bytes = ffi_api.tryTakePrewarmedBootSnapshotBin(
      dataDir: dataDir,
      nodeWindowLimit: nodeWindowLimit,
    );
    return bytes == null ? null : decodeBootSnapshotBin(bytes);
  }

  @override
  Future<EngineBootSnapshot> initAndLoadBootSnapshot(
    String dataDir, {
    int nodeWindowLimit = 24,
  }) async {
    final keyResult =
        VaultKeyHooks.takePrewarmed() ?? await VaultKeyHooks.obtainKey();
    VaultKeyHooks.markDeferredVaultPending(
      keyResult is AndroidVaultKeyDeferred,
    );
    final key = keyResult is AndroidVaultKeyReady ? keyResult.bytes : null;
    try {
      if (!_libInitialized) {
        final dlopenWatch = Stopwatch()..start();
        ffi_api.BistreNativeBridge.ensureInitialized(libraryPath: _libraryPath);
        debugPrint(
          '[BISTRE_PERF] phase=ffi_dlopen epoch_ms=${DateTime.now().millisecondsSinceEpoch} dur_ms=${dlopenWatch.elapsedMilliseconds}',
        );
        _libInitialized = true;
      }
      final bytes = await ffi_api.initAndBootSnapshotBin(
        dataDir: dataDir,
        vaultKey: key,
        nodeWindowLimit: nodeWindowLimit,
      );
      final snap = decodeBootSnapshotBin(bytes);
      if (keyResult is AndroidVaultKeyFailure) {
        final h = snap.health;
        return EngineBootSnapshot(
          health: EngineHealth(
            coreVersion: h.coreVersion,
            schemaVersion: h.schemaVersion,
            walModeActive: h.walModeActive,
            threadCount: h.threadCount,
            nodeCount: h.nodeCount,
            activeRuns: h.activeRuns,
            statusKey: h.statusKey,
            vaultState: h.vaultState,
            vaultDetail: keyResult.diagnosticDetail,
          ),
          settings: snap.settings,
          providers: snap.providers,
          assistants: snap.assistants,
          threads: snap.threads,
          uiPrefs: snap.uiPrefs,
          uiSidebarTab: snap.uiSidebarTab,
          defaultModels: snap.defaultModels,
          activeThreadId: snap.activeThreadId,
          activeNodes: snap.activeNodes,
          activeHasEarlierNodes: snap.activeHasEarlierNodes,
          activeThreadSpendMicros: snap.activeThreadSpendMicros,
          activePendingSteering: snap.activePendingSteering,
          activeContextStartPin: snap.activeContextStartPin,
          activeCheckpoints: snap.activeCheckpoints,
          activeDraft: snap.activeDraft,
          activeRenderProjection: snap.activeRenderProjection,
          activeHistoryRev: snap.activeHistoryRev,
          activePinnedNodeIds: snap.activePinnedNodeIds,
          activePinnedNodes: snap.activePinnedNodes,
          activeReplyPrefill: snap.activeReplyPrefill,
          activeSpendLimitMicros: snap.activeSpendLimitMicros,
          activeExcludedNodeIds: snap.activeExcludedNodeIds,
          activePersistentOverride: snap.activePersistentOverride,
          activeTodos: snap.activeTodos,
          activeBackgroundTasks: snap.activeBackgroundTasks,
          activeGoal: snap.activeGoal,
          eventCursor: snap.eventCursor,
        );
      }
      return snap;
    } finally {
      wipeVaultKeyBytes(key);
    }
  }

  @override
  Future<EngineBootSnapshot?> loadBootSnapshot({int nodeWindowLimit = 24}) =>
      frbRpcBin('boot_snapshot', decodeBootSnapshotBin, [nodeWindowLimit]);
  @override
  Future<EngineThreadSnapshot> loadThreadSnapshot(
    EngineThreadSnapshotRequest request,
  ) => frbRpcBin('load_thread_snapshot', decodeThreadSnapshotBin, [
    request.toWireMap(),
  ]);
  @override
  Future<EngineHealth> getHealth() => frbRpcBin('health', decodeHealthBin);
  @override
  Future<EngineStorageStats> getStorageStats() =>
      frbRpcBin('storage_stats', decodeStorageStatsBin);

  @override
  Future<List<EngineProvider>> listProviders() =>
      frbRpcBin('list_providers', decodeProvidersBin);
  @override
  Future<EngineProvider> createProvider({
    required String name,
    required String dialect,
    required String baseUrl,
    required String defaultModel,
    required String iconSlug,
    required String customIconPath,
    String? apiKey,
  }) => _provider('create_provider', [
    name,
    dialect,
    baseUrl,
    defaultModel,
    iconSlug,
    customIconPath,
    apiKey,
  ]);
  @override
  Future<EngineProvider> updateProvider({
    required String providerId,
    String? name,
    String? baseUrl,
    String? defaultModel,
    bool? isEnabled,
    bool? useServerStateCache,
    String? iconSlug,
    String? customIconPath,
  }) => _provider('update_provider', [
    providerId,
    {
      'name': name,
      'base_url': baseUrl,
      'default_model': defaultModel,
      'key_hint': null,
      'is_enabled': isEnabled,
      'use_server_state_cache': useServerStateCache,
      'icon_slug': iconSlug,
      'custom_icon_path': customIconPath,
    },
  ]);
  @override
  Future<EngineProvider> setProviderApiKey({
    required String providerId,
    required String apiKey,
  }) => _provider('set_provider_api_key', [providerId, apiKey]);
  @override
  Future<EngineProvider> clearProviderApiKey(String id) =>
      _provider('clear_provider_api_key', [id]);
  @override
  Future<List<String>> getProviderApiKeys(String id) =>
      frbRpcStrList('get_provider_api_keys', [id]);
  @override
  Future<void> deleteProvider(String p) => frbRpcJson('delete_provider', [p]);
  @override
  Future<void> saveProviderOverrides({
    required String providerId,
    required String headersJson,
    required String bodyJson,
  }) => frbRpcJson('save_provider_overrides', [
    providerId,
    headersJson,
    bodyJson,
  ]);
  @override
  Future<String> exportProviderShareCode({
    required String providerId,
    bool includeApiKey = false,
  }) => frbRpcStr('export_provider_share_code', [providerId, includeApiKey]);
  @override
  Future<EngineProvider> importProviderShareCode(String code) =>
      _provider('import_provider_share_code', [code]);

  @override
  Future<List<EngineAssistant>> listAssistants() =>
      frbRpcBin('list_assistants', decodeAssistantsBin);
  @override
  Future<EngineAssistant> createAssistant({
    required String name,
    required String roleSubtitle,
    required String systemPrompt,
    required String defaultMode,
    required String badgeCode,
  }) => frbRpcBin('create_assistant', decodeAssistantBin, [
    name,
    roleSubtitle,
    systemPrompt,
    frbNormalizeMode(defaultMode),
    badgeCode,
  ]);
  @override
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
  }) => frbRpcBin('update_assistant', decodeAssistantBin, [
    assistantId,
    frbWithClearables(
      {
        'name': name,
        'role_subtitle': roleSubtitle,
        'system_prompt': systemPrompt,
        'default_mode': defaultMode == null
            ? null
            : frbNormalizeMode(defaultMode),
        'badge_code': badgeCode,
        'icon_slug': iconSlug,
        'default_provider_id': defaultProviderId,
        'default_model_id': defaultModelId,
      },
      [
        ('temperature_milli', clearTemperature, temperatureMilli),
        ('max_output_tokens', clearMaxOutputTokens, maxOutputTokens),
        ('top_p_milli', clearTopP, topPMilli),
      ],
    ),
  ]);
  @override
  Future<void> deleteAssistant(String id) =>
      frbRpcJson('delete_assistant', [id]);

  @override
  Future<void> backupDatabase(String destPath) =>
      frbRpcJson('backup_database', [destPath]);
  @override
  Future<EngineRestoreDatabaseResult> restoreDatabase(String srcPath) =>
      frbRpcBin('restore_database', decodeRestoreDatabaseResultBin, [srcPath]);
  @override
  Future<int> getWalletDailySpendMicros() =>
      frbRpcInt('wallet_daily_spend_micros');
  @override
  Future<String> exportSettingsJson() => frbRpcStr('export_settings_json');
  @override
  Future<EngineSettings> importSettingsJson(
    String rawJson, {
    bool allowLoosening = false,
  }) => _settings('import_settings_json', [rawJson, allowLoosening]);
  @override
  Future<EngineSettings> resetUserSettings() =>
      _settings('reset_user_settings');
  @override
  Future<List<EngineStorageFileEntry>> listStorageFiles() =>
      frbRpcBin('list_storage_files', decodeStorageFilesBin);
  @override
  Future<bool> deleteStorageFile(String p) =>
      frbRpcBool('delete_storage_file', [p]);
  @override
  Future<int> cleanUnusedStorageFiles() =>
      frbRpcInt('clean_unused_storage_files');
  @override
  Future<String> getDiagnosticLog() => frbRpcStr('diagnostic_log');
  @override
  Future<void> clearDiagnosticLog() => frbRpcJson('clear_diagnostic_log');
  @override
  Future<void> requestDataWipe() => frbRpcJson('request_data_wipe');
  @override
  Future<bool> cancelDataWipe() => frbRpcBool('cancel_data_wipe');
  @override
  Future<bool> dataWipePending() => frbRpcBool('data_wipe_pending');

  @override
  Future<EngineSettings> loadSettings() => _settings('load_settings');
  @override
  Future<EngineSettings> saveSettings(EngineSettings s) =>
      _settings('save_settings', [s.toWireMap()]);
  @override
  Future<EngineUpdateCheck> checkForUpdates({String? feedUrlOverride}) =>
      frbRpcBin('check_for_updates', decodeUpdateCheckBin, [feedUrlOverride]);
  @override
  Future<String> stageUpdate(String v) => frbRpcStr('stage_update', [v]);
  @override
  Future<String> reinstallUpdate(String v) =>
      frbRpcStr('reinstall_update', [v]);
  @override
  Future<String?> pendingUpdateVersion() =>
      frbRpcOptStr('pending_update_version');
  @override
  Future<String> installStagedUpdate() =>
      frbRpcBin('install_staged_update', decodeStagedInstallApkPathBin);
  @override
  Future<void> refreshPrices() => frbRpcJson('refresh_prices');
  @override
  Future<int?> modelContextTokens(String providerId, String model) async =>
      ((await frbRpcJson('model_context_tokens', [providerId, model])) as num?)
          ?.toInt();

  @override
  List<EngineDialectDescriptor> dialectDescriptors() =>
      decodeDialectDescriptorsBin(ffi_api.providerDialectDescriptorsBin());
  @override
  List<EngineProviderPreset> providerPresets() =>
      decodeProviderPresetsBin(ffi_api.providerPresetsBin());
  @override
  String defaultTitlePrompt() => ffi_api.defaultTitlePrompt();
  @override
  EngineResolvedEndpoint resolveProviderEndpoint(String d, String u) =>
      decodeResolvedEndpointBin(
        ffi_api.resolveProviderEndpointBin(dialect: d, baseUrl: u),
      );

  @override
  Future<String?> getKvMeta(String k) => frbRpcOptStr('get_kv_meta', [k]);
  @override
  Future<void> setKvMeta(String k, String v) =>
      frbRpcJson('set_kv_meta', [k, v]);
  @override
  Stream<BistreEvent> subscribeEvents() => openCancelableFrbEventStream();
  @override
  Future<void> reconnectEventStream() => ffi_api.reconnectEventStream();
  @override
  Future<void> shutdown() => ffi_api.shutdownRuntime();
}
