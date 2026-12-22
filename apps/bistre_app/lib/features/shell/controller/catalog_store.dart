import 'dart:convert';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import 'assistant_tool_config.dart';
import 'folio_controller_models.dart';
import 'stores/catalog_pending_deletes.dart';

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
  final seen = <String>{};
  final out = <CatalogModelRef>[];
  for (final item in decoded) {
    if (item case {'provider_id': final String p, 'model_id': final String m}) {
      final pid = p.trim();
      final mid = m.trim();
      if (pid.isEmpty || mid.isEmpty) continue;
      final key = '$pid\u0000$mid';
      if (seen.add(key)) {
        out.add((providerId: pid, modelId: mid));
        if (limit != null && out.length >= limit) break;
      }
    }
  }
  return out;
}

/// Encodes [refs] into the `kv_meta` JSON wire format shared with Rust core.
String encodeCatalogModelRefsJson(List<CatalogModelRef> refs) => jsonEncode([
  for (final r in refs) {'provider_id': r.providerId, 'model_id': r.modelId},
]);

/// Standalone store for providers, models, assistants, projects, OTA updates,
/// storage stats, wallet totals, library/skills/presets, MCP, memory, and cron jobs.
class CatalogStore extends ChangeNotifier {
  List<EngineProvider> providers = const [];
  final Map<String, List<EngineProviderModel>> modelsByProvider =
      <String, List<EngineProviderModel>>{};
  String? loadingModelsProviderId;
  List<CatalogModelRef> favoriteModels = const [];
  List<CatalogModelRef> recentModels = const [];
  bool modelPickerPrefsLoaded = false;

  bool isFavoriteModel(String providerId, String modelId) => favoriteModels.any(
    (r) => r.providerId == providerId && r.modelId == modelId,
  );

  bool pruneProviderModelPrefs(String providerId) {
    final nextFav = favoriteModels
        .where((r) => r.providerId != providerId)
        .toList(growable: false);
    final nextRec = recentModels
        .where((r) => r.providerId != providerId)
        .toList(growable: false);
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
  String? editingAssistantId;
  final Map<String, AssistantToolConfig> assistantTools = {};

  List<EngineProject> projects = const [];
  String? editingProjectId;

  int? contextLimit;
  String contextLimitModel = '';
  EngineModelCatalogInfo? modelInfo;
  DefaultModelsConfig defaultModels = const DefaultModelsConfig();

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

  final FolioLibraryState library = FolioLibraryState();
  String webSearchEndpoint = '';
  List<EngineMcpServerConfig> mcpServers = const [];
  Map<String, List<String>> mcpCachedTools = const {};
  List<EngineMemoryEntry> memoryEntries = const [];
  List<EngineSkillIndex> discoveredSkills = const [];
  List<EngineSkillStateEntry> skillsState = const [];
  List<EngineCronJob> cronJobs = const [];

  EngineSkillStateEntry? skillStateFor(String nameOrSlug) {
    final needle = nameOrSlug.trim().toLowerCase();
    for (final s in skillsState) {
      if (s.slug.toLowerCase() == needle || s.name.toLowerCase() == needle) {
        return s;
      }
    }
    return null;
  }

  bool isSkillEnabled(String nameOrSlug) =>
      skillStateFor(nameOrSlug)?.effectiveEnabled ?? true;

  final CatalogPendingDeletes pendingDeletes = CatalogPendingDeletes();
  int providerKeysRevision = 0;

  bool _disposed = false;

  void applyDefaultModelsJson(
    String? raw,
    void Function(Object error) onError,
  ) {
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        defaultModels = DefaultModelsConfig.fromJson(decoded);
      }
    } on FormatException catch (e) {
      onError(e);
    }
  }

  EngineProvider? findProvider(String? rawId, {bool requireEnabled = true}) {
    final id = rawId?.trim() ?? '';
    if (id.isEmpty) return null;
    for (final p in providers) {
      if (p.id == id && (!requireEnabled || p.isEnabled)) return p;
    }
    return null;
  }

  /// Active provider resolved with the same precedence as Rust core (`lib.rs`):
  /// thread override -> assistant default -> Settings > Default Models -> last pick -> ready.
  EngineProvider? resolveActiveProvider({
    required EngineThread? activeThread,
    required EngineAssistant? activeAssistant,
    required EngineSettings settings,
  }) =>
      findProvider(activeThread?.providerIdOverride, requireEnabled: false) ??
      findProvider(activeAssistant?.defaultProviderId) ??
      findProvider(defaultModels.globalProviderId) ??
      findProvider(settings.activeProviderId) ??
      providers.where((p) => p.isReady).firstOrNull;

  /// Active model resolved with the same precedence as Rust core (`lib.rs`).
  String resolveActiveModelId({
    required EngineThread? activeThread,
    required EngineAssistant? activeAssistant,
    required EngineProvider? selectedProvider,
    required EngineSettings settings,
  }) {
    final overrideModel = activeThread?.modelIdOverride?.trim() ?? '';
    if (overrideModel.isNotEmpty) return overrideModel;
    final asstModel = activeAssistant?.defaultModelId.trim() ?? '';
    if (asstModel.isNotEmpty) return asstModel;
    final globalModel = defaultModels.globalModelId.trim();
    final globalPid = defaultModels.globalProviderId.trim();
    if (globalModel.isNotEmpty &&
        (globalPid.isEmpty ||
            selectedProvider == null ||
            globalPid == selectedProvider.id)) {
      return globalModel;
    }
    final settingsModel = settings.activeModelId.trim();
    final settingsPid = settings.activeProviderId.trim();
    if (settingsModel.isNotEmpty &&
        (settingsPid.isEmpty ||
            selectedProvider == null ||
            settingsPid == selectedProvider.id)) {
      return settingsModel;
    }
    return selectedProvider?.defaultModel ?? '';
  }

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
