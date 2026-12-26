import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/composer/media_options_control.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'catalog_controller.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'session_controller.dart';
import 'session_store.dart';
import 'settings_controller.dart';
import 'stores/render_projection_sync.dart';
import 'thread_controller.dart';
import 'thread_store.dart';

export '../chrome/shell_search_coordinator.dart' show InlineFindMatch;
export '../chrome/shortcut_combo.dart' show ShortcutActionSpec;
export 'assistant_tool_config.dart';
export 'catalog_controller.dart';
export 'catalog_store.dart';
export 'folio_controller_models.dart';
export 'kv_persistence_helper.dart' show handleKeyboardImageInsertion;
export 'media_voice_store.dart';
export 'session_controller.dart';
export 'session_store.dart';
export 'settings_controller.dart';
export 'store_routing.dart' show ShellStoreBindings, StoreMask;
export 'thread_controller.dart';
export 'thread_store.dart';
export 'ui_display_prefs.dart';
export 'ui_prefs_store.dart';

/// Pure `ChangeNotifier` state coordinator for Bistre's native desktop & mobile UI.
///
/// Domain operations are decomposed into four direct controllers:
/// - [threadController] ([ThreadController]): threads, chat messages, branching, search, workspace, export
/// - [catalogController] ([CatalogController]): providers, model catalog, assistants, skills, MCP, memory, cron, OTA
/// - [settingsController] ([SettingsController]): settings, appearance, fonts, shortcuts, navigation, modals, workbench
/// - [sessionController] ([SessionController]): boot/shutdown, event bus, agent runs, steering, attachments, voice/media
///
/// All persistence, OS secret vault operations, HTTP streaming, FTS5 search,
/// OTA, and settings delegate directly to [BistreEngineGateway] with zero undo queues.
class FolioController extends FolioControllerBase {
  FolioController({
    required super.gateway,
    required super.defaultThreadTitle,
    super.onLocaleSynced,
    super.translateKey,
    super.isDevEnvironment,
    super.clock,
    super.pendingCrashReport,
  });

  late final ThreadController threadController = ThreadController(this);
  late final CatalogController catalogController = CatalogController(this);
  late final SettingsController settingsController = SettingsController(this);
  late final SessionController sessionController = SessionController(this);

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
  int get readyProviderCount =>
      catalog.providers.where((p) => p.isReady).length;
  bool get hasConfiguredProvider => readyProviderCount > 0;
  @override
  bool isThreadStreaming(String threadId) =>
      session.isThreadActiveOrPending(threadId, now());
  int get backgroundStreamingCount {
    final activeId = threadStore.activeThread?.id;
    final ids = <String>{
      ...session.activeRunThreadIds(),
      ...session.pendingStartThreadIds(now()),
    };
    if (activeId != null) ids.remove(activeId);
    return ids.length;
  }

  int get activeThreadSpendMicros =>
      threadStore.partialThreadSpendMicros ??
      threadStore.visibleBranchNodes.fold<int>(
        0,
        (sum, n) => sum + (n.usageMeta?.costMicros ?? 0),
      );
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

  bool get hasAnyActiveRun => session.hasAnyActiveOrPendingRun(now());
  int get activeRunCount => session.agentRuns.where((r) => r.isActive).length;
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
  @override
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
    session.pendingCrashReport = clean == null || clean.isEmpty ? null : clean;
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

  @override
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

  List<EngineThread> get filteredThreads =>
      threadStore.filteredThreadsFor(prefs.sidebarFilterQuery.value);

  List<EngineThread> get pinnedThreads =>
      threadStore.pinnedThreadsFor(prefs.sidebarFilterQuery.value);

  List<EngineNode> get filteredPinnedNodes =>
      threadStore.pinnedNodesFor(prefs.sidebarFilterQuery.value);

  BranchSlotInfo? branchInfoFor(EngineNode node) {
    final pager = threadStore.branchPagerForNode(node.id);
    if (pager == null || pager.total <= 1) return null;
    return BranchSlotInfo(
      parentKey: pager.parentKey,
      index: pager.index,
      total: pager.total,
    );
  }

  @override
  void onBranchProjectionSynced() {
    unawaited(threadController.refreshTodos());
  }

  void selectSiblingBranch(String parentKey, int delta) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final cur = threadStore.selectedChildIndex[parentKey] ?? pager.index;
    selectSiblingBranchIndex(parentKey, cur + delta);
  }

  void selectSiblingBranchIndex(String parentKey, int index) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    final clamped = index.clamp(0, pager.total - 1);
    threadStore.selectedChildIndex[parentKey] = clamped;
    if (threadStore.compareSiblingIndex[parentKey] == clamped) {
      threadStore.compareSiblingIndex[parentKey] = clamped > 0
          ? clamped - 1
          : 1;
    }
    threadStore.branchSelectionVersion++;
    threadStore.transitions.invalidateBranch();
    notify(StoreMask.thread);
  }

  List<EngineNode> siblingNodesFor(String parentKey) {
    final cached = threadStore.compareSiblingsByParent[parentKey];
    if (cached != null) return cached;
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.siblingIds.length <= 1) {
      return const <EngineNode>[];
    }
    unawaited(_hydrateCompareSiblings(parentKey));
    final tid = threadStore.activeThread?.id ?? '';
    return [
      for (final id in pager.siblingIds)
        threadStore.nodeById(id) ??
            EngineNode(
              id: id,
              threadId: tid,
              parentId: parentKey == '__root__' ? null : parentKey,
              role: 'assistant',
              content: '',
              createdAtMs: 0,
            ),
    ];
  }

  int descendantCountFor(String rootNodeId) =>
      threadStore.compareDescendantsById[rootNodeId] ?? 1;

  Future<void> _hydrateCompareSiblings(String parentKey) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    final all = await gateway.listNodes(tid);
    if (session.disposed || threadStore.activeThread?.id != tid) return;
    final loaded = <String>{for (final n in all) n.id};
    final byParent = <String, List<EngineNode>>{};
    for (final n in all) {
      final k = n.parentId != null && loaded.contains(n.parentId)
          ? n.parentId!
          : '__root__';
      (byParent[k] ??= <EngineNode>[]).add(n);
    }
    final siblings = byParent[parentKey] ?? const <EngineNode>[];
    threadStore.compareSiblingsByParent[parentKey] = siblings;
    for (final s in siblings) {
      var count = 0;
      final stack = <String>[s.id];
      final visited = <String>{};
      while (stack.isNotEmpty && count < 512) {
        final id = stack.removeLast();
        if (!visited.add(id)) continue;
        count++;
        for (final child in byParent[id] ?? const <EngineNode>[]) {
          stack.add(child.id);
        }
      }
      threadStore.compareDescendantsById[s.id] = count;
    }
    notify(StoreMask.thread);
  }

  bool isComparingBranch(String parentKey) =>
      threadStore.comparingBranchParents.contains(parentKey);

  int? compareSiblingIndexFor(String parentKey) =>
      threadStore.compareSiblingIndex[parentKey];

  void toggleBranchCompare(String parentKey) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    if (threadStore.comparingBranchParents.remove(parentKey)) {
      threadStore.compareSiblingsByParent.remove(parentKey);
      if (threadStore.comparingBranchParents.isEmpty) {
        threadStore.compareDescendantsById.clear();
      }
    } else {
      threadStore.comparingBranchParents.add(parentKey);
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    notify(StoreMask.thread);
  }

  void setCompareBranchIndex(String parentKey, int index) {
    final pager = threadStore.branchPagerForParent(parentKey);
    if (pager == null || pager.total <= 1) return;
    threadStore.compareSiblingIndex[parentKey] = index.clamp(
      0,
      pager.total - 1,
    );
    threadStore.comparingBranchParents.add(parentKey);
    if (!threadStore.compareSiblingsByParent.containsKey(parentKey)) {
      unawaited(_hydrateCompareSiblings(parentKey));
    }
    notify(StoreMask.thread);
  }

  void toggleLatestForkCompare() {
    for (final node in visibleBranchNodes.reversed) {
      final info = branchInfoFor(node);
      if (info != null) {
        toggleBranchCompare(info.parentKey);
        revealRequest
          ..value = null
          ..value = node.id;
        return;
      }
    }
  }

  void jumpToPreviousUserPrompt() {
    final prompts = visibleBranchNodes
        .where((n) => n.role == 'user')
        .toList(growable: false);
    if (prompts.isEmpty) return;
    final lastId = threadStore.lastJumpedPromptNodeId;
    final idx = lastId == null
        ? prompts.length - 1
        : prompts.indexWhere((n) => n.id == lastId);
    final nextIdx = idx <= 0 ? prompts.length - 1 : idx - 1;
    final target = prompts[nextIdx];
    threadStore.lastJumpedPromptNodeId = target.id;
    revealRequest
      ..value = null
      ..value = target.id;
  }

  @override
  void selectSiblingNodeById(String parentKey, String nodeId) {
    final pager = threadStore.branchPagerForParent(parentKey);
    final idx = pager?.siblingIds.indexOf(nodeId) ?? -1;
    if (idx < 0) return;
    threadStore.selectedChildIndex[parentKey] = idx;
    threadStore.branchSelectionVersion++;
    threadStore.transitions.invalidateBranch();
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
    final pid = activeProvider?.id ?? '',
        model = activeModelId,
        key = _contextLimitKey;
    if (pid.isEmpty || model.isEmpty || key == catalog.contextLimitModel) {
      return;
    }
    catalog
      ..contextLimitModel = key
      ..contextLimit = null
      ..modelInfo = null;
    void fetch<T>(String tag, Future<T> future, void Function(T) assign) =>
        unawaited(
          future
              .then((v) {
                if (catalog.contextLimitModel != key) return;
                assign(v);
                notify(StoreMask.provider);
              })
              .catchError((Object e) => noteNonFatal(tag, e)),
        );
    fetch(
      'model_info',
      gateway.lookupModelCatalogInfo(pid, model),
      (v) => catalog.modelInfo = v,
    );
    fetch(
      'context_limit',
      gateway.modelContextTokens(pid, model),
      (v) => catalog.contextLimit = v,
    );
  }

  @override
  Future<bool> refreshAgentRuns() => runNonFatal('list_agent_runs', () async {
    final snapshotSeq = session.nextRunSnapshotSeq();
    final (active, recent) = await (
      gateway.listAgentRuns(onlyActive: true),
      gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
    ).wait;
    if (session.disposed) return false;
    final activeChanged = sessionController.applyRunsSnapshot(
      active,
      recent,
      snapshotSeq: snapshotSeq,
    );
    notify(activeChanged ? StoreMask.run : StoreMask.session);
    return true;
  }, false);

  // --- Projects ---

  List<EngineProject> get projects => catalog.projects;

  @override
  String get workspaceRootPath => threadStore.workspaceRootPath;

  Future<void> moveThreadToProject(String threadId, String? projectId) =>
      guardVoid(() async {
        await gateway.moveThreadsToProjectBatch([threadId], projectId);
        await _reloadProjectsAndChats();
      });

  Future<void> createChatInProject(String projectId) =>
      createNewFolio(projectId: projectId);

  Future<void> _reloadProjectsAndChats({int extraMask = 0}) async {
    final threads = await gateway.listThreads();
    threadStore
      ..threads = threads
      ..syncActiveThreadFromList();
    syncChatFolder();
    notify(StoreMask.thread | StoreMask.catalog | extraMask);
  }

  @override
  void syncChatFolder() {
    if (workspaceRootPath.trim() != threadStore.branchRoot) {
      unawaited(threadController.refreshGitBranch());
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
    final proj = await gateway.getThreadRenderProjection(
      EngineRenderProjectionRequest(
        threadId: threadId,
        selectedChildren: Map<String, int>.of(threadStore.selectedChildIndex),
        showThinkingCards: prefs.uiPrefs.showThinkingCards,
        showToolCards: prefs.uiPrefs.showToolCards,
        isStreaming: isThreadStreaming(threadId),
        limit: threadStore.activeWindowLimit,
      ),
    );
    final spend = proj.hasEarlier
        ? await gateway.getThreadSpendMicros(threadId)
        : null;
    if (threadStore.activeThread?.id != threadId) return;
    seedThreadRenderProjection(this, threadId, proj);
    threadStore.partialThreadSpendMicros = spend;
  }

  Future<bool> loadEarlierNodes() async {
    final thread = threadStore.activeThread?.id;
    final anchor = threadStore.oldestLoadedNodeId;
    if (thread == null ||
        anchor == null ||
        !threadStore.hasEarlierNodes ||
        threadStore.loadingEarlierNodes) {
      return false;
    }
    threadStore.loadingEarlierNodes = true;
    try {
      return await guardOr<bool>(false, () async {
        final page = await gateway.listNodesWindow(
          threadId: thread,
          beforeNodeId: anchor,
          limit: kFeedPage + 1,
        );
        if (threadStore.activeThread?.id != thread ||
            threadStore.oldestLoadedNodeId != anchor) {
          return false;
        }
        final more = page.length > kFeedPage;
        final trimmed = more ? page.sublist(1) : page;
        if (trimmed.isEmpty) return false;
        final prevLimit = threadStore.activeWindowLimit;
        threadStore
          ..activeWindowLimit = prevLimit + trimmed.length
          ..selectedChildIndex.remove('__root__')
          ..branchSelectionVersion += 1;
        await loadEarlierRenderProjectionPage(
          this,
          fromNodeId: trimmed.first.id,
        );
        if (!more) {
          threadStore.partialThreadSpendMicros = null;
        }
        notify(StoreMask.thread);
        return true;
      });
    } finally {
      threadStore.loadingEarlierNodes = false;
    }
  }

  Future<void> loadEarlierUntil(bool Function() found) async {
    while (!found() && threadStore.hasEarlierNodes) {
      if (!await loadEarlierNodes()) return;
    }
  }

  Future<int> _refreshActiveThreadMeta(
    String tag,
    Future<bool> Function(String tid, bool Function() isAlive) loader, {
    bool notifyOnComplete = true,
    int mask = StoreMask.thread,
  }) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return 0;
    final gen = threadEpoch;
    return runNonFatal(tag, () async {
      if (!await loader(tid, () => isStillOn(tid, gen))) return 0;
      if (notifyOnComplete) notify(mask);
      return mask;
    }, 0);
  }

  @override
  Future<int> refreshThreadSummary({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'thread_summary',
        (tid, alive) => threadStore.loadThreadSummary(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
        mask: StoreMask.panel,
      );

  @override
  Future<int> refreshTreeOutline({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'tree_outline',
        (tid, alive) => threadStore.loadTreeOutline(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
      );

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

  // --- Base Contract Delegations to the 4 Focused Controllers ---

  @override
  EngineProvider? get activeProvider => sessionController.activeProvider;
  @override
  String get activeModelId => sessionController.activeModelId;
  @override
  bool get androidKeepReadyInBackground =>
      sessionController.androidKeepReadyInBackground;
  @override
  AndroidPowerState get androidPowerState =>
      sessionController.androidPowerState;
  @override
  List<EngineBackgroundTask> get backgroundTasks =>
      sessionController.backgroundTasks;
  @override
  bool get dictationPaused => sessionController.dictationPaused;
  @override
  bool get liveVoiceHandsFree => sessionController.liveVoiceHandsFree;
  @override
  String? get lastDiagnosticDetail => sessionController.lastDiagnosticDetail;
  @override
  List<ComposerAttachment> get attachments => sessionController.attachments;
  @override
  ({EngineProvider provider, String modelId})? get readAloudModel =>
      catalogController.readAloudModel;
  @override
  String get sideQuestion => sessionController.sideQuestion;
  @override
  String? get sideAnswer => sessionController.sideAnswer;

  @override
  void reconcileStagedAttachments() =>
      sessionController.reconcileStagedAttachments();
  @override
  void maybeEnsureSubagentRunsLoaded({bool forceRefresh = false}) =>
      sessionController.maybeEnsureSubagentRunsLoaded(
        forceRefresh: forceRefresh,
      );
  @override
  Future<void> activateThread(
    EngineThread thread, {
    bool deferExtras = false,
    EngineBootSnapshot? snapshot,
  }) => sessionController.activateThread(
    thread,
    deferExtras: deferExtras,
    snapshot: snapshot,
  );
  @override
  void handleEngineEvent(BistreEvent event) =>
      sessionController.handleEngineEvent(event);
  @override
  bool isStillOn(String threadId, int generation) =>
      sessionController.isStillOn(threadId, generation);
  @override
  Future<void> refreshRunsAndPower() => sessionController.refreshRunsAndPower();
  @override
  Future<void> selectThread(String threadId) =>
      threadController.selectThread(threadId);
  @override
  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => threadController.createNewFolio(
    title: title,
    assistantId: assistantId,
    projectId: projectId,
  );
  @override
  Future<bool> enqueueSteeringMessage(
    String text, {
    String lane = 'steer',
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    List<EngineResolvedContextItem> contextItems =
        const <EngineResolvedContextItem>[],
  }) => sessionController.enqueueSteeringMessage(
    text,
    lane: lane,
    attachments: attachments,
    contextItems: contextItems,
  );
  void restoreSteeringAttachments(List<EngineNodeAttachment> items) =>
      threadController.restoreSteeringAttachments(items);
  @override
  Future<void> reloadSteering(String tid, {L10nKey? toast}) =>
      sessionController.reloadSteering(tid, toast: toast);
  @override
  Future<void> markThreadViewed(String threadId, {int? historyRev}) =>
      sessionController.markThreadViewed(threadId, historyRev: historyRev);
  @override
  Future<void> restoreUnreadDone() => sessionController.restoreUnreadDone();
  @override
  Future<void> restorePendingApprovals() =>
      sessionController.restorePendingApprovals();
  @override
  Future<void> reconcileLiveRuns() => sessionController.reconcileLiveRuns();
  @override
  Future<void> reconcileAfterReconnect() =>
      sessionController.reconcileAfterReconnect();
  @override
  Future<void> syncAndroidService() => sessionController.syncAndroidService();
  @override
  void attachLocalFile(String path, {String? threadId, String? displayName}) =>
      sessionController.attachLocalFile(
        path,
        threadId: threadId,
        displayName: displayName,
      );
  @override
  void swapLiveTurnFor(String? previousThreadId, String nextThreadId) =>
      sessionController.swapLiveTurnFor(previousThreadId, nextThreadId);
  @override
  void onRunStarted(String threadId, String nodeId) =>
      sessionController.onRunStarted(threadId, nodeId);
  @override
  void onStepCommitted(EngineNode node) =>
      sessionController.onStepCommitted(node);
  @override
  void onTextDelta(String threadId, String delta, String nodeId) =>
      sessionController.onTextDelta(threadId, delta, nodeId);
  @override
  void onThinkingDelta(String threadId, String delta, String nodeId) =>
      sessionController.onThinkingDelta(threadId, delta, nodeId);
  @override
  bool onRunFinished(
    String threadId,
    String nodeId, {
    required bool cancelled,
  }) => sessionController.onRunFinished(threadId, nodeId, cancelled: cancelled);
  @override
  void recordToolActivityFor(ToolActivityEntry entry) =>
      sessionController.recordToolActivityFor(entry);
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
  void openSettings([SettingsTab? tab]) => settingsController.openSettings(tab);
  @override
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
  @override
  void closeSettings() => settingsController.closeSettings();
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
  Future<void> persistCurrentWindowBounds() =>
      settingsController.persistCurrentWindowBounds();
  @override
  Future<void> refreshPrices() => catalogController.refreshPrices();
  @override
  Future<void> refreshCatalogPrices() =>
      catalogController.refreshCatalogPrices();
  @override
  Future<void> recordRecentModel(String providerId, String modelId) =>
      catalogController.recordRecentModel(providerId, modelId);
  @override
  Future<void> clearProviderModelCache(String providerId) =>
      catalogController.clearProviderModelCache(providerId);
  @override
  Future<void> checkForUpdates({
    String? feedUrlOverride,
    bool background = false,
  }) => catalogController.checkForUpdates(
    feedUrlOverride: feedUrlOverride,
    background: background,
  );
  @override
  Future<void> loadPendingUpdate() => catalogController.loadPendingUpdate();
  @override
  Future<void> persistMcpServers({L10nKey? toast}) =>
      catalogController.persistMcpServers(toast: toast);
  @override
  Future<int?> fetchModelsForProvider(
    String providerId, {
    bool showErrorToast = false,
  }) => catalogController.fetchModelsForProvider(
    providerId,
    showErrorToast: showErrorToast,
  );
  @override
  Future<bool> saveProviderApiKey(String providerId, String rawKey) =>
      catalogController.saveProviderApiKey(providerId, rawKey);
  @override
  Future<void> loadAgentWorkspaceConfig() =>
      threadController.loadAgentWorkspaceConfig();
  @override
  Future<int> loadThreadKvExtras(
    String threadId,
    int generation, {
    bool notifyOnComplete = true,
  }) => threadController.loadThreadKvExtras(
    threadId,
    generation,
    notifyOnComplete: notifyOnComplete,
  );
  @override
  Future<void> flushPendingDraft() => threadController.flushPendingDraft();
  @override
  Future<void> shutdownEngine() => sessionController.shutdownEngine();
  @override
  Future<bool> submitPassage(String rawText, {String lane = 'steer'}) =>
      threadController.submitPassage(rawText, lane: lane);
  @override
  Future<void> regenerateFromAssistantNode(
    EngineNode assistantNode, {
    String guidance = '',
    String? providerId,
    String? modelId,
  }) => threadController.regenerateFromAssistantNode(
    assistantNode,
    guidance: guidance,
    providerId: providerId,
    modelId: modelId,
  );
  @override
  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) => threadController.updateSearch(
    query,
    preferredNodeId: preferredNodeId,
    revealMatch: revealMatch,
  );
  @override
  Future<void> revealNode(String threadId, String nodeId) =>
      threadController.revealNode(threadId, nodeId);
  @override
  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  }) => threadController.refreshInlineFindMatches(
    preferredNodeId: preferredNodeId,
    hits: hits,
  );
  @override
  Future<void> setWorkspaceRootPath(String path) =>
      threadController.setWorkspaceRootPath(path);
  @override
  Future<void> setWebSearchEndpoint(String endpoint) =>
      catalogController.setWebSearchEndpoint(endpoint);
  @override
  Future<void> addMcpServer(EngineMcpServerConfig server) =>
      catalogController.addMcpServer(server);
  @override
  Future<bool> setMcpToken(String serverId, String token) =>
      catalogController.setMcpToken(serverId, token);
  @override
  void closeAttachmentPreview() => threadController.closeAttachmentPreview();
  @override
  void closePinnedPanel() => settingsController.closePinnedPanel();
  @override
  void closeTurnDetails() => threadController.closeTurnDetails();
  @override
  Future<int> refreshChatActionState({
    bool notifyOnComplete = true,
    int? generation,
  }) => sessionController.refreshChatActionState(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  @override
  Future<int> refreshBackgroundTasks({
    bool notifyOnComplete = true,
    int? generation,
  }) => sessionController.refreshBackgroundTasks(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  @override
  Future<void> refreshAndroidHostStates() =>
      sessionController.refreshAndroidHostStates();
  @override
  void recordUiLog(String level, String category, String message) =>
      sessionController.recordUiLog(level, category, message);
  @override
  void insertDraftText(String text) => threadController.insertDraftText(text);
  @override
  void focusBranchNode(String targetNodeId) =>
      threadController.focusBranchNode(targetNodeId);
  @override
  void recordToolActivity(ToolActivityEntry entry) =>
      sessionController.recordToolActivity(entry);
  @override
  Future<int> refreshChatFiles({
    bool notifyOnComplete = true,
    int? generation,
  }) => catalogController.refreshChatFiles(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  @override
  Future<void> refreshCheckpoints() => catalogController.refreshCheckpoints();
  @override
  Future<void> refreshLibrary() => catalogController.refreshLibrary();
  @override
  Future<void> loadExtendedKvPrefs() =>
      settingsController.loadExtendedKvPrefs();
  @override
  Future<int> refreshThreadGrounding({
    bool notifyOnComplete = true,
    int? generation,
  }) => threadController.refreshThreadGrounding(
    notifyOnComplete: notifyOnComplete,
    generation: generation,
  );
  List<EngineTodoItemRecord> get activeTodos => threadStore.activeTodos;
  Future<int> refreshTodos({bool notifyOnComplete = true, int? generation}) =>
      threadController.refreshTodos(
        notifyOnComplete: notifyOnComplete,
        generation: generation,
      );
  Future<EngineResolveContextResponse> resolveContextMentions(
    List<EngineContextMentionRequest> mentions,
  ) {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null || mentions.isEmpty) {
      return Future<EngineResolveContextResponse>.value(
        const EngineResolveContextResponse(),
      );
    }
    return gateway.resolveContextMentions(threadId, mentions);
  }

  @override
  Future<void> refreshWorkspaceHooks() =>
      threadController.refreshWorkspaceHooks();
  @override
  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      catalogController.loadProviderAdvanced(providerId);
  @override
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => catalogController.resolveProviderEndpoint(dialect, baseUrl);
  @override
  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  ) => catalogController.saveCachedModels(providerId, models);
  @override
  Future<void> loadAllAssistantTools() =>
      catalogController.loadAllAssistantTools();
  @override
  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event) =>
      sessionController.handleLiveVoiceStateEvent(event);
  @override
  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) =>
      sessionController.handleLiveVoiceTranscriptEvent(event);
  @override
  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) =>
      sessionController.handleLiveVoiceAudioEvent(event);
  @override
  void onToolActivityEvent(BistreEvent event) =>
      sessionController.onToolActivityEvent(event);
  @override
  Future<void> handleHostActionRequested(HostActionRequestedEvent event) =>
      sessionController.handleHostActionRequested(event);
}
