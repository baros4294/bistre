import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_memory.dart';
import '../../chat/composer/media_options_control.dart';
import 'folio_controller_base.dart';
import 'folio_controller_boot.dart';
import 'folio_controller_catalog.dart';
import 'folio_controller_chat.dart';
import 'folio_controller_extras.dart';
import 'folio_controller_library.dart';
import 'folio_controller_media.dart';
import 'folio_controller_models.dart';
import 'folio_controller_navigation.dart';
import 'folio_controller_runs.dart';
import 'folio_controller_session.dart';
import 'folio_controller_studio.dart';
import 'folio_controller_threads.dart';
import 'session_store.dart';
import 'thread_store.dart';
import 'ui_prefs_store.dart';

export '../chrome/shortcut_combo.dart'
    show ShortcutActionSpec, kDefaultQuickEntryShortcut;
export 'assistant_tool_config.dart';
export 'catalog_store.dart';
export 'folio_controller_models.dart';
export 'kv_persistence_helper.dart' show handleKeyboardImageInsertion;
export 'media_voice_store.dart';
export 'session_store.dart';
export 'store_routing.dart' show ShellStoreBindings, StoreMask;
export 'thread_store.dart';
export 'ui_display_prefs.dart';
export 'ui_prefs_store.dart';

/// Pure `ChangeNotifier` state coordinator for Bistre's native desktop & mobile UI.
///
/// Domain state is owned by five standalone stores ([session], [threadStore],
/// [catalog], [media], and [prefs]) with narrow `ValueNotifier`s for hot paths.
/// All persistence, OS secret vault operations, HTTP streaming, FTS5 search,
/// OTA, and settings delegate strictly to [BistreEngineGateway].
class FolioController extends FolioControllerBase
    with
        FolioBootMixin,
        FolioCatalogMixin,
        FolioChatMixin,
        FolioExtrasMixin,
        FolioLibraryMixin,
        FolioMediaMixin,
        FolioNavigationMixin,
        FolioRunsMixin,
        FolioSessionMixin,
        FolioStudioMixin,
        FolioThreadsMixin {
  FolioController({
    required super.gateway,
    required super.defaultThreadTitle,
    super.onLocaleSynced,
    super.translateKey,
    super.isDevEnvironment,
    super.clock,
    super.pendingCrashReport,
  });

  static const Duration searchDebounce = ThreadStore.searchDebounce;
  static const Duration settingsSaveDebounce =
      UiPrefsStore.settingsSaveDebounce;
  static const Duration sidebarSaveDebounce = UiPrefsStore.sidebarSaveDebounce;

  static String extractDiagnosticKey(Object error) =>
      FolioControllerBase.extractDiagKey(error);

  static String? extractDiagnosticDetail(Object error) =>
      FolioControllerBase.extractDiagDetail(error);

  static String? extractDiagnosticReason(String? detail) =>
      FolioControllerBase.extractDiagReason(detail);

  /// Parses user USD text (e.g. `"12.50"` or `"$0.75"`) into exact integer micro-USD (`<= 1e15`),
  /// rejecting negative, overflow, and ambiguous comma-decimal inputs (`A-047`).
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

  String? get pendingCrashReport => session.pendingCrashReport;
  FolioLayoutMode get layoutMode => prefs.settings.layoutMode == 'bubbles'
      ? FolioLayoutMode.bubbles
      : FolioLayoutMode.openFolio;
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
  int get readyProviderCount =>
      catalog.providers.where((p) => p.isReady).length;
  bool get hasConfiguredProvider => readyProviderCount > 0;
  bool isThreadStreaming(String threadId) =>
      session.liveRuns.containsKey(threadId) ||
      session.startingRuns.contains(threadId);
  int get backgroundStreamingCount => session.liveRuns.keys
      .where((t) => t != threadStore.activeThread?.id)
      .length;
  int get activeThreadSpendMicros =>
      threadStore.partialThreadSpendMicros ??
      threadStore.nodes.fold<int>(
        0,
        (sum, n) => sum + (n.usageMeta?.costMicros ?? 0),
      );
  bool get tabSwitcherOpen => prefs.tabSwitcherOpen;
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

  bool get hasAnyActiveRun =>
      session.liveRuns.isNotEmpty || session.agentRuns.any((r) => r.isActive);
  int get activeRunCount => session.agentRuns.where((r) => r.isActive).length;
  List<EngineAgentRun> get agentRuns => session.agentRuns;
  List<EngineSteeringMessage> get pendingSteering =>
      session.pendingSteeringFor(activeThread?.id);
  EnginePowerGuardStatus get powerStatus => session.powerStatus;
  bool get studioPaneOpen => prefs.studioPaneOpen;
  bool get sidebarOpen => prefs.sidebarOpen;
  bool get inspectorOpen => prefs.inspectorOpen;
  SidebarTab get sidebarTab => prefs.sidebarTab;
  String get sidebarFilter => prefs.sidebarFilterQuery.value;
  bool get searchPanelOpen => prefs.searchPanelOpen;
  bool get searchAllThreads => threadStore.search.allThreads;
  String get searchQuery => threadStore.search.query;
  List<EngineSearchHit> get searchHits => threadStore.search.hits;
  String? get quotedExcerpt => threadStore.quotedExcerpt;
  bool get settingsOpen => prefs.settingsOpen;
  bool get settingsOpenedExplicitly => prefs.settingsOpenedExplicitly;
  SettingsTab get settingsTab => prefs.settingsTab;
  bool get projectEditorOpen => prefs.projectEditorOpen;
  bool get assistantEditorOpen => prefs.assistantEditorOpen;
  String? get editingAssistantId => catalog.editingAssistantId;
  bool get commandPaletteOpen => prefs.commandPaletteOpen;
  L10nKey? get toastKey => prefs.toast.value?.key;
  L10nKey? get toastActionKey => prefs.toast.value?.actionKey;
  DateTime? get backoffRetryAt => session.backoffRetryAt;
  String get restoredDraft => threadStore.restoredDraft;
  int get draftEpoch => threadStore.draftEpoch;
  bool get draftSaved => threadStore.draftSavedState.value;
  String? get lastDiagnosticKey => session.lastDiagnosticKey;
  String? get lastDiagnosticReason => session.lastDiagnosticReason;
  MediaOptions get mediaOptions => prefs.mediaOptions;
  Set<String> get disabledThinkingLevels => prefs.disabledThinkingLevels;
  bool get hasEarlierNodes => threadStore.hasEarlierNodes;
  @visibleForTesting
  int get debugBranchIndexBuilds => threadStore.branchIndexBuilds;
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

  // --- Crash report, memory mode, diagnostics, branches, and context limits ---

  void setPendingCrashReport(String? report) {
    final clean = report?.trim();
    session.pendingCrashReport = (clean == null || clean.isEmpty)
        ? null
        : clean;
    notify(StoreMask.session);
  }

  void dismissCrashReport() {
    if (session.pendingCrashReport == null) return;
    session.pendingCrashReport = null;
    notify(StoreMask.session);
  }

  Future<void> copyCrashReport() async {
    final report = session.pendingCrashReport;
    if (report == null) return;
    await Clipboard.setData(ClipboardData(text: report));
    session.pendingCrashReport = null;
    showToast(L10nKey.toastCopied);
    notify(StoreMask.session);
  }

  @override
  void setLowMemoryMode(bool enabled) {
    session.lowMemoryMode = enabled;
    liveTurn.minInterval = enabled ? kLowMemoryFrameInterval : Duration.zero;
    notify(StoreMask.session | StoreMask.appearance);
  }

  bool codeWrapFor(double width) => switch (prefs.settings.codeWrapMode) {
    'on' => true,
    'off' => false,
    _ => width < BistreBreakpoints.compactPane,
  };

  Future<void> setCodeWrapMode(String mode) =>
      updateSettings(prefs.settings.copyWith(codeWrapMode: mode));

  Future<void> retryNow() async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null || !session.liveRuns.containsKey(threadId)) return;
    session.clearBackoffFor(threadId);
    notify(StoreMask.sessionComposer);
    await guardVoid(() => gateway.retryRunNow(threadId));
  }

  void clearDiagnostic() {
    if (session.lastDiagnosticKey == null) return;
    session.clearDiagnosticFor(threadStore.activeThread?.id);
    notify(StoreMask.sessionComposer);
  }

  List<EngineThread> get filteredThreads =>
      threadStore.filteredThreadsFor(prefs.sidebarFilterQuery.value);

  List<EngineThread> get pinnedThreads =>
      threadStore.pinnedThreadsFor(prefs.sidebarFilterQuery.value);

  BranchSlotInfo? branchInfoFor(EngineNode node) {
    final parentKey = threadStore.parentKeyOf(node);
    if (parentKey == '__root__' && threadStore.hasEarlierNodes) return null;
    final siblings = threadStore.childrenByParent[parentKey];
    if (siblings == null || siblings.length <= 1) return null;
    final idx = siblings.indexWhere((n) => n.id == node.id);
    if (idx < 0) return null;
    return BranchSlotInfo(
      parentKey: parentKey,
      index: idx,
      total: siblings.length,
    );
  }

  void selectSiblingBranch(String parentKey, int delta) {
    final siblings = threadStore.childrenByParent[parentKey];
    if (siblings == null || siblings.length <= 1) return;
    final current =
        threadStore.selectedChildIndex[parentKey] ?? (siblings.length - 1);
    threadStore.selectedChildIndex[parentKey] = (current + delta).clamp(
      0,
      siblings.length - 1,
    );
    threadStore.branchSelectionVersion++;
    notify(StoreMask.thread);
  }

  void selectSiblingNodeById(String parentKey, String nodeId) {
    final siblings = threadStore.childrenByParent[parentKey];
    if (siblings == null) return;
    final idx = siblings.indexWhere((n) => n.id == nodeId);
    if (idx < 0) return;
    threadStore.selectedChildIndex[parentKey] = idx;
    threadStore.branchSelectionVersion++;
    threadStore.branchGeneration++;
    notify(StoreMask.threadCtx);
  }

  int? get activeContextLimitOrFetch {
    _ensureContextLimit();
    return activeContextLimit;
  }

  int? get activeContextLimit => catalog.contextLimitModel == _contextLimitKey
      ? catalog.contextLimit
      : null;

  EngineModelCatalogInfo? get activeModelInfo {
    _ensureContextLimit();
    return catalog.contextLimitModel == _contextLimitKey
        ? catalog.modelInfo
        : null;
  }

  String get _contextLimitKey => '${activeProvider?.id ?? ''}\n$activeModelId';

  void _ensureContextLimit() {
    final providerId = activeProvider?.id ?? '';
    final model = activeModelId;
    final key = _contextLimitKey;
    if (providerId.isEmpty ||
        model.isEmpty ||
        key == catalog.contextLimitModel) {
      return;
    }
    catalog.contextLimitModel = key;
    catalog.contextLimit = null;
    catalog.modelInfo = null;
    unawaited(
      gateway
          .lookupModelCatalogInfo(providerId, model)
          .then((info) {
            if (catalog.contextLimitModel != key) return;
            catalog.modelInfo = info;
            notify(StoreMask.provider);
          })
          .catchError((Object e) => noteNonFatal('model_info', e)),
    );
    unawaited(
      gateway
          .modelContextTokens(providerId, model)
          .then((limit) {
            if (catalog.contextLimitModel != key) return;
            catalog.contextLimit = limit;
            notify(StoreMask.provider);
          })
          .catchError((Object e) => noteNonFatal('context_limit', e)),
    );
  }

  @override
  Future<bool> refreshAgentRuns() async {
    try {
      session.agentRuns = await gateway.listAgentRuns(
        limit: SessionStore.kAgentRunsPageLimit,
      );
      return true;
    } catch (e) {
      noteNonFatal('list_agent_runs', e);
      return false;
    }
  }

  // --- Quick Entry & Projects ---

  Future<void> setQuickEntryShortcut(String combo) async {
    await saveUiPrefs(prefs.uiPrefs.copyWith(quickEntryShortcut: combo));
    await BistreDesktopHost.setQuickEntryHotkey(combo);
  }

  List<EngineProject> get projects => catalog.projects;
  String? get editingProjectId => catalog.editingProjectId;

  EngineProject? projectOf(EngineThread? thread) => thread == null
      ? null
      : catalog.projects.where((p) => p.id == thread.workspaceId).firstOrNull;

  @override
  String get workspaceRootPath {
    final folder = projectOf(threadStore.activeThread)?.folderPath.trim() ?? '';
    return folder.isNotEmpty ? folder : threadStore.workspaceRootPath;
  }

  void openProjectEditor(String projectId) {
    catalog.editingProjectId = projectId;
    prefs.openInlineEditor(project: true);
    notify(StoreMask.catalog | StoreMask.prefs);
  }

  void openProjectSettings([String? projectId]) {
    if (projectId != null) catalog.editingProjectId = projectId;
    openSettings(SettingsTab.projects);
  }

  void openAssistantSettings([String? assistantId]) {
    if (assistantId != null) catalog.editingAssistantId = assistantId;
    openSettings(SettingsTab.assistants);
  }

  @override
  Future<void> loadProjects() async {
    try {
      catalog.projects = await gateway.listProjects();
    } catch (e) {
      noteNonFatal('load_projects', e);
    }
  }

  Future<EngineProject?> saveProject(EngineProject project) async {
    try {
      final saved = await gateway.saveProject(project);
      catalog.projects = await gateway.listProjects();
      if (catalog.editingProjectId == '') catalog.editingProjectId = saved.id;
      syncChatFolder();
      showToast(L10nKey.toastSettingsSaved);
      notify(StoreMask.thread | StoreMask.catalog);
      return saved;
    } catch (e) {
      fail(e);
      return null;
    }
  }

  Future<void> deleteProject(String projectId) => guardVoid(() async {
    await gateway.deleteProject(projectId);
    if (catalog.editingProjectId == projectId) catalog.editingProjectId = null;
    await _reloadProjectsAndChats();
    showToast(L10nKey.toastDeleted);
  });

  Future<void> moveThreadToProject(String threadId, String? projectId) =>
      guardVoid(() async {
        await gateway.moveThreadToProject(threadId, projectId);
        await _reloadProjectsAndChats();
      });

  EngineProject? get folderProject => switch (projectOf(activeThread)) {
    final p? when p.folderPath.trim().isNotEmpty => p,
    _ => null,
  };

  Future<EngineWorkspaceHooksStatus?> projectHooks(String folder) async {
    if (folder.trim().isEmpty) return null;
    try {
      return await gateway.workspaceHooksStatus(folder.trim());
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      return null;
    }
  }

  Future<void> approveProjectHooks(String folder, String digest) =>
      guardVoid(() async {
        await gateway.approveWorkspaceHooks(folder.trim(), digest);
        showToast(L10nKey.toastSettingsSaved);
      });

  Future<void> createChatInProject(String projectId) =>
      createNewFolio(projectId: projectId);

  Future<void> _reloadProjectsAndChats() async {
    final (projects, threads) = await (
      gateway.listProjects(),
      gateway.listThreads(),
    ).wait;
    catalog.projects = projects;
    threadStore
      ..threads = withoutPendingDeletes(threads)
      ..syncActiveThreadFromList();
    syncChatFolder();
    notify(StoreMask.thread | StoreMask.catalog);
  }

  @override
  void syncChatFolder() {
    if (workspaceRootPath.trim() != threadStore.branchRoot) {
      unawaited(refreshGitBranch());
    }
  }

  // --- Windowed History Paging ---

  @override
  Future<({List<EngineNode> nodes, bool earlier})> loadNodes(
    String threadId, {
    int keep = 0,
  }) async {
    final nodes = <EngineNode>[];
    String? before;
    while (true) {
      final page = await gateway.listNodesWindow(
        threadId: threadId,
        beforeNodeId: before,
        limit: kFeedPage + 1,
      );
      final more = page.length > kFeedPage;
      nodes.insertAll(0, more ? page.sublist(1) : page);
      if (!more) return (nodes: nodes, earlier: false);
      if (nodes.length >= keep) return (nodes: nodes, earlier: true);
      before = nodes.first.id;
    }
  }

  @override
  Future<void> reloadActiveNodes(String threadId) async {
    final page = await loadNodes(threadId, keep: threadStore.nodes.length);
    final spend = page.earlier
        ? await gateway.getThreadSpendMicros(threadId)
        : null;
    if (threadStore.activeThread?.id != threadId) return;
    threadStore.nodes = threadStore.visibleNodesFor(threadId, page.nodes);
    threadStore.hasEarlierNodes = page.earlier;
    threadStore.partialThreadSpendMicros = spend;
  }

  @override
  Future<bool> loadEarlierNodes() async {
    final thread = threadStore.activeThread?.id;
    final anchor = threadStore.nodes.firstOrNull?.id;
    if (thread == null || anchor == null || !threadStore.hasEarlierNodes) {
      return false;
    }
    if (threadStore.loadingEarlierNodes) return false;
    threadStore.loadingEarlierNodes = true;
    try {
      final page = await gateway.listNodesWindow(
        threadId: thread,
        beforeNodeId: anchor,
        limit: kFeedPage + 1,
      );
      if (threadStore.activeThread?.id != thread ||
          threadStore.nodes.firstOrNull?.id != anchor) {
        return false;
      }
      final more = page.length > kFeedPage;
      threadStore.nodes = <EngineNode>[
        ...(more ? page.sublist(1) : page),
        ...threadStore.nodes,
      ];
      threadStore.hasEarlierNodes = more;
      threadStore.selectedChildIndex.remove('__root__');
      threadStore.branchSelectionVersion++;
      if (!more) threadStore.partialThreadSpendMicros = null;
      notify(StoreMask.thread);
      return page.isNotEmpty;
    } catch (e) {
      fail(e);
      return false;
    } finally {
      threadStore.loadingEarlierNodes = false;
    }
  }

  @override
  Future<void> loadEarlierUntil(bool Function() found) async {
    while (!found() && threadStore.hasEarlierNodes) {
      if (!await loadEarlierNodes()) return;
    }
  }

  @override
  Future<void> loadAllEarlierNodes() => loadEarlierUntil(() => false);

  Future<int> _refreshActiveThreadMeta(
    String tag,
    Future<bool> Function(String tid, bool Function() isAlive) loader, {
    bool notifyOnComplete = true,
  }) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return 0;
    final gen = threadStore.threadGeneration;
    try {
      final changed = await loader(tid, () => isStillOn(tid, gen));
      if (!changed) return 0;
      if (notifyOnComplete) notify(StoreMask.thread);
      return StoreMask.thread;
    } catch (e) {
      noteNonFatal(tag, e);
      return 0;
    }
  }

  @override
  Future<int> refreshThreadSummary({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'thread_summary',
        (tid, alive) => threadStore.loadThreadSummary(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
      );

  @override
  Future<int> refreshTreeOutline({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'tree_outline',
        (tid, alive) => threadStore.loadTreeOutline(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
      );

  void _patchQuiet(EngineSettings Function(EngineSettings s) patch) =>
      unawaited(applySettingsPatch(patch, quiet: true));

  void toggleTheme() =>
      _patchQuiet((s) => s.copyWith(theme: isDark ? 'day' : 'night'));

  void toggleLayoutMode() => _patchQuiet(
    (s) => s.copyWith(
      layoutMode: layoutMode == FolioLayoutMode.openFolio
          ? 'bubbles'
          : 'open_folio',
    ),
  );

  void syncLocale(String locale) =>
      _patchQuiet((s) => s.copyWith(locale: locale));

  Future<void> resetActiveThreadOverrides() => updateActiveThreadOverrides(
    clearProviderOverride: true,
    clearModelOverride: true,
    clearSystemPromptOverride: true,
    clearTemperature: true,
    clearMaxOutputTokens: true,
    clearTopP: true,
  );

  @override
  void dismissToast({bool triggerExpire = false}) {
    if (session.disposed) return;
    toast.dismiss(triggerExpire: triggerExpire);
  }
}
