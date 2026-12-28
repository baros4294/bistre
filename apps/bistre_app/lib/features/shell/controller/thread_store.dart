import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../chat/markdown/markdown_folio_view.dart';
import 'stores/thread_transition_coordinator.dart';

export 'stores/thread_transition_coordinator.dart'
    show BranchStateToken, ThreadTransitionCoordinator, ThreadTransitionToken;

/// Standalone store for threads, Rust-projected transcript rows, windowed paging,
/// open tabs, drafts, search, workspace context, grounding, and pins.
class ThreadStore extends ChangeNotifier {
  ThreadStore({required this.defaultThreadTitle})
    : defaultTitles = <String>{
        if (defaultThreadTitle.isNotEmpty) defaultThreadTitle,
      };

  static const Duration searchDebounce = Duration(milliseconds: 150);
  static const int kMaxOpenTabs = 8;

  /// How many messages a chat opens with; longer chats load older pages on request.
  static const int kFeedPage = 60;

  /// Node window requested in the pipelined `boot_snapshot` RPC.
  static const int kInitialNodesPageSize = 24;

  /// Initial sidebar thread page hydrated at boot; older threads paginate on scroll/search.
  static const int kBootThreadsPageSize = 20;

  /// KV metadata key storing archived thread IDs for the sidebar.
  static const String kArchivedThreadsKvKey = 'sidebar.archived_thread_ids';

  /// Incremental page size when paginating older sidebar threads.
  static const int kThreadsPageSize = 40;

  Future<void> overrideSaveChain = Future<void>.value();

  String defaultThreadTitle;
  final Set<String> defaultTitles;

  List<EngineThread> threads = const [];
  Set<String> archivedThreadIds = <String>{};
  int archivedRevision = 0;
  final Map<String, String> threadSnippets = <String, String>{};
  int snippetsRevision = 0;
  int totalThreadCount = 0;
  bool loadingMoreThreads = false;
  bool get hasMoreThreads => threads.length < totalThreadCount;

  bool isThreadArchived(String threadId) =>
      archivedThreadIds.contains(threadId);

  void setThreadSnippet(String threadId, String raw) {
    if (threadId.isEmpty) return;
    final clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.isEmpty) return;
    final clipped = clean.length > 160 ? clean.substring(0, 160) : clean;
    if (threadSnippets[threadId] == clipped) return;
    threadSnippets[threadId] = clipped;
    snippetsRevision++;
  }

  EngineThread? activeThread;
  List<EngineTodoItemRecord> activeTodos = const <EngineTodoItemRecord>[];
  EngineRenderProjection _renderProjection = EngineRenderProjection.empty;
  EngineRenderProjection get renderProjection {
    final proj = _renderProjection;
    if (proj.threadId.isEmpty) return proj;
    return proj.threadId == activeThread?.id
        ? proj
        : EngineRenderProjection.empty;
  }

  set renderProjection(EngineRenderProjection proj) {
    if (proj.threadId.isEmpty && proj.rows.isEmpty) {
      _renderProjection = EngineRenderProjection.empty;
      _visibleNodesCacheFor = null;
      _visibleNodesCache = const <EngineNode>[];
      _loadedSpendFor = null;
      _loadedSpendMicros = 0;
      return;
    }
    if (activeThread?.id != proj.threadId) return;
    _renderProjection = proj;
    _visibleNodesCacheFor = null;
  }

  EngineRenderProjection? _visibleNodesCacheFor;
  List<EngineNode> _visibleNodesCache = const <EngineNode>[];

  String? renderProjectionKey;
  int renderProjectionSeq = 0;
  int activeWindowLimit = kFeedPage;
  String? unfoldedThreadId;
  final Map<String, EngineUnfoldBranchResult> unfoldedBranches =
      <String, EngineUnfoldBranchResult>{};
  final Set<String> unfoldingBranchKeys = <String>{};
  bool loadingEarlierNodes = false;

  bool get hasEarlierNodes => renderProjection.hasEarlier;
  String? get oldestLoadedNodeId =>
      renderProjection.oldestNodeId ??
      renderProjection.rows.firstOrNull?.nodeId;

  void resetUnfoldedBranches([String? threadId]) {
    unfoldedThreadId = threadId;
    unfoldedBranches.clear();
    unfoldingBranchKeys.clear();
    comparingBranchParents.clear();
    compareBaseIndex.clear();
    compareSiblingIndex.clear();
    compareViewMode.clear();
    compareHydrationError.clear();
    compareSiblingsByParent.clear();
    compareDescendantsById.clear();
    lastJumpedPromptNodeId = null;
  }

  final Set<String> comparingBranchParents = <String>{};
  final Map<String, int> compareBaseIndex = <String, int>{};
  final Map<String, int> compareSiblingIndex = <String, int>{};
  final Map<String, String> compareViewMode = <String, String>{};
  final Map<String, String> compareHydrationError = <String, String>{};
  final Map<String, List<EngineNode>> compareSiblingsByParent =
      <String, List<EngineNode>>{};
  final Map<String, int> compareDescendantsById = <String, int>{};
  String? lastJumpedPromptNodeId;

  Map<String, EngineNode> get unfoldedNodesById => <String, EngineNode>{
    for (final res in unfoldedBranches.values)
      for (final n in res.nodes) n.id: n,
  };
  int? partialThreadSpendMicros;

  final Map<String, int> selectedChildIndex = {};
  int branchSelectionVersion = 0;
  int lastProjectedBranchVersion = -1;

  final List<String> openTabIds = [];
  final Set<String> manuallyRenamedThreads = {};

  final ThreadTransitionCoordinator transitions = ThreadTransitionCoordinator();
  int threadExtrasVersion = 0;

  /// Bumped whenever a thread's committed nodes or branch changes (split pane sync).
  final ValueNotifier<({String threadId, int rev})> threadLiveRevision =
      ValueNotifier<({String threadId, int rev})>((threadId: '', rev: 0));
  int _liveRevSeq = 0;

  Future<void> runSerializedOverride(Future<void> Function() op) async {
    final prev = overrideSaveChain;
    final done = Completer<void>();
    overrideSaveChain = done.future;
    await prev;
    if (_disposed) {
      done.complete();
      return;
    }
    try {
      await op();
    } finally {
      if (!done.isCompleted) done.complete();
    }
  }

  void bumpThreadRevision(String threadId) {
    if (_disposed || threadId.isEmpty) return;
    threadLiveRevision.value = (threadId: threadId, rev: ++_liveRevSeq);
  }

  EngineRenderProjection? _loadedSpendFor;
  int _loadedSpendMicros = 0;

  static int _projectionSpendMicros(EngineRenderProjection proj) {
    var total = 0;
    for (final r in proj.rows) {
      if (r.kind != 'tool_activity_group' &&
          r.kind != 'streaming_turn' &&
          r.kind != 'branch_fold_banner') {
        final turnCost = r.turn?.turnUsage?.totalCostMicros;
        if (turnCost != null && turnCost > 0) {
          total += turnCost;
          continue;
        }
        final raw = r.providerMetaJson;
        if (raw != null && raw.isNotEmpty) {
          total += NodeUsageMeta.tryParse(raw)?.costMicros ?? 0;
        }
      }
    }
    return total;
  }

  /// Sums loaded node spend directly from [renderProjection] without materializing
  /// [_visibleNodesCache].
  int computeLoadedNodesSpendMicros() {
    final proj = renderProjection;
    if (proj.rows.isEmpty) return 0;
    if (identical(_loadedSpendFor, proj)) return _loadedSpendMicros;
    _loadedSpendFor = proj;
    return _loadedSpendMicros = _projectionSpendMicros(proj);
  }

  /// Last visible committed node ID without materializing [_visibleNodesCache].
  String? get lastVisibleNodeId {
    final rows = renderProjection.rows;
    for (var i = rows.length - 1; i >= 0; i--) {
      final r = rows[i];
      if (r.kind != 'tool_activity_group' &&
          r.kind != 'streaming_turn' &&
          r.kind != 'branch_fold_banner') {
        return r.nodeId;
      }
    }
    return null;
  }

  /// Drops derived caches that can be rebuilt on demand from [renderProjection].
  void clearTransientCaches() {
    _visibleNodesCacheFor = null;
    _visibleNodesCache = const <EngineNode>[];
    _loadedSpendFor = null;
    _loadedSpendMicros = 0;
  }

  /// Active visible branch projected directly from Rust [renderProjection].
  List<EngineNode> get visibleBranchNodes {
    final proj = renderProjection;
    if (proj.rows.isEmpty) return const <EngineNode>[];
    if (identical(_visibleNodesCacheFor, proj)) return _visibleNodesCache;
    final tid = proj.threadId.isNotEmpty
        ? proj.threadId
        : (activeThread?.id ?? '');
    final out = <EngineNode>[
      for (final r in proj.rows)
        if (r.kind != 'tool_activity_group' &&
            r.kind != 'streaming_turn' &&
            r.kind != 'branch_fold_banner')
          r.toEngineNode(tid),
    ];
    _visibleNodesCacheFor = proj;
    return _visibleNodesCache = List<EngineNode>.unmodifiable(out);
  }

  EngineRenderBranchPager? branchPagerForParent(String parentKey) {
    for (final row in renderProjection.rows) {
      final pager = row.branchPager;
      if (pager != null && pager.parentKey == parentKey) return pager;
    }
    return null;
  }

  EngineRenderBranchPager? branchPagerForNode(String nodeId) {
    for (final row in renderProjection.rows) {
      if (row.matchesNodeId(nodeId)) return row.branchPager;
    }
    return null;
  }

  EngineNode? nodeById(String nodeId) {
    final proj = renderProjection;
    final tid = proj.threadId.isNotEmpty
        ? proj.threadId
        : (activeThread?.id ?? '');
    for (final row in proj.rows) {
      if (row.matchesNodeId(nodeId)) return row.toEngineNode(tid);
    }
    return unfoldedNodesById[nodeId];
  }

  bool hasNodeId(String nodeId) =>
      renderProjection.rows.any((r) => r.matchesNodeId(nodeId)) ||
      unfoldedNodesById.containsKey(nodeId);

  void syncActiveThreadFromList() {
    final activeId = activeThread?.id;
    if (activeId == null) return;
    final refreshed = findThread(activeId);
    if (refreshed != null) activeThread = refreshed;
  }

  void replaceActiveIfMatch(EngineThread updated) {
    if (activeThread?.id == updated.id) activeThread = updated;
  }

  void ensureOpenTab(String threadId) {
    if (openTabIds.contains(threadId)) return;
    openTabIds.add(threadId);
    if (openTabIds.length > kMaxOpenTabs) openTabIds.removeAt(0);
  }

  /// Canonical sidebar ordering matching SQLite `ORDER BY is_pinned DESC, updated_at_ms DESC`.
  static int compareThreads(EngineThread a, EngineThread b) =>
      a.isPinned != b.isPinned
      ? (a.isPinned ? -1 : 1)
      : b.updatedAtMs.compareTo(a.updatedAtMs);

  /// Looks up a loaded thread by [threadId], or returns `null`.
  EngineThread? findThread(String threadId) =>
      threads.where((t) => t.id == threadId).firstOrNull;

  /// Inserts or replaces [updated] in [threads] and [activeThread].
  void upsertThread(EngineThread updated, {bool reorder = false}) {
    if (activeThread?.id == updated.id) activeThread = updated;
    final idx = threads.indexWhere((t) => t.id == updated.id);
    final next = idx >= 0
        ? (List<EngineThread>.of(threads)..[idx] = updated)
        : <EngineThread>[...threads, updated];
    if (reorder) next.sort(compareThreads);
    threads = next.toList(growable: false);
    if (idx < 0 && totalThreadCount < threads.length) {
      totalThreadCount = threads.length;
    }
  }

  void commitSnapshot(
    EngineThread thread,
    EngineBootSnapshot snap, {
    EngineRenderProjection? renderProjection,
    String? renderProjectionKey,
  }) {
    final effectiveProjection =
        renderProjection ??
        snap.activeRenderProjection ??
        _projectionFromBootNodes(
          thread.id,
          snap.activeNodes,
          hasEarlier: snap.activeHasEarlierNodes,
        );
    commitActiveThread(
      thread: thread,
      partialSpendMicros: _snapshotSpendMicros(
        snap.activeThreadSpendMicros,
        snap.activeNodes,
        effectiveProjection,
      ),
      pinnedContextNodeId: snap.activeContextStartPin,
      checkpoints: snap.activeCheckpoints,
      draft: snap.activeDraft,
      renderProjection: effectiveProjection,
      renderProjectionKey: renderProjectionKey,
    );
    _applyThreadExtras(
      pinnedNodeIds: snap.activePinnedNodeIds,
      pinnedNodes: snap.activePinnedNodes,
      replyPrefill: snap.activeReplyPrefill,
      spendLimitMicros: snap.activeSpendLimitMicros,
      todos: snap.activeTodos,
      grounding: const <EngineGroundingSource>[],
    );
  }

  static EngineRenderProjection? _projectionFromBootNodes(
    String threadId,
    List<EngineNode> bootNodes, {
    required bool hasEarlier,
  }) {
    if (bootNodes.isEmpty) return null;
    final rows = [
      for (var i = 0; i < bootNodes.length; i++)
        _optimisticRowForNode(bootNodes[i], i),
    ];
    return EngineRenderProjection(
      threadId: threadId,
      rows: rows,
      visibleNodeCount: rows.length,
      navTurnCount: rows.length,
      hasEarlier: hasEarlier,
      oldestNodeId: bootNodes.first.id,
    );
  }

  static EngineRenderRow _optimisticRowForNode(EngineNode node, int index) =>
      EngineRenderRow(
        key: 'node:${node.id}',
        kind: node.role == 'user' ? 'user_message' : 'assistant_turn',
        nodeId: node.id,
        parentId: node.parentId,
        nodeIndex: index,
        coveredNodeIds: <String>[node.id],
        role: node.role,
        createdAtMs: node.createdAtMs,
        body: node.content,
        contextChips: node.contextChips,
        attachments: node.attachments,
        providerMetaJson: node.providerMetaJson,
      );

  /// Appends a single optimistic row for a freshly submitted node until Rust's
  /// next `get_thread_render_projection` response arrives.
  void appendOptimisticNode(EngineNode node) {
    final tid = activeThread?.id;
    if (tid == null || tid != node.threadId || hasNodeId(node.id)) return;
    final cur = renderProjection;
    final nextRows = <EngineRenderRow>[
      ...cur.rows,
      _optimisticRowForNode(node, cur.rows.length),
    ];
    renderProjection = EngineRenderProjection(
      schemaVersion: cur.schemaVersion,
      threadId: tid,
      rows: nextRows,
      visibleNodeCount: cur.visibleNodeCount + 1,
      navTurnCount: cur.navTurnCount + 1,
      committedToolCallIds: cur.committedToolCallIds,
      trailingLiveSteps: cur.trailingLiveSteps,
      trailingDurationMs: cur.trailingDurationMs,
      trailingHasSignature: cur.trailingHasSignature,
      hasEarlier: cur.hasEarlier,
      oldestNodeId: cur.oldestNodeId ?? node.id,
    );
    renderProjectionKey = null;
    setThreadSnippet(tid, node.content);
  }

  static int? _snapshotSpendMicros(
    int? explicitSpend,
    List<EngineNode> nodes,
    EngineRenderProjection? projection,
  ) {
    if (explicitSpend != null) return explicitSpend;
    if (nodes.isNotEmpty) {
      var total = 0;
      for (final n in nodes) {
        total += n.usageMeta?.costMicros ?? 0;
      }
      return total > 0 ? total : null;
    }
    if (projection == null || projection.rows.isEmpty) return null;
    final total = _projectionSpendMicros(projection);
    return total > 0 ? total : null;
  }

  /// Atomically commits a single-transaction [EngineThreadSnapshot] on switch or post-run refresh.
  void commitThreadSnapshot(
    EngineThread thread,
    EngineThreadSnapshot snap, {
    bool preserveBranchSelection = false,
    bool applyRenderProjection = true,
  }) {
    final spend = _snapshotSpendMicros(
      snap.threadSpendMicros,
      snap.nodes,
      snap.renderProjection,
    );
    if (preserveBranchSelection) {
      activeThread = thread;
      if (applyRenderProjection &&
          snap.renderProjection.threadId == thread.id) {
        renderProjection = snap.renderProjection;
      }
      partialThreadSpendMicros = spend;
      pinnedContextNodeId = snap.contextStartPin;
      checkpoints = snap.checkpoints;
    } else {
      commitActiveThread(
        thread: thread,
        partialSpendMicros: spend,
        pinnedContextNodeId: snap.contextStartPin,
        checkpoints: snap.checkpoints,
        draft: snap.draft,
        renderProjection: applyRenderProjection ? snap.renderProjection : null,
      );
    }
    _applyThreadExtras(
      pinnedNodeIds: snap.pinnedNodeIds,
      pinnedNodes: snap.pinnedNodes,
      replyPrefill: snap.replyPrefill,
      spendLimitMicros: snap.spendLimitMicros,
      todos: snap.todos,
      grounding: snap.grounding,
      threadSummary: snap.threadSummary,
      treeOutline: snap.treeOutline,
      preserveOptionalPanels: preserveBranchSelection,
    );
  }

  void _applyThreadExtras({
    required List<String> pinnedNodeIds,
    required List<EngineNode> pinnedNodes,
    required String? replyPrefill,
    required int? spendLimitMicros,
    required List<EngineTodoItemRecord> todos,
    required List<EngineGroundingSource> grounding,
    EngineThreadSummary? threadSummary,
    List<EngineTreeOutlineNode>? treeOutline,
    bool preserveOptionalPanels = false,
  }) {
    this.pinnedNodeIds = pinnedNodeIds.toSet();
    pinnedNodesCache = pinnedNodes;
    this.replyPrefill = replyPrefill ?? '';
    activeChatSpendLimitMicros = spendLimitMicros;
    activeTodos = List<EngineTodoItemRecord>.unmodifiable(todos);
    threadGrounding = grounding;
    final byNode = <String, List<EngineGroundingSource>>{};
    for (final s in grounding) {
      (byNode[s.nodeId] ??= <EngineGroundingSource>[]).add(s);
    }
    groundingByNode = byNode;
    if (threadSummary != null || !preserveOptionalPanels) {
      activeThreadSummary = threadSummary;
    }
    if (treeOutline != null || !preserveOptionalPanels) {
      this.treeOutline = treeOutline ?? const <EngineTreeOutlineNode>[];
    }
  }

  /// Atomically commits active-thread projection, draft, pins, and checkpoints.
  void commitActiveThread({
    required EngineThread thread,
    required int? partialSpendMicros,
    required String? pinnedContextNodeId,
    required List<EngineCheckpoint> checkpoints,
    required String? draft,
    EngineRenderProjection? renderProjection,
    String? renderProjectionKey,
  }) {
    final switchedThread = activeThread?.id != thread.id;
    if (switchedThread) {
      MarkdownFolioView.clearParseCache();
      activeWindowLimit = kFeedPage;
    }
    ensureOpenTab(thread.id);
    activeThread = thread;
    renderProjectionSeq++;
    this.renderProjectionKey = renderProjectionKey;
    this.renderProjection =
        renderProjection != null && renderProjection.threadId == thread.id
        ? renderProjection
        : EngineRenderProjection.empty;
    if (this.renderProjection.rows.isNotEmpty) {
      for (var i = this.renderProjection.rows.length - 1; i >= 0; i--) {
        final body = this.renderProjection.rows[i].body.trim();
        if (body.isNotEmpty) {
          setThreadSnippet(thread.id, body);
          break;
        }
      }
    } else if (draft != null && draft.trim().isNotEmpty) {
      setThreadSnippet(thread.id, draft);
    }
    selectedChildIndex.clear();
    branchSelectionVersion++;
    lastProjectedBranchVersion = branchSelectionVersion;
    transitions.invalidateBranch();
    quotedExcerpt = null;
    partialThreadSpendMicros = partialSpendMicros;
    this.pinnedContextNodeId = pinnedContextNodeId;
    pinnedNodesCache = const <EngineNode>[];
    activeThreadSummary = null;
    treeOutline = const <EngineTreeOutlineNode>[];
    this.checkpoints = checkpoints;
    inspectedRequest = null;
    inspectedRequestError = null;
    restoredDraft = draft ?? '';
    draftEpoch++;
    if (!_disposed) draftSavedState.value = restoredDraft.isNotEmpty;
  }

  String restoredDraft = '';
  int draftEpoch = 0;
  ({int epoch, String text})? draftInsert;
  Timer? draftDebounce;
  ({String threadId, String text})? pendingDraft;
  final ValueNotifier<bool> draftSavedState = ValueNotifier<bool>(false);

  final ValueNotifier<EngineContextBreakdown> contextBreakdown =
      ValueNotifier<EngineContextBreakdown>(EngineContextBreakdown.empty);
  String? contextUsageKey;
  int contextUsageSeq = 0;

  final ValueNotifier<String?> revealRequest = ValueNotifier<String?>(null);
  final SearchNotifier search = SearchNotifier();
  int searchSeq = 0;

  String? quotedExcerpt, pinnedContextNodeId;
  String replyPrefill = '';
  Set<String> pinnedNodeIds = <String>{};
  List<EngineNode> pinnedNodesCache = const [];
  EngineThreadSummary? activeThreadSummary;
  List<EngineTreeOutlineNode> treeOutline = const [];
  int? activeChatSpendLimitMicros;
  Map<String, String> toolPermissions = <String, String>{};
  Map<String, List<String>> shellPrefixAllowlist = <String, List<String>>{};
  List<EngineCheckpoint> checkpoints = const <EngineCheckpoint>[];
  List<EngineGroundingSource> threadGrounding = const <EngineGroundingSource>[];
  Map<String, List<EngineGroundingSource>> groundingByNode =
      const <String, List<EngineGroundingSource>>{};

  String workspaceRootPath = '';
  List<(String, bool)> workspaceEntries = const <(String, bool)>[];
  String? workspaceEntriesRoot;
  Future<void>? workspaceEntriesLoading;
  int workspaceEntryLoads = 0;
  EngineWorkspaceHooksStatus? workspaceHooks;
  List<String> workspaceFolders = const <String>[];
  String activeGitBranch = '', branchRoot = '';

  EngineInspectedRequest? inspectedRequest;
  String? inspectedRequestError;

  bool _disposed = false;

  void notify() {
    if (!_disposed) notifyListeners();
  }

  List<EngineNode> get pinnedNodes {
    if (pinnedNodeIds.isEmpty) return const [];
    final seen = <String>{};
    return [
      for (final n in pinnedNodesCache)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
      for (final n in visibleBranchNodes)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
    ];
  }

  /// Fetches lightweight thread summary counters for [tid] when still active.
  Future<bool> loadThreadSummary(
    EngineThreadGateway gateway,
    String tid,
    bool Function() isCurrent,
  ) async {
    final summary = await gateway.listThreadSummary(tid);
    if (!isCurrent()) return false;
    activeThreadSummary = summary;
    return true;
  }

  /// Fetches lightweight session tree outline nodes for [tid] when still active.
  Future<bool> loadTreeOutline(
    EngineThreadGateway gateway,
    String tid,
    bool Function() isCurrent,
  ) async {
    final outline = await gateway.listTreeOutline(tid);
    if (!isCurrent()) return false;
    treeOutline = outline;
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    draftDebounce?.cancel();
    threadLiveRevision.dispose();
    revealRequest.dispose();
    search.dispose();
    contextBreakdown.dispose();
    draftSavedState.dispose();
    super.dispose();
  }
}
