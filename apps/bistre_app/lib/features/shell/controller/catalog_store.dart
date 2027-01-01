import 'dart:convert';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import 'folio_controller_models.dart';

/// Per-assistant tool and agent overrides persisted at `kv_meta["assistant.tools:<id>"]`.
///
/// Null / empty fields inherit global settings.
class AssistantToolConfig {
  const AssistantToolConfig({
    this.trustPreset,
    this.webSearchEndpoint,
    this.toolPermissions = const {},
    this.workspaceRoot,
  });

  static const String kvPrefix = 'assistant.tools:';
  static const AssistantToolConfig empty = AssistantToolConfig();

  final String? trustPreset;
  final String? webSearchEndpoint;
  final Map<String, String> toolPermissions;
  final String? workspaceRoot;

  bool get isEmpty =>
      trustPreset == null &&
      webSearchEndpoint == null &&
      toolPermissions.isEmpty &&
      (workspaceRoot == null || workspaceRoot!.trim().isEmpty);

  bool get hasCustomOverrides => !isEmpty;

  AssistantToolConfig copyWith({
    Object? trustPreset = _unset,
    Object? webSearchEndpoint = _unset,
    Map<String, String>? toolPermissions,
    Object? workspaceRoot = _unset,
  }) {
    String? pick(Object? v, String? cur) =>
        identical(v, _unset) ? cur : v as String?;
    return AssistantToolConfig(
      trustPreset: pick(trustPreset, this.trustPreset),
      webSearchEndpoint: pick(webSearchEndpoint, this.webSearchEndpoint),
      toolPermissions: toolPermissions ?? this.toolPermissions,
      workspaceRoot: pick(workspaceRoot, this.workspaceRoot),
    );
  }

  Map<String, Object?> toWireMap() => {
    if (trustPreset != null) 'trust_preset': trustPreset,
    if (webSearchEndpoint != null) 'web_search_endpoint': webSearchEndpoint,
    if (toolPermissions.isNotEmpty) 'tool_permissions': toolPermissions,
    if (workspaceRoot != null && workspaceRoot!.trim().isNotEmpty)
      'workspace_root': workspaceRoot!.trim(),
  };

  String encodeWire() => jsonEncode(toWireMap());

  static AssistantToolConfig decodeWire(String? raw) {
    if (raw == null || raw.trim().isEmpty) return empty;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) return empty;
    String? str(String k) => decoded[k] is String ? decoded[k] as String : null;
    return AssistantToolConfig(
      trustPreset: str('trust_preset'),
      webSearchEndpoint: str('web_search_endpoint'),
      toolPermissions: {
        if (decoded['tool_permissions'] case final Map<Object?, Object?> m)
          for (final MapEntry(:key, :value) in m.entries)
            if (key is String && value is String) key: value,
      },
      workspaceRoot: str('workspace_root'),
    );
  }

  static const Object _unset = Object();
}

/// Pair identifying a specific model served by a specific provider.
typedef CatalogModelRef = ({String providerId, String modelId});

/// Persisted format version for `provider.cached_models:<id>` (`kv_meta`).
const int kCachedModelsFormatVersion = 2;

/// Maximum number of recently used models retained in `settings.recent_models`.
const int kMaxRecentModels = 5;

/// `kv_meta` key storing pinned favorite `(provider_id, model_id)` pairs (exported in SettingsBundleV2).
const String kFavoriteModelsKvKey = 'settings.favorite_models';

/// `kv_meta` key storing bounded MRU recent `(provider_id, model_id)` pairs.
const String kRecentModelsKvKey = 'settings.recent_models';

/// Parses a JSON array of `{"provider_id": ..., "model_id": ...}` entries.
List<CatalogModelRef> parseCatalogModelRefsJson(String? raw, {int? limit}) {
  if (raw == null || raw.trim().isEmpty) return const [];
  final decoded = jsonDecode(raw);
  if (decoded is! List<Object?>) return const [];
  final seen = <String>{}, out = <CatalogModelRef>[];
  for (final item in decoded) {
    if (item case {'provider_id': final String p, 'model_id': final String m}) {
      final pid = p.trim(), mid = m.trim();
      if (pid.isEmpty || mid.isEmpty || !seen.add('$pid\u0000$mid')) continue;
      out.add((providerId: pid, modelId: mid));
      if (limit != null && out.length >= limit) break;
    }
  }
  return out;
}

/// Encodes [refs] into the `kv_meta` JSON wire format shared with Rust core.
String encodeCatalogModelRefsJson(List<CatalogModelRef> refs) => jsonEncode([
  for (final r in refs) {'provider_id': r.providerId, 'model_id': r.modelId},
]);

/// Result of a live provider connection and model-discovery health probe.
class ProviderConnectionProbe {
  const ProviderConnectionProbe({
    this.probing = false,
    this.ok,
    this.latencyMs,
    this.modelCount,
    this.diagnosticKey,
    this.diagnosticDetail,
    this.probedAtMs,
  });

  final bool probing;
  final bool? ok;
  final int? latencyMs;
  final int? modelCount;
  final String? diagnosticKey;
  final String? diagnosticDetail;
  final int? probedAtMs;
}

/// Standalone store for providers, models, assistants, projects, OTA updates,
/// storage stats, wallet totals, library/skills/presets, MCP, memory, and cron jobs.
class CatalogStore extends ChangeNotifier {
  List<EngineProvider> providers = const [];
  final Map<String, List<EngineProviderModel>> modelsByProvider =
      <String, List<EngineProviderModel>>{};
  final Map<String, ProviderConnectionProbe> providerProbes =
      <String, ProviderConnectionProbe>{};
  String? loadingModelsProviderId;
  List<CatalogModelRef> favoriteModels = const [];
  List<CatalogModelRef> recentModels = const [];
  bool modelPickerPrefsLoaded = false;

  bool isFavoriteModel(String providerId, String modelId) => favoriteModels.any(
    (r) => r.providerId == providerId && r.modelId == modelId,
  );

  bool pruneProviderModelPrefs(String providerId) {
    List<CatalogModelRef> drop(List<CatalogModelRef> refs) =>
        refs.where((r) => r.providerId != providerId).toList(growable: false);
    final nextFav = drop(favoriteModels), nextRec = drop(recentModels);
    final changed =
        nextFav.length != favoriteModels.length ||
        nextRec.length != recentModels.length;
    if (changed) {
      favoriteModels = nextFav;
      recentModels = nextRec;
    }
    return changed;
  }

  List<EngineAssistant> assistants = const [];
  String activeAssistantId = 'default_assistant';
  final Map<String, AssistantToolConfig> assistantTools = {};

  List<EngineProject> projects = const [];

  int? contextLimit;
  int contextLimitEpoch = 0;
  String contextLimitModel = '';
  EngineModelCatalogInfo? modelInfo;
  final Map<String, EngineModelCatalogInfo> catalogInfoByKey =
      <String, EngineModelCatalogInfo>{};
  DefaultModelsConfig defaultModels = const DefaultModelsConfig();

  EngineModelCatalogInfo? catalogInfoFor(String providerId, String modelId) =>
      catalogInfoByKey['$providerId\n$modelId'];

  EngineStorageStats? storageStats;
  List<EngineStorageFileEntry> storageFiles = const [];
  int walletDailySpendMicros = 0;

  EngineUpdateCheck? updateCheck;
  bool checkingUpdates = false, stagingUpdate = false;
  bool installingUpdate = false;
  final ValueNotifier<UpdateDownloadProgress?> updateDownloadProgress =
      ValueNotifier<UpdateDownloadProgress?>(null);

  /// Narrow notifier for composer-relevant catalog state (providers, assistants, model/context info).
  final ValueNotifier<int> composerRevision = ValueNotifier<int>(0);
  String? pendingUpdateVersion, lastOtaDiagnostic, lastOtaDetail;
  bool updateBannerDismissed = false;

  bool get showUpdateBanner =>
      ((updateCheck?.updateAvailable ?? false) ||
          stagingUpdate ||
          installingUpdate ||
          pendingUpdateVersion != null) &&
      !updateBannerDismissed;

  final FolioLibraryState library = FolioLibraryState();
  String webSearchEndpoint = '';
  List<EngineMcpServerConfig> mcpServers = const [];
  Map<String, List<String>> mcpCachedTools = const {};
  List<EngineMemoryEntry> memoryEntries = const [];
  List<EngineSkillIndex> discoveredSkills = const [];
  List<EngineSkillStateEntry> skillsState = const [];
  List<EngineCronJob> cronJobs = const [];

  EngineSkillStateEntry? skillStateFor(String nameOrSlug) {
    final n = nameOrSlug.trim().toLowerCase();
    return skillsState
        .where((s) => s.slug.toLowerCase() == n || s.name.toLowerCase() == n)
        .firstOrNull;
  }

  /// Global enablement flag used by Settings switches (`threadId: null`).
  bool isSkillEnabledGlobal(String nameOrSlug) =>
      skillStateFor(nameOrSlug)?.enabledGlobal ?? true;

  /// Effective enablement for the active thread (global && thread override).
  bool isSkillEnabled(String nameOrSlug) =>
      skillStateFor(nameOrSlug)?.effectiveEnabled ?? true;

  /// All enabled skills invokable via `/<skill>`, in engine precedence order
  /// (workspace roots, then user-global roots, then `data_dir/skills`).
  List<EngineSkillIndex> get enabledInvokableSkills {
    final seen = <String>{};
    return [
      for (final s in discoveredSkills)
        if (isSkillEnabled(s.name) && seen.add(s.name.toLowerCase())) s,
    ];
  }

  int providerKeysRevision = 0;
  int providerAdvancedRevision = 0;

  /// Clears non-essential cold catalog lists on idle while preserving active
  /// composer metadata and active provider/model entries.
  void clearIdleCaches({
    String? activeProviderId,
    String? activeModelId,
    bool keepStorageFiles = false,
  }) {
    if (!keepStorageFiles && storageFiles.isNotEmpty) {
      storageFiles = const <EngineStorageFileEntry>[];
    }
    modelsByProvider.removeWhere(
      (pid, _) => pid != activeProviderId && pid != loadingModelsProviderId,
    );
    final activeKey =
        activeProviderId != null &&
            activeProviderId.isNotEmpty &&
            activeModelId != null &&
            activeModelId.isNotEmpty
        ? '$activeProviderId\n$activeModelId'
        : null;
    if (activeKey == null) {
      catalogInfoByKey.clear();
    } else {
      catalogInfoByKey.removeWhere((k, _) => k != activeKey);
    }
    if (mcpCachedTools.isNotEmpty) {
      mcpCachedTools = const <String, List<String>>{};
    }
  }

  bool _disposed = false;

  void notifyComposer() {
    if (!_disposed) composerRevision.value++;
  }

  void notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    updateDownloadProgress.dispose();
    composerRevision.dispose();
    super.dispose();
  }
}
