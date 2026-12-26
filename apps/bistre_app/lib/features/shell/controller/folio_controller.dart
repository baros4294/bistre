import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/media_options_control.dart';
import 'agent_run_controller.dart';
import 'assistant_catalog_controller.dart';
import 'attachment_controller.dart';
import 'branch_compare_controller.dart';
import 'composer_draft_controller.dart';
import 'engine_event_controller.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'folio_diagnostics_controller.dart';
import 'history_window_controller.dart';
import 'host_handoff_controller.dart';
import 'library_controller.dart';
import 'mcp_controller.dart';
import 'memory_cron_controller.dart';
import 'message_mutation_controller.dart';
import 'model_catalog_controller.dart';
import 'ota_storage_controller.dart';
import 'provider_catalog_controller.dart';
import 'session_lifecycle_controller.dart';
import 'session_ops_controller.dart';
import 'settings_controller.dart';
import 'thread_activation_controller.dart';
import 'thread_branch_controller.dart';
import 'thread_controller.dart';
import 'thread_search_controller.dart';
import 'thread_store.dart';
import 'thread_transfer_controller.dart';
import 'thread_workspace_controller.dart';
import 'tool_approval_controller.dart';
import 'voice_controller.dart';

export '../chrome/shell_search_coordinator.dart' show InlineFindMatch;
export '../chrome/shortcut_combo.dart' show ShortcutActionSpec;
export 'agent_run_controller.dart';
export 'assistant_catalog_controller.dart';
export 'assistant_tool_config.dart';
export 'attachment_controller.dart';
export 'branch_compare_controller.dart';
export 'catalog_store.dart';
export 'composer_draft_controller.dart';
export 'engine_event_controller.dart';
export 'folio_controller_models.dart';
export 'folio_diagnostics_controller.dart';
export 'history_window_controller.dart';
export 'host_handoff_controller.dart';
export 'kv_persistence_helper.dart' show handleKeyboardImageInsertion;
export 'library_controller.dart';
export 'mcp_controller.dart';
export 'media_voice_store.dart';
export 'memory_cron_controller.dart';
export 'message_mutation_controller.dart';
export 'model_catalog_controller.dart';
export 'ota_storage_controller.dart';
export 'provider_catalog_controller.dart';
export 'session_lifecycle_controller.dart';
export 'session_ops_controller.dart';
export 'session_store.dart';
export 'settings_controller.dart';
export 'shell_state_adapter.dart';
export 'store_routing.dart' show ShellStoreBindings, StoreMask;
export 'thread_activation_controller.dart';
export 'thread_branch_controller.dart';
export 'thread_controller.dart';
export 'thread_search_controller.dart';
export 'thread_store.dart';
export 'thread_transfer_controller.dart';
export 'thread_workspace_controller.dart';
export 'tool_approval_controller.dart';
export 'ui_display_prefs.dart';
export 'ui_prefs_store.dart';
export 'voice_controller.dart';

/// Pure `ChangeNotifier` state coordinator for Bistre's native desktop & mobile UI.
///
/// Domain operations are decomposed into focused single-responsibility controllers:
/// - [threadController] ([ThreadController]): thread CRUD, titles, pinning, forking, overrides, mode
/// - [composerDraftController] ([ComposerDraftController]): drafts, quotes, passage sending, stream cancel
/// - [messageMutationController] ([MessageMutationController]): message edits, regeneration, translation, side questions, goals
/// - [threadBranchController] ([ThreadBranchController]): DAG branch unfolding, reveal, compaction, pins, grounding, todos
/// - [branchCompareController] ([BranchCompareController]): sibling branch navigation, side-by-side comparison, prompt jumps
/// - [historyWindowController] ([HistoryWindowController]): windowed history paging, projection reload, thread metadata, sidebar projections
/// - [diagnosticsController] ([FolioDiagnosticsController]): crash reports, low-memory mode, diagnostics, context-limit sync, runs refresh
/// - [threadWorkspaceController] ([ThreadWorkspaceController]): workspace folders, git branch, hooks, permissions, checkpoints, prompt inspector
/// - [threadSearchController] ([ThreadSearchController]): inline find and global FTS5 search coordination
/// - [threadTransferController] ([ThreadTransferController]): export, import, backup, file transfer, media viewers
/// - [providerCatalogController] ([ProviderCatalogController]): providers, API keys, endpoints, overrides, connection tests
/// - [modelCatalogController] ([ModelCatalogController]): default models, cached provider models, pricing, favorites, recents
/// - [assistantCatalogController] ([AssistantCatalogController]): assistants CRUD, selection, greetings, per-assistant tool overrides
/// - [libraryController] ([LibraryController]): chat files, checkpoints loading, app skills, prompt presets, data wipe
/// - [mcpController] ([McpController]): MCP servers, tokens, registry search, discovery, JSON import
/// - [memoryCronController] ([MemoryCronController]): memory entries, progressive skills, scheduled cron jobs
/// - [otaStorageController] ([OtaStorageController]): OTA update checks, staging, install, banner, storage files
/// - [settingsController] ([SettingsController]): settings, appearance, fonts, shortcuts, navigation, modals, workbench
/// - [lifecycleController] ([SessionLifecycleController]): boot, reconnect, safe mode, post-boot hydration, shutdown
/// - [hostHandoffController] ([HostHandoffController]): host handoffs and Android power/background service sync
/// - [engineEventController] ([EngineEventController]): engine event bus subscriptions, reconnect, and dispatch
/// - [threadActivationController] ([ThreadActivationController]): thread activation, render projection commit, post-run refresh
/// - [agentRunController] ([AgentRunController]): live agent runs, streaming turn buffers, unread-done tracking
/// - [toolApprovalController] ([ToolApprovalController]): tool activity timeline and approval handling
/// - [sessionOpsController] ([SessionOpsController]): steering queue, background tasks, chat action state, debug logs
/// - [attachmentController] ([AttachmentController]): composer attachments and staged pasted files
/// - [voiceController] ([VoiceController]): dictation, read-aloud TTS, and Live Voice sessions
///
/// All persistence, OS secret vault operations, HTTP streaming, FTS5 search,
/// OTA, and settings delegate directly to [BistreEngineGateway] with zero undo queues.
class FolioController extends FolioControllerBase
    with BranchCompareFacade, HistoryWindowFacade, FolioDiagnosticsFacade {
  FolioController({
    required super.gateway,
    required super.defaultThreadTitle,
    super.onLocaleSynced,
    super.translateKey,
    super.isDevEnvironment,
    super.clock,
    super.pendingCrashReport,
  });

  final Map<String, Object> _lazyControllers = <String, Object>{};

  T _lazy<T extends Object>(String name, T Function() create) =>
      (_lazyControllers[name] ??= create()) as T;

  ThreadController get threadController =>
      _lazy('threadController', () => ThreadController(this));
  ComposerDraftController get composerDraftController =>
      _lazy('composerDraftController', () => ComposerDraftController(this));
  MessageMutationController get messageMutationController =>
      _lazy('messageMutationController', () => MessageMutationController(this));
  @override
  ThreadBranchController get threadBranchController =>
      _lazy('threadBranchController', () => ThreadBranchController(this));
  @override
  BranchCompareController get branchCompareController =>
      _lazy('branchCompareController', () => BranchCompareController(this));
  @override
  HistoryWindowController get historyWindowController =>
      _lazy('historyWindowController', () => HistoryWindowController(this));
  @override
  FolioDiagnosticsController get diagnosticsController =>
      _lazy('diagnosticsController', () => FolioDiagnosticsController(this));
  ThreadWorkspaceController get threadWorkspaceController =>
      _lazy('threadWorkspaceController', () => ThreadWorkspaceController(this));
  ThreadSearchController get threadSearchController =>
      _lazy('threadSearchController', () => ThreadSearchController(this));
  ThreadTransferController get threadTransferController =>
      _lazy('threadTransferController', () => ThreadTransferController(this));
  ProviderCatalogController get providerCatalogController =>
      _lazy('providerCatalogController', () => ProviderCatalogController(this));
  ModelCatalogController get modelCatalogController =>
      _lazy('modelCatalogController', () => ModelCatalogController(this));
  AssistantCatalogController get assistantCatalogController => _lazy(
    'assistantCatalogController',
    () => AssistantCatalogController(this),
  );
  LibraryController get libraryController =>
      _lazy('libraryController', () => LibraryController(this));
  McpController get mcpController =>
      _lazy('mcpController', () => McpController(this));
  MemoryCronController get memoryCronController =>
      _lazy('memoryCronController', () => MemoryCronController(this));
  OtaStorageController get otaStorageController =>
      _lazy('otaStorageController', () => OtaStorageController(this));
  SettingsController get settingsController =>
      _lazy('settingsController', () => SettingsController(this));
  SessionLifecycleController get lifecycleController =>
      _lazy('lifecycleController', () => SessionLifecycleController(this));
  HostHandoffController get hostHandoffController =>
      _lazy('hostHandoffController', () => HostHandoffController(this));
  EngineEventController get engineEventController =>
      _lazy('engineEventController', () => EngineEventController(this));
  ThreadActivationController get threadActivationController => _lazy(
    'threadActivationController',
    () => ThreadActivationController(this),
  );
  AgentRunController get agentRunController =>
      _lazy('agentRunController', () => AgentRunController(this));
  ToolApprovalController get toolApprovalController =>
      _lazy('toolApprovalController', () => ToolApprovalController(this));
  SessionOpsController get sessionOpsController =>
      _lazy('sessionOpsController', () => SessionOpsController(this));
  AttachmentController get attachmentController =>
      _lazy('attachmentController', () => AttachmentController(this));
  VoiceController get voiceController =>
      _lazy('voiceController', () => VoiceController(this));

  @visibleForTesting
  Set<String> get instantiatedControllers => _lazyControllers.keys.toSet();

  static const Duration searchDebounce = ThreadStore.searchDebounce;

  /// Parses user USD text (e.g. `"12.50"` or `"$0.75"`) into exact integer micro-USD (`<= 1e15`),
  /// rejecting negative, overflow, and ambiguous comma-decimal inputs.
  static int? parseUsdToMicros(String raw) {
    var s = raw.trim();
    if (s.startsWith(r'$')) s = s.substring(1).trim();
    if (s.contains(',')) {
      if (!RegExp(r'^\d{1,3}(?:,\d{3})+(?:\.\d*)?$').hasMatch(s)) return null;
      s = s.replaceAll(',', '');
    }
    if (!RegExp(r'^(?:\d+(?:\.\d{0,6})?|\.\d{1,6})$').hasMatch(s)) return null;
    final parts = s.split('.');
    final whole = parts[0].isEmpty ? 0 : int.tryParse(parts[0]);
    final frac = parts.length < 2 ? 0 : int.tryParse(parts[1].padRight(6, '0'));
    if (whole == null || frac == null || whole > 1000000000) return null;
    return whole == 1000000000 && frac > 0 ? null : whole * 1000000 + frac;
  }

  // --- Shared getters forwarding to standalone stores ---

  List<LocalFontEntry> get systemFonts => prefs.systemFonts;
  bool get reduceMotionOverride =>
      session.safeMode || prefs.settings.reduceMotionOverride;
  bool get sendOnEnter => prefs.settings.sendOnEnter;
  bool get showTokenMetrics => prefs.settings.showTokenMetrics;
  EngineStorageStats? get storageStats => catalog.storageStats;
  int get walletDailySpendMicros => catalog.walletDailySpendMicros;
  String? get loadingModelsProviderId => catalog.loadingModelsProviderId;
  EngineUpdateCheck? get updateCheck => catalog.updateCheck;
  bool get checkingUpdates => catalog.checkingUpdates;
  bool get stagingUpdate => catalog.stagingUpdate;
  bool get installingUpdate => catalog.installingUpdate;
  String? get pendingUpdateVersion => catalog.pendingUpdateVersion;
  bool get showUpdateBanner => catalog.showUpdateBanner;
  int get readyProviderCount {
    ensureShellStateSynced();
    return shellState.current.readyProviderCount;
  }

  bool get hasConfiguredProvider {
    ensureShellStateSynced();
    return shellState.current.hasConfiguredProvider;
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
  String get restoredDraft => threadStore.restoredDraft;
  int get draftEpoch => threadStore.draftEpoch;
  MediaOptions get mediaOptions => prefs.mediaOptions;
  Set<String> get disabledThinkingLevels => prefs.disabledThinkingLevels;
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

  ({EngineProvider provider, String modelId})? get readAloudModel =>
      modelCatalogController.readAloudModel;

  void toggleTheme() => unawaited(
    applySettingMutation(
      EngineSettingMutation.textValue('theme', isDark ? 'day' : 'night'),
      quiet: true,
    ),
  );

  // --- Base Contract Implementations ---

  @override
  void cleanupThreadState(String threadId) {
    super.cleanupThreadState(threadId);
    reconcileStagedAttachments();
  }

  @override
  void dispose() {
    unawaited(PastedFileStaging.wipeOwner(this, dataDir: session.bootDataDir));
    super.dispose();
  }

  @override
  EngineProvider? get activeProvider {
    ensureShellStateSynced();
    final pid = shellState.current.activeProviderId;
    if (pid == null) return null;
    return catalog.providers.where((p) => p.id == pid).firstOrNull;
  }

  @override
  List<ComposerAttachment> get attachments =>
      media.attachmentsFor(threadStore.activeThread?.id);
  @override
  void reconcileStagedAttachments() =>
      attachmentController.reconcileStagedAttachments();
  @override
  bool isStillOn(String threadId, int generation) =>
      threadActivationController.isStillOn(threadId, generation);
  @override
  void showToast(
    L10nKey key, {
    Map<String, Object?>? args,
    ToastTone tone = ToastTone.info,
    Duration? duration,
    L10nKey? actionKey,
    VoidCallback? onAction,
  }) => settingsController.showToast(
    key,
    args: args,
    tone: tone,
    duration: duration,
    actionKey: actionKey,
    onAction: onAction,
  );
  @override
  Future<void> openWebLink(String url) => settingsController.openWebLink(url);
  @override
  Future<void> copyText(String text) => settingsController.copyText(text);
  @override
  Future<bool> applySettingMutation(
    EngineSettingMutation mutation, {
    bool quiet = false,
    bool notifyUi = true,
  }) => settingsController.applySettingMutation(
    mutation,
    quiet: quiet,
    notifyUi: notifyUi,
  );
  @override
  Future<void> flushPendingDraft() =>
      composerDraftController.flushPendingDraft();
  @override
  void recordUiLog(String level, String category, String message) =>
      sessionOpsController.recordUiLog(level, category, message);
  @override
  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  ) => modelCatalogController.saveCachedModels(providerId, models);

  // --- Delegated Controller Entrypoints ---

  Future<void> selectThread(String threadId) =>
      threadController.selectThread(threadId);
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => threadController.createNewFolio(
    title: title,
    assistantId: assistantId,
    projectId: projectId,
  );
  void restoreSteeringAttachments(List<EngineNodeAttachment> items) =>
      composerDraftController.restoreSteeringAttachments(items);
  void openSettings([SettingsTab? tab]) => settingsController.openSettings(tab);
  void openSettingsAt(
    SettingsTab tab, {
    String? sectionKey,
    String? anchorKey,
    String? disclosureId,
    String? settingKey,
    String? providerId,
  }) => settingsController.openSettingsAt(
    tab,
    sectionKey: sectionKey,
    anchorKey: anchorKey,
    disclosureId: disclosureId,
    settingKey: settingKey,
    providerId: providerId,
  );
  void closeSettings() => settingsController.closeSettings();
  Future<void> persistCurrentWindowBounds() =>
      settingsController.persistCurrentWindowBounds();
  Future<void> refreshPrices() => modelCatalogController.refreshPrices();
  Future<void> recordRecentModel(String providerId, String modelId) =>
      modelCatalogController.recordRecentModel(providerId, modelId);
  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) => otaStorageController.checkForUpdates(
    feedUrlOverride: feedUrlOverride,
    background: background,
  );
  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  }) => providerCatalogController.fetchModelsForProvider(
    providerId,
    showErrorToast: showErrorToast,
  );
  Future<bool> saveProviderApiKey(String providerId, String rawKey) =>
      providerCatalogController.saveProviderApiKey(providerId, rawKey);
  Future<void> loadAgentWorkspaceConfig() =>
      threadWorkspaceController.loadAgentWorkspaceConfig();
  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  }) => threadBranchController.loadThreadKvExtras(
    threadId,
    generation,
    notifyOnComplete: notifyOnComplete,
  );
  Future<bool> submitPassage(String rawText, {String lane = 'steer'}) =>
      composerDraftController.submitPassage(rawText, lane: lane);
  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
    String? providerId,
    String? modelId,
  }) => messageMutationController.regenerateFromAssistantNode(
    assistantNode,
    guidance: guidance,
    providerId: providerId,
    modelId: modelId,
  );
  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) => threadSearchController.updateSearch(
    query,
    preferredNodeId: preferredNodeId,
    revealMatch: revealMatch,
  );
  Future<void> revealNode(String threadId, String nodeId) =>
      threadBranchController.revealNode(threadId, nodeId);
  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  }) => threadSearchController.refreshInlineFindMatches(
    preferredNodeId: preferredNodeId,
    hits: hits,
  );
  Future<void> setWorkspaceRootPath(String path) =>
      threadWorkspaceController.setWorkspaceRootPath(path);
  Future<void> setWebSearchEndpoint(String endpoint) =>
      assistantCatalogController.setWebSearchEndpoint(endpoint);
  Future<void> addMcpServer(EngineMcpServerConfig server) =>
      mcpController.addMcpServer(server);
  Future<bool> setMcpToken(String serverId, String token) =>
      mcpController.setMcpToken(serverId, token);
  void closeAttachmentPreview() =>
      threadTransferController.closeAttachmentPreview();
  void closePinnedPanel() => settingsController.closePinnedPanel();
  void closeTurnDetails() => threadTransferController.closeTurnDetails();
  void insertDraftText(String text) =>
      composerDraftController.insertDraftText(text);
  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => libraryController.refreshChatFiles(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  Future<void> refreshCheckpoints() => libraryController.refreshCheckpoints();
  Future<void> loadExtendedKvPrefs() =>
      settingsController.loadExtendedKvPrefs();
  Future<int> refreshThreadGrounding({
    bool notifyOnComplete = true,
    int? generation,
  }) => threadBranchController.refreshThreadGrounding(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  Future<int> refreshTodos({bool notifyOnComplete = true, int? generation}) =>
      threadBranchController.refreshTodos(
        notifyOnComplete: notifyOnComplete,
        generation: generation,
      );
  Future<void> refreshWorkspaceHooks() =>
      threadWorkspaceController.refreshWorkspaceHooks();
  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      providerCatalogController.loadProviderAdvanced(providerId);
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => providerCatalogController.resolveProviderEndpoint(dialect, baseUrl);
}
