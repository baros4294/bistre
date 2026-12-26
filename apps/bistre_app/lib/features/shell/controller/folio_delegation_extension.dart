import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_memory.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Shared store getters and sub-controller forwarding methods mixed into [FolioController].
mixin FolioDelegationMixin on FolioControllerBase {
  FolioController get _self => this as FolioController;

  // --- Store & ShellState Getters ---

  BootState get bootState => session.bootState;
  String? get pendingCrashReport => session.pendingCrashReport;
  List<LocalFontEntry> get systemFonts => prefs.systemFonts;
  bool get safeMode => session.safeMode;
  bool get reduceMotionOverride =>
      session.safeMode || prefs.settings.reduceMotionOverride;
  bool get sendOnEnter => prefs.settings.sendOnEnter;
  bool get showTokenMetrics => prefs.settings.showTokenMetrics;
  EngineHealth? get health => session.health;
  EngineStorageStats? get storageStats => catalog.storageStats;
  int get walletDailySpendMicros => catalog.walletDailySpendMicros;
  String? get loadingModelsProviderId => catalog.loadingModelsProviderId;
  EngineUpdateCheck? get updateCheck => catalog.updateCheck;
  bool get checkingUpdates => catalog.checkingUpdates;
  bool get stagingUpdate => catalog.stagingUpdate;
  bool get installingUpdate => catalog.installingUpdate;
  String? get pendingUpdateVersion => catalog.pendingUpdateVersion;
  int get readyProviderCount {
    ensureShellStateSynced();
    return shellState.current.readyProviderCount;
  }

  bool get hasConfiguredProvider {
    ensureShellStateSynced();
    return shellState.current.hasConfiguredProvider;
  }

  int get backgroundStreamingCount {
    ensureShellStateSynced();
    return shellState.current.banner.backgroundStreamingCount;
  }

  int get activeThreadSpendMicros {
    ensureShellStateSynced();
    return shellState.current.activeThreadSpendMicros;
  }

  bool get pinnedPanelOpen => prefs.pinnedPanelOpen;
  String get replyPrefill => threadStore.replyPrefill;
  String get profileAvatarPath => prefs.profileAvatarPath;
  int? get activeChatSpendLimitMicros => threadStore.activeChatSpendLimitMicros;
  Map<String, String> get toolPermissions => threadStore.toolPermissions;
  ComposerAttachment? get previewingAttachment => media.previewingAttachment;
  EngineNode? get inspectingTurnNode => media.inspectingTurnNode;
  String? get highlightedSettingKey => prefs.highlightedSettingKey;
  bool isNodePinned(String nodeId) =>
      threadStore.pinnedNodeIds.contains(nodeId);
  EngineThreadSummary? get activeThreadSummary =>
      threadStore.activeThreadSummary;
  List<EngineTreeOutlineNode> get treeOutline => threadStore.treeOutline;
  List<EngineNode> get pinnedNodes => threadStore.pinnedNodes;
  EngineRenderProjection get renderProjection => threadStore.renderProjection;

  bool get hasAnyActiveRun {
    ensureShellStateSynced();
    return shellState.current.banner.hasAnyActiveRun;
  }

  int get activeRunCount {
    ensureShellStateSynced();
    return shellState.current.banner.activeRunCount;
  }

  List<EngineAgentRun> get agentRuns => session.agentRuns;
  List<EngineSteeringMessage> get pendingSteering =>
      session.pendingSteeringFor(activeThread?.id);
  EnginePowerGuardStatus get powerStatus => session.powerStatus;
  bool get sidebarOpen => prefs.sidebarOpen;
  SidebarTab get sidebarTab => prefs.sidebarTab;
  String get sidebarFilter => prefs.sidebarFilterQuery.value;
  bool get searchPanelOpen => prefs.searchPanelOpen;
  String? get quotedExcerpt => threadStore.quotedExcerpt;
  bool get settingsOpen => prefs.settingsOpen;
  bool get settingsOpenedExplicitly => prefs.settingsOpenedExplicitly;
  SettingsTab get settingsTab => prefs.settingsTab;
  bool get commandPaletteOpen => prefs.commandPaletteOpen;
  L10nKey? get toastKey => prefs.toast.value?.key;
  DateTime? get backoffRetryAt => session.backoffRetryAt;
  String get restoredDraft => threadStore.restoredDraft;
  int get draftEpoch => threadStore.draftEpoch;
  String? get lastDiagnosticKey => session.lastDiagnosticKey;
  String? get lastDiagnosticReason => session.lastDiagnosticReason;
  ThreadDiagnosticState? get settingsDiagnostic => session.settingsDiagnostic;
  MediaOptions get mediaOptions => prefs.mediaOptions;
  Set<String> get disabledThinkingLevels => prefs.disabledThinkingLevels;
  bool get hasEarlierNodes => threadStore.hasEarlierNodes;
  @visibleForTesting
  int get debugBranchIndexBuilds => 0;
  String? assistantNameFor(String assistantId) =>
      catalog.assistants.where((a) => a.id == assistantId).firstOrNull?.name;
  bool isDefaultThreadTitle(String title) =>
      threadStore.defaultTitles.contains(title);
  set defaultThreadTitle(String title) {
    threadStore.defaultThreadTitle = title;
    if (title.isNotEmpty && threadStore.defaultTitles.length < 16) {
      threadStore.defaultTitles.add(title);
    }
  }

  String get activeModelId {
    ensureShellStateSynced();
    return shellState.current.activeModelId;
  }

  String get activeProviderModelDisplay {
    final p = activeProvider;
    if (p == null || !p.isReady) return '';
    final m = activeModelId;
    return m.isEmpty ? p.name : m;
  }

  List<EngineBackgroundTask> get backgroundTasks =>
      session.chatState.backgroundTasks;
  ({EngineProvider provider, String modelId})? get readAloudModel =>
      _self.modelCatalogController.readAloudModel;
  String get sideQuestion => session.chatState.sideQuestion;
  String? get sideAnswer => session.chatState.sideAnswer;
  List<EngineTodoItemRecord> get activeTodos => threadStore.activeTodos;

  // --- Crash Report, Memory Mode, Diagnostics & Quick Actions ---

  void setPendingCrashReport(String? report) {
    final clean = report?.trim();
    session.pendingCrashReport = clean == null || clean.isEmpty ? null : clean;
    shellState.setCrashReport(session.pendingCrashReport);
    notify(StoreMask.session);
  }

  void dismissCrashReport() {
    if (session.pendingCrashReport != null) setPendingCrashReport(null);
  }

  Future<void> copyCrashReport() async {
    final report = session.pendingCrashReport;
    if (report == null) return;
    await copyText(report);
    setPendingCrashReport(null);
  }

  void setLowMemoryMode(bool enabled) {
    session.lowMemoryMode = enabled;
    liveTurn.minInterval = enabled ? kLowMemoryFrameInterval : Duration.zero;
    notify(StoreMask.session | StoreMask.appearance);
  }

  bool codeWrapFor(double width, {double textScale = 1.0}) =>
      switch (prefs.settings.codeWrapMode) {
        'on' => true,
        'off' => false,
        _ => width / textScale.clamp(0.1, 10.0) < BistreBreakpoints.compactPane,
      };

  Future<void> setCodeWrapMode(String mode) => applySettingMutation(
    EngineSettingMutation.textValue('code_wrap_mode', mode),
  );

  Future<void> retryNow() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null || !session.hasActiveRunForThread(threadId)) return;
    session.clearBackoffFor(threadId);
    notify(StoreMask.sessionComposer);
    await guardVoid(() => gateway.retryRunNow(threadId));
  }

  void clearDiagnostic() {
    if (session.lastDiagnosticKey == null) return;
    session.clearDiagnosticFor(threadStore.activeThread?.id);
    notify(StoreMask.sessionComposer);
  }

  void toggleTheme() => unawaited(
    applySettingMutation(
      EngineSettingMutation.textValue('theme', isDark ? 'day' : 'night'),
      quiet: true,
    ),
  );

  void syncLocale(String locale) => unawaited(
    applySettingMutation(
      EngineSettingMutation.textValue('locale', locale),
      quiet: true,
    ),
  );

  Future<void> resetActiveThreadOverrides() =>
      _self.threadController.updateActiveThreadOverrides(
        clearProviderOverride: true,
        clearModelOverride: true,
        clearSystemPromptOverride: true,
        clearTemperature: true,
        clearMaxOutputTokens: true,
        clearTopP: true,
      );

  void dismissToast({bool triggerExpire = false}) {
    if (session.disposed) return;
    toast.dismiss(triggerExpire: triggerExpire);
  }

  // --- Sub-Controller Forwarding Methods ---

  Future<void> selectThread(String threadId) =>
      _self.threadController.selectThread(threadId);
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => _self.threadController.createNewFolio(
    title: title,
    assistantId: assistantId,
    projectId: projectId,
  );
  void restoreSteeringAttachments(List<EngineNodeAttachment> items) =>
      _self.composerDraftController.restoreSteeringAttachments(items);
  void openSettings([SettingsTab? tab]) =>
      _self.settingsController.openSettings(tab);
  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
  }) => _self.settingsController.openSettingsAt(
    tab,
    sectionKey: sectionKey,
    anchorKey: anchorKey,
    disclosureId: disclosureId,
    settingKey: settingKey,
    providerId: providerId,
  );
  void closeSettings() => _self.settingsController.closeSettings();
  Future<void> persistCurrentWindowBounds() =>
      _self.settingsController.persistCurrentWindowBounds();
  Future<void> refreshPrices() => _self.modelCatalogController.refreshPrices();
  Future<void> recordRecentModel(String providerId, String modelId) =>
      _self.modelCatalogController.recordRecentModel(providerId, modelId);
  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) => _self.otaStorageController.checkForUpdates(
    feedUrlOverride: feedUrlOverride,
    background: background,
  );
  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  }) => _self.providerCatalogController.fetchModelsForProvider(
    providerId,
    showErrorToast: showErrorToast,
  );
  Future<bool> saveProviderApiKey(String providerId, String rawKey) =>
      _self.providerCatalogController.saveProviderApiKey(providerId, rawKey);
  Future<void> loadAgentWorkspaceConfig() =>
      _self.threadWorkspaceController.loadAgentWorkspaceConfig();
  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  }) => _self.threadBranchController.loadThreadKvExtras(
    threadId,
    generation,
    notifyOnComplete: notifyOnComplete,
  );
  Future<bool> submitPassage(String rawText, {String lane = 'steer'}) =>
      _self.composerDraftController.submitPassage(rawText, lane: lane);
  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
    String? providerId,
    String? modelId,
  }) => _self.messageMutationController.regenerateFromAssistantNode(
    assistantNode,
    guidance: guidance,
    providerId: providerId,
    modelId: modelId,
  );
  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) => _self.threadSearchController.updateSearch(
    query,
    preferredNodeId: preferredNodeId,
    revealMatch: revealMatch,
  );
  Future<void> revealNode(String threadId, String nodeId) =>
      _self.threadBranchController.revealNode(threadId, nodeId);
  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  }) => _self.threadSearchController.refreshInlineFindMatches(
    preferredNodeId: preferredNodeId,
    hits: hits,
  );
  Future<void> setWorkspaceRootPath(String path) =>
      _self.threadWorkspaceController.setWorkspaceRootPath(path);
  Future<void> setWebSearchEndpoint(String endpoint) =>
      _self.assistantCatalogController.setWebSearchEndpoint(endpoint);
  Future<void> addMcpServer(EngineMcpServerConfig server) =>
      _self.mcpController.addMcpServer(server);
  Future<bool> setMcpToken(String serverId, String token) =>
      _self.mcpController.setMcpToken(serverId, token);
  void closeAttachmentPreview() =>
      _self.threadTransferController.closeAttachmentPreview();
  void closePinnedPanel() => _self.settingsController.closePinnedPanel();
  void closeTurnDetails() => _self.threadTransferController.closeTurnDetails();
  void insertDraftText(String text) =>
      _self.composerDraftController.insertDraftText(text);
  void focusBranchNode(String targetNodeId) =>
      _self.threadBranchController.focusBranchNode(targetNodeId);
  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => _self.libraryController.refreshChatFiles(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  Future<void> refreshCheckpoints() =>
      _self.libraryController.refreshCheckpoints();
  Future<void> loadExtendedKvPrefs() =>
      _self.settingsController.loadExtendedKvPrefs();
  Future<int> refreshThreadGrounding({
    bool notifyOnComplete = true,
    int? generation,
  }) => _self.threadBranchController.refreshThreadGrounding(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  Future<int> refreshTodos({bool notifyOnComplete = true, int? generation}) =>
      _self.threadBranchController.refreshTodos(
        notifyOnComplete: notifyOnComplete,
        generation: generation,
      );
  Future<void> refreshWorkspaceHooks() =>
      _self.threadWorkspaceController.refreshWorkspaceHooks();
  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      _self.providerCatalogController.loadProviderAdvanced(providerId);
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) =>
      _self.providerCatalogController.resolveProviderEndpoint(dialect, baseUrl);
}
