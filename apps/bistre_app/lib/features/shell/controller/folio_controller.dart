import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../chat/composer/media_options_control.dart';
import 'agent_run_controller.dart';
import 'assistant_catalog_controller.dart';
import 'attachment_controller.dart';
import 'composer_draft_controller.dart';
import 'engine_event_controller.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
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
import 'session_store.dart';
import 'settings_controller.dart';
import 'stores/render_projection_sync.dart';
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
export 'catalog_store.dart';
export 'composer_draft_controller.dart';
export 'engine_event_controller.dart';
export 'folio_controller_models.dart';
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
/// - [threadBranchController] ([ThreadBranchController]): DAG branch navigation, unfolding, reveal, compaction, pins, grounding, todos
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

  ThreadController? _threadController;
  ComposerDraftController? _composerDraftController;
  MessageMutationController? _messageMutationController;
  ThreadBranchController? _threadBranchController;
  ThreadWorkspaceController? _threadWorkspaceController;
  ThreadSearchController? _threadSearchController;
  ThreadTransferController? _threadTransferController;
  ProviderCatalogController? _providerCatalogController;
  ModelCatalogController? _modelCatalogController;
  AssistantCatalogController? _assistantCatalogController;
  LibraryController? _libraryController;
  McpController? _mcpController;
  MemoryCronController? _memoryCronController;
  OtaStorageController? _otaStorageController;
  SettingsController? _settingsController;
  SessionLifecycleController? _lifecycleController;
  HostHandoffController? _hostHandoffController;
  EngineEventController? _engineEventController;
  ThreadActivationController? _threadActivationController;
  AgentRunController? _agentRunController;
  ToolApprovalController? _toolApprovalController;
  SessionOpsController? _sessionOpsController;
  AttachmentController? _attachmentController;
  VoiceController? _voiceController;

  ThreadController get threadController =>
      _threadController ??= ThreadController(this);
  ComposerDraftController get composerDraftController =>
      _composerDraftController ??= ComposerDraftController(this);
  MessageMutationController get messageMutationController =>
      _messageMutationController ??= MessageMutationController(this);
  ThreadBranchController get threadBranchController =>
      _threadBranchController ??= ThreadBranchController(this);
  ThreadWorkspaceController get threadWorkspaceController =>
      _threadWorkspaceController ??= ThreadWorkspaceController(this);
  ThreadSearchController get threadSearchController =>
      _threadSearchController ??= ThreadSearchController(this);
  ThreadTransferController get threadTransferController =>
      _threadTransferController ??= ThreadTransferController(this);
  ProviderCatalogController get providerCatalogController =>
      _providerCatalogController ??= ProviderCatalogController(this);
  ModelCatalogController get modelCatalogController =>
      _modelCatalogController ??= ModelCatalogController(this);
  AssistantCatalogController get assistantCatalogController =>
      _assistantCatalogController ??= AssistantCatalogController(this);
  LibraryController get libraryController =>
      _libraryController ??= LibraryController(this);
  McpController get mcpController => _mcpController ??= McpController(this);
  MemoryCronController get memoryCronController =>
      _memoryCronController ??= MemoryCronController(this);
  OtaStorageController get otaStorageController =>
      _otaStorageController ??= OtaStorageController(this);
  SettingsController get settingsController =>
      _settingsController ??= SettingsController(this);
  SessionLifecycleController get lifecycleController =>
      _lifecycleController ??= SessionLifecycleController(this);
  HostHandoffController get hostHandoffController =>
      _hostHandoffController ??= HostHandoffController(this);
  EngineEventController get engineEventController =>
      _engineEventController ??= EngineEventController(this);
  ThreadActivationController get threadActivationController =>
      _threadActivationController ??= ThreadActivationController(this);
  AgentRunController get agentRunController =>
      _agentRunController ??= AgentRunController(this);
  ToolApprovalController get toolApprovalController =>
      _toolApprovalController ??= ToolApprovalController(this);
  SessionOpsController get sessionOpsController =>
      _sessionOpsController ??= SessionOpsController(this);
  AttachmentController get attachmentController =>
      _attachmentController ??= AttachmentController(this);
  VoiceController get voiceController =>
      _voiceController ??= VoiceController(this);

  @visibleForTesting
  Set<String> get instantiatedControllers => <String>{
    if (_threadController != null) 'threadController',
    if (_composerDraftController != null) 'composerDraftController',
    if (_messageMutationController != null) 'messageMutationController',
    if (_threadBranchController != null) 'threadBranchController',
    if (_threadWorkspaceController != null) 'threadWorkspaceController',
    if (_threadSearchController != null) 'threadSearchController',
    if (_threadTransferController != null) 'threadTransferController',
    if (_providerCatalogController != null) 'providerCatalogController',
    if (_modelCatalogController != null) 'modelCatalogController',
    if (_assistantCatalogController != null) 'assistantCatalogController',
    if (_libraryController != null) 'libraryController',
    if (_mcpController != null) 'mcpController',
    if (_memoryCronController != null) 'memoryCronController',
    if (_otaStorageController != null) 'otaStorageController',
    if (_settingsController != null) 'settingsController',
    if (_lifecycleController != null) 'lifecycleController',
    if (_hostHandoffController != null) 'hostHandoffController',
    if (_engineEventController != null) 'engineEventController',
    if (_threadActivationController != null) 'threadActivationController',
    if (_agentRunController != null) 'agentRunController',
    if (_toolApprovalController != null) 'toolApprovalController',
    if (_sessionOpsController != null) 'sessionOpsController',
    if (_attachmentController != null) 'attachmentController',
    if (_voiceController != null) 'voiceController',
  };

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
  bool get showUpdateBanner =>
      ((catalog.updateCheck?.updateAvailable ?? false) ||
          catalog.stagingUpdate ||
          catalog.installingUpdate ||
          catalog.pendingUpdateVersion != null) &&
      !catalog.updateBannerDismissed;
  int get readyProviderCount {
    ensureShellStateSynced();
    return shellState.current.readyProviderCount;
  }

  bool get hasConfiguredProvider {
    ensureShellStateSynced();
    return shellState.current.hasConfiguredProvider;
  }

  @override
  bool isThreadStreaming(String threadId) =>
      session.isThreadActiveOrPending(threadId, now());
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
  bool get hasMoreThreads => threadStore.hasMoreThreads;
  bool get loadingMoreThreads => threadStore.loadingMoreThreads;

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

  // --- Crash report, memory mode, diagnostics, branches, and context limits ---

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

  (int, String, List<EngineThread>)? _filteredThreadsMemo, _pinnedThreadsMemo;
  (int, String, List<EngineNode>)? _filteredPinnedNodesMemo;

  static List<T> _selectById<T>(
    List<T> items,
    List<String> ids,
    String Function(T) idOf,
  ) {
    if (ids.isEmpty) return const [];
    final byId = <String, T>{for (final item in items) idOf(item): item};
    return <T>[
      for (final id in ids)
        if (byId[id] case final item?) item,
    ];
  }

  List<EngineThread> get filteredThreads {
    ensureShellStateSynced();
    final ids = shellState.current.sidebar.filteredThreadIds;
    if (ids.length == threadStore.threads.length) return threadStore.threads;
    final srcId = identityHashCode(threadStore.threads), key = ids.join('\n');
    if (_filteredThreadsMemo case (final s, final k, final list)
        when s == srcId && k == key) {
      return list;
    }
    final list = _selectById(threadStore.threads, ids, (t) => t.id);
    _filteredThreadsMemo = (srcId, key, list);
    return list;
  }

  List<EngineThread> get pinnedThreads {
    ensureShellStateSynced();
    final ids = shellState.current.sidebar.pinnedThreadIds;
    final srcId = identityHashCode(threadStore.threads), key = ids.join('\n');
    if (_pinnedThreadsMemo case (final s, final k, final list)
        when s == srcId && k == key) {
      return list;
    }
    final list = _selectById(threadStore.threads, ids, (t) => t.id);
    _pinnedThreadsMemo = (srcId, key, list);
    return list;
  }

  List<EngineNode> get filteredPinnedNodes {
    ensureShellStateSynced();
    final ids = shellState.current.sidebar.filteredPinnedNodeIds;
    final srcId = identityHashCode(threadStore.pinnedNodes);
    final key = ids.join('\n');
    if (_filteredPinnedNodesMemo case (final s, final k, final list)
        when s == srcId && k == key) {
      return list;
    }
    final list = _selectById(threadStore.pinnedNodes, ids, (n) => n.id);
    _filteredPinnedNodesMemo = (srcId, key, list);
    return list;
  }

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
    unawaited(threadBranchController.refreshTodos());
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
    fetch('model_info', gateway.lookupModelCatalogInfo(pid, model), (v) {
      catalog.modelInfo = v;
      shellState.setModelCapabilities(
        providerId: pid,
        modelId: model,
        contextLimit: catalog.contextLimit,
        supportsVision: v?.readsImages ?? false,
        supportsTools: v?.writesText ?? true,
        supportsThinking: v?.reasoning ?? false,
      );
    });
    fetch('context_limit', gateway.modelContextTokens(pid, model), (v) {
      catalog.contextLimit = v;
      final info = catalog.modelInfo;
      shellState.setModelCapabilities(
        providerId: pid,
        modelId: model,
        contextLimit: v,
        supportsVision: info?.readsImages ?? false,
        supportsTools: info?.writesText ?? true,
        supportsThinking: info?.reasoning ?? false,
      );
    });
  }

  Future<bool> refreshAgentRuns() => runNonFatal('list_agent_runs', () async {
    final snapshotSeq = session.nextRunSnapshotSeq();
    final (active, recent) = await (
      gateway.listAgentRuns(onlyActive: true),
      gateway.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
    ).wait;
    if (session.disposed) return false;
    final activeChanged = agentRunController.applyRunsSnapshot(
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

  void syncChatFolder() {
    if (workspaceRootPath.trim() != threadStore.branchRoot) {
      unawaited(threadWorkspaceController.refreshGitBranch());
    }
  }

  // --- Windowed History Paging ---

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

  Future<int> refreshThreadSummary({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'thread_summary',
        (tid, alive) => threadStore.loadThreadSummary(gateway, tid, alive),
        notifyOnComplete: notifyOnComplete,
        mask: StoreMask.panel,
      );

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

  Future<void> resetActiveThreadOverrides() =>
      threadController.updateActiveThreadOverrides(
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

  // --- Direct Store/ShellState Getters & Base Contract Implementations ---

  BootState get bootState => session.bootState;

  @override
  EngineProvider? get activeProvider {
    ensureShellStateSynced();
    final pid = shellState.current.activeProviderId;
    if (pid == null) return null;
    return catalog.providers.where((p) => p.id == pid).firstOrNull;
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
  @override
  String? get lastDiagnosticDetail =>
      session.diagnosticFor(threadStore.activeThread?.id)?.detail;
  @override
  List<ComposerAttachment> get attachments =>
      media.attachmentsFor(threadStore.activeThread?.id);
  ({EngineProvider provider, String modelId})? get readAloudModel =>
      modelCatalogController.readAloudModel;
  String get sideQuestion => session.chatState.sideQuestion;
  String? get sideAnswer => session.chatState.sideAnswer;

  @override
  void reconcileStagedAttachments() =>
      attachmentController.reconcileStagedAttachments();
  @override
  bool isStillOn(String threadId, int generation) =>
      threadActivationController.isStillOn(threadId, generation);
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
  @override
  Future<void> flushPendingDraft() =>
      composerDraftController.flushPendingDraft();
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
  @override
  void recordUiLog(String level, String category, String message) =>
      sessionOpsController.recordUiLog(level, category, message);
  void insertDraftText(String text) =>
      composerDraftController.insertDraftText(text);
  void focusBranchNode(String targetNodeId) =>
      threadBranchController.focusBranchNode(targetNodeId);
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
  List<EngineTodoItemRecord> get activeTodos => threadStore.activeTodos;
  Future<int> refreshTodos({bool notifyOnComplete = true, int? generation}) =>
      threadBranchController.refreshTodos(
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

  Future<void> refreshWorkspaceHooks() =>
      threadWorkspaceController.refreshWorkspaceHooks();
  Future<ProviderAdvancedConfig> loadProviderAdvanced(String providerId) =>
      providerCatalogController.loadProviderAdvanced(providerId);
  EngineResolvedEndpoint resolveProviderEndpoint(
    String dialect,
    String baseUrl,
  ) => providerCatalogController.resolveProviderEndpoint(dialect, baseUrl);
  @override
  Future<void> saveCachedModels(
    String providerId,
    List<EngineProviderModel> models,
  ) => modelCatalogController.saveCachedModels(providerId, models);
}
