import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import 'stores/thread_transition_coordinator.dart';

export 'stores/thread_transition_coordinator.dart'
    show BranchStateToken, ThreadTransitionCoordinator, ThreadTransitionToken;

/// Standalone store for threads, DAG nodes, branch selection cache, windowed paging,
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
  static const int kInitialNodesPageSize = 80;

  Future<void> overrideSaveChain = Future<void>.value();

  String defaultThreadTitle;
  final Set<String> defaultTitles;

  List<EngineThread> threads = const [];
  ({List<EngineThread> src, int len, String q, List<EngineThread> list})?
  _filteredCache;
  ({List<EngineThread> src, int len, List<EngineThread> list})? _pinnedCache;

  List<EngineThread> filteredThreadsFor(String rawQuery) {
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty) return threads;
    final c = _filteredCache;
    if (c != null &&
        identical(c.src, threads) &&
        c.len == threads.length &&
        c.q == q) {
      return c.list;
    }
    final list = <EngineThread>[
      for (final t in threads)
        if (t.title.toLowerCase().contains(q) ||
            t.topic.toLowerCase().contains(q))
          t,
    ];
    _filteredCache = (src: threads, len: threads.length, q: q, list: list);
    return list;
  }

  List<EngineThread> pinnedThreadsFor(String rawQuery) {
    final src = filteredThreadsFor(rawQuery);
    final c = _pinnedCache;
    if (c != null && identical(c.src, src) && c.len == src.length) {
      return c.list;
    }
    final list = <EngineThread>[
      for (final t in src)
        if (t.isPinned) t,
    ];
    _pinnedCache = (src: src, len: src.length, list: list);
    return list;
  }

  EngineThread? activeThread;
  List<EngineNode> nodes = const <EngineNode>[];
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
      return;
    }
    if (activeThread?.id != proj.threadId) return;
    _renderProjection = proj;
  }

  String? renderProjectionKey;
  int renderProjectionSeq = 0;
  String? unfoldedThreadId;
  final Map<String, EngineUnfoldBranchResult> unfoldedBranches =
      <String, EngineUnfoldBranchResult>{};
  final Set<String> unfoldingBranchKeys = <String>{};
  bool hasEarlierNodes = false, loadingEarlierNodes = false;

  void resetUnfoldedBranches([String? threadId]) {
    unfoldedThreadId = threadId;
    unfoldedBranches.clear();
    unfoldingBranchKeys.clear();
    comparingBranchParents.clear();
    compareSiblingIndex.clear();
    lastJumpedPromptNodeId = null;
  }

  final Set<String> comparingBranchParents = <String>{};
  final Map<String, int> compareSiblingIndex = <String, int>{};
  String? lastJumpedPromptNodeId;

  Map<String, EngineNode> get unfoldedNodesById => <String, EngineNode>{
    for (final res in unfoldedBranches.values)
      for (final n in res.nodes) n.id: n,
  };
  int? partialThreadSpendMicros;

  final Map<String, int> selectedChildIndex = {};
  int branchSelectionVersion = 0;
  List<EngineNode>? visibleBranchForNodes;
  int visibleBranchForVersion = -1;
  List<EngineNode> visibleBranchCache = const [];
  List<EngineNode>? branchIndexFor;
  Map<String, List<EngineNode>> branchIndex =
      const <String, List<EngineNode>>{};
  int branchIndexBuilds = 0;
  Set<String> loadedIds = const <String>{};
  String? newestBranchTopId;

  final List<String> openTabIds = [];
  final Set<String> manuallyRenamedThreads = {};

  final ThreadTransitionCoordinator transitions = ThreadTransitionCoordinator();
  int threadExtrasVersion = 0;

  /// Bumped whenever a thread's committed nodes or branch changes ( split pane sync).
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

  /// Active visible branch from root to leaf based on [selectedChildIndex].
  List<EngineNode> get visibleBranchNodes {
    if (nodes.isEmpty) return const [];
    if (identical(visibleBranchForNodes, nodes) &&
        visibleBranchForVersion == branchSelectionVersion) {
      return visibleBranchCache;
    }
    final byParent = childrenByParent;
    final result = <EngineNode>[];
    String? currentParent;
    final visited = <String>{};
    while (true) {
      final parentKey = currentParent ?? '__root__';
      final siblings = byParent[parentKey];
      if (siblings == null || siblings.isEmpty) break;
      final selected =
          (selectedChildIndex[parentKey] ?? defaultChildIndex(parentKey)).clamp(
            0,
            siblings.length - 1,
          );
      final chosen = siblings[selected];
      if (!visited.add(chosen.id)) break;
      result.add(chosen);
      currentParent = chosen.id;
    }
    visibleBranchForNodes = nodes;
    visibleBranchForVersion = branchSelectionVersion;
    return visibleBranchCache = List<EngineNode>.unmodifiable(result);
  }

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
  }

  void commitSnapshot(
    EngineThread thread,
    EngineBootSnapshot snap, {
    EngineRenderProjection? renderProjection,
    String? renderProjectionKey,
  }) {
    commitActiveThread(
      thread: thread,
      nodes: snap.activeNodes,
      hasEarlierNodes: snap.activeHasEarlierNodes,
      partialSpendMicros: snap.activeThreadSpendMicros,
      pinnedContextNodeId: snap.activeContextStartPin,
      checkpoints: snap.activeCheckpoints,
      draft: snap.activeDraft,
      renderProjection: renderProjection ?? snap.activeRenderProjection,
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

  /// Atomically commits a single-transaction [EngineThreadSnapshot] on switch or post-run refresh.
  void commitThreadSnapshot(
    EngineThread thread,
    EngineThreadSnapshot snap, {
    bool preserveBranchSelection = false,
  }) {
    if (preserveBranchSelection) {
      activeThread = thread;
      nodes = visibleNodesFor(thread.id, snap.nodes);
      hasEarlierNodes = snap.hasEarlierNodes;
      partialThreadSpendMicros = snap.threadSpendMicros;
      pinnedContextNodeId = snap.contextStartPin;
      checkpoints = snap.checkpoints;
    } else {
      commitActiveThread(
        thread: thread,
        nodes: snap.nodes,
        hasEarlierNodes: snap.hasEarlierNodes,
        partialSpendMicros: snap.threadSpendMicros,
        pinnedContextNodeId: snap.contextStartPin,
        checkpoints: snap.checkpoints,
        draft: snap.draft,
        renderProjection: snap.renderProjection,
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

  /// Atomically commits active-thread nodes, projection, draft, pins, and checkpoints.
  void commitActiveThread({
    required EngineThread thread,
    required List<EngineNode> nodes,
    required bool hasEarlierNodes,
    required int? partialSpendMicros,
    required String? pinnedContextNodeId,
    required List<EngineCheckpoint> checkpoints,
    required String? draft,
    EngineRenderProjection? renderProjection,
    String? renderProjectionKey,
  }) {
    ensureOpenTab(thread.id);
    activeThread = thread;
    renderProjectionSeq++;
    this.renderProjectionKey = renderProjectionKey;
    _renderProjection =
        renderProjection != null && renderProjection.threadId == thread.id
        ? renderProjection
        : EngineRenderProjection.empty;
    selectedChildIndex.clear();
    branchSelectionVersion++;
    transitions.invalidateBranch();
    quotedExcerpt = null;
    this.nodes = visibleNodesFor(thread.id, nodes);
    this.hasEarlierNodes = hasEarlierNodes;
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

  /// Rebuilds the cached parent->children index whenever [nodes] changes identity.
  Map<String, List<EngineNode>> get childrenByParent {
    if (!identical(branchIndexFor, nodes)) {
      loadedIds = <String>{for (final n in nodes) n.id};
      branchIndex = groupNodesByParent(nodes, loadedIds);
      newestBranchTopId = topLoadedAncestor(nodes, nodes.lastOrNull);
      branchIndexFor = nodes;
      branchIndexBuilds++;
    }
    return branchIndex;
  }

  /// A message whose parent is not loaded (an earlier page) groups with the roots.
  String parentKeyOf(EngineNode node) {
    childrenByParent;
    final parent = node.parentId;
    return parent != null && loadedIds.contains(parent) ? parent : '__root__';
  }

  int defaultChildIndex(String parentKey) {
    final siblings = childrenByParent[parentKey] ?? const [];
    if (parentKey != '__root__' || !hasEarlierNodes) return siblings.length - 1;
    childrenByParent;
    final at = siblings.indexWhere((n) => n.id == newestBranchTopId);
    return at < 0 ? siblings.length - 1 : at;
  }

  List<EngineNode> visibleNodesFor(
    String threadId,
    List<EngineNode> allNodes,
  ) => allNodes;

  static Map<String, List<EngineNode>> groupNodesByParent(
    List<EngineNode> allNodes,
    Set<String> loaded,
  ) {
    final map = <String, List<EngineNode>>{};
    for (final node in allNodes) {
      final parent = node.parentId;
      final key = parent != null && loaded.contains(parent)
          ? parent
          : '__root__';
      map.putIfAbsent(key, () => <EngineNode>[]).add(node);
    }
    return map;
  }

  static String? topLoadedAncestor(
    List<EngineNode> allNodes,
    EngineNode? node,
  ) {
    if (node == null) return null;
    final byId = <String, EngineNode>{for (final n in allNodes) n.id: n};
    var current = node;
    for (var i = 0; i < allNodes.length; i++) {
      final parent = byId[current.parentId];
      if (parent == null) break;
      current = parent;
    }
    return current.id;
  }

  /// Walks the active (latest) linear branch of [allNodes] without mixing sibling branches.
  static List<EngineNode> activeBranchOf(
    List<EngineNode> allNodes, {
    bool hasEarlier = false,
  }) {
    if (allNodes.isEmpty) return const [];
    final loaded = <String>{for (final n in allNodes) n.id};
    final byParent = groupNodesByParent(allNodes, loaded);
    final newestTop = hasEarlier
        ? topLoadedAncestor(allNodes, allNodes.lastOrNull)
        : null;
    final out = <EngineNode>[];
    var parentKey = '__root__';
    for (var depth = 0; depth < allNodes.length; depth++) {
      final siblings = byParent[parentKey];
      if (siblings == null || siblings.isEmpty) break;
      final idx = parentKey == '__root__' && newestTop != null
          ? siblings.indexWhere((n) => n.id == newestTop)
          : siblings.length - 1;
      final chosen = siblings[idx < 0 ? siblings.length - 1 : idx];
      out.add(chosen);
      parentKey = chosen.id;
    }
    return out;
  }

  List<EngineNode> get pinnedNodes {
    if (pinnedNodeIds.isEmpty) return const [];
    final seen = <String>{};
    return [
      for (final n in pinnedNodesCache)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
      for (final n in nodes)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
    ];
  }

  List<EngineNode> pinnedNodesFor(String rawQuery) {
    final all = pinnedNodes;
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty || all.isEmpty) return all;
    return [
      for (final n in all)
        if (n.content.toLowerCase().contains(q)) n,
    ];
  }

  /// Merges a centered target window [trimmed] with [existing] nodes when their ranges overlap.
  static List<EngineNode> mergeNodeWindow(
    List<EngineNode> existing,
    List<EngineNode> trimmed,
  ) {
    final existingIds = <String>{for (final n in existing) n.id};
    if (!trimmed.any((n) => existingIds.contains(n.id))) return trimmed;
    final existingFirst = existingIds.contains(trimmed.first.id);
    final seen = <String>{};
    return [
      for (final n in existingFirst ? existing : trimmed)
        if (seen.add(n.id)) n,
      for (final n in existingFirst ? trimmed : existing)
        if (seen.add(n.id)) n,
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
