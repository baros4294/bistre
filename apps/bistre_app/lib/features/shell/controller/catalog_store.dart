import 'dart:convert';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import 'assistant_tool_config.dart';
import 'folio_controller_models.dart';
import 'stores/catalog_pending_deletes.dart';

/// Standalone store for providers, models, assistants, projects, OTA updates,
/// storage stats, wallet totals, library/skills/presets, MCP, memory, and cron jobs.
class CatalogStore extends ChangeNotifier {
  List<EngineProvider> providers = const <EngineProvider>[];
  final Map<String, List<EngineProviderModel>> modelsByProvider =
      <String, List<EngineProviderModel>>{};
  String? loadingModelsProviderId;

  List<EngineAssistant> assistants = const <EngineAssistant>[];
  String activeAssistantId = 'default_assistant';
  String? editingAssistantId;
  final Map<String, AssistantToolConfig> assistantTools =
      <String, AssistantToolConfig>{};

  List<EngineProject> projects = const <EngineProject>[];
  String? editingProjectId;

  int? contextLimit;
  String contextLimitModel = '';
  EngineModelCatalogInfo? modelInfo;
  DefaultModelsConfig defaultModels = const DefaultModelsConfig();

  EngineStorageStats? storageStats;
  List<EngineStorageFileEntry> storageFiles = const <EngineStorageFileEntry>[];
  int walletDailySpendMicros = 0;

  EngineUpdateCheck? updateCheck;
  bool checkingUpdates = false;
  bool stagingUpdate = false;
  bool installingUpdate = false;
  final ValueNotifier<UpdateDownloadProgress?> updateDownloadProgress =
      ValueNotifier<UpdateDownloadProgress?>(null);

  /// Narrow notifier for composer-relevant catalog state (providers, assistants, model/context info).
  final ValueNotifier<int> composerRevision = ValueNotifier<int>(0);
  String? pendingUpdateVersion;
  bool updateBannerDismissed = false;
  String? lastOtaDiagnostic;
  String? lastOtaDetail;

  final FolioLibraryState library = FolioLibraryState();
  String webSearchEndpoint = '';
  List<EngineMcpServerConfig> mcpServers = const <EngineMcpServerConfig>[];
  List<EngineMemoryEntry> memoryEntries = const <EngineMemoryEntry>[];
  List<EngineSkillIndex> discoveredSkills = const <EngineSkillIndex>[];
  List<EngineSkillStateEntry> skillsState = const <EngineSkillStateEntry>[];
  List<EngineCronJob> cronJobs = const <EngineCronJob>[];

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
