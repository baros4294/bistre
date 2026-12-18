import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import 'assistant_tool_config.dart';
import 'folio_controller_models.dart';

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
  String? pendingUpdateVersion;
  bool updateBannerDismissed = false;
  String? lastOtaDiagnostic;
  String? lastOtaDetail;

  final FolioLibraryState library = FolioLibraryState();
  String webSearchEndpoint = '';
  List<EngineMcpServerConfig> mcpServers = const <EngineMcpServerConfig>[];
  List<EngineMemoryEntry> memoryEntries = const <EngineMemoryEntry>[];
  List<EngineSkillIndex> discoveredSkills = const <EngineSkillIndex>[];
  List<EngineCronJob> cronJobs = const <EngineCronJob>[];

  bool _disposed = false;

  void notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    updateDownloadProgress.dispose();
    super.dispose();
  }
}
