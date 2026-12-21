import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';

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

  List<EngineThread> threads = const <EngineThread>[];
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
  bool hasEarlierNodes = false;
  bool loadingEarlierNodes = false;
  int? partialThreadSpendMicros;

  final Map<String, int> selectedChildIndex = <String, int>{};
  int branchSelectionVersion = 0;
  List<EngineNode>? visibleBranchForNodes;
  int visibleBranchForVersion = -1;
  List<EngineNode> visibleBranchCache = const <EngineNode>[];
  List<EngineNode>? branchIndexFor;
  Map<String, List<EngineNode>> branchIndex =
      const <String, List<EngineNode>>{};
  int branchIndexBuilds = 0;
  Set<String> loadedIds = const <String>{};
  String? newestBranchTopId;

  final List<String> openTabIds = <String>[];
  final PendingDeleteQueue<String> pendingThreadDeletes =
      PendingDeleteQueue<String>();
  final PendingDeleteQueue<(String, String)> pendingNodeDeletes =
      PendingDeleteQueue<(String, String)>();
  final Set<String> manuallyRenamedThreads = <String>{};

  int threadGeneration = 0;
  int branchGeneration = 0;
  String? switchingToThreadId;
  int threadExtrasVersion = 0;

  /// Bumped whenever a thread's committed nodes or branch changes (`A-094` split pane sync).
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
    if (nodes.isEmpty) return const <EngineNode>[];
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
    final refreshed = threads.where((t) => t.id == activeId).firstOrNull;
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

  /// Inserts or replaces [updated] in [threads] and [activeThread], skipping pending deletes.
  void upsertThread(EngineThread updated, {bool reorder = false}) {
    if (pendingThreadDeletes.containsKey(updated.id)) return;
    if (activeThread?.id == updated.id) activeThread = updated;
    final idx = threads.indexWhere((t) => t.id == updated.id);
    final next = idx >= 0
        ? (List<EngineThread>.of(threads)..[idx] = updated)
        : <EngineThread>[...threads, updated];
    if (reorder) next.sort(compareThreads);
    threads = next.toList(growable: false);
  }

  void commitSnapshot(EngineThread thread, EngineBootSnapshot snap) =>
      commitActiveThread(
        thread: thread,
        nodes: snap.activeNodes,
        hasEarlierNodes: snap.activeHasEarlierNodes,
        partialSpendMicros: snap.activeThreadSpendMicros,
        pinnedContextNodeId: snap.activeContextStartPin,
        checkpoints: snap.activeCheckpoints,
        draft: snap.activeDraft,
      );

  /// Atomically commits active-thread nodes, draft, pins, and checkpoints from boot or switch.
  void commitActiveThread({
    required EngineThread thread,
    required List<EngineNode> nodes,
    required bool hasEarlierNodes,
    required int? partialSpendMicros,
    required String? pinnedContextNodeId,
    required List<EngineCheckpoint> checkpoints,
    required String? draft,
  }) {
    ensureOpenTab(thread.id);
    activeThread = thread;
    selectedChildIndex.clear();
    branchSelectionVersion++;
    branchGeneration++;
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

  String? quotedExcerpt;
  String replyPrefill = '';
  String? pinnedContextNodeId;
  Set<String> pinnedNodeIds = <String>{};
  List<EngineNode> pinnedNodesCache = const <EngineNode>[];
  EngineThreadSummary? activeThreadSummary;
  List<EngineTreeOutlineNode> treeOutline = const <EngineTreeOutlineNode>[];
  int? activeChatSpendLimitMicros;
  Map<String, String> toolPermissions = <String, String>{};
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
  String activeGitBranch = '';
  String branchRoot = '';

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
    final siblings = childrenByParent[parentKey] ?? const <EngineNode>[];
    if (parentKey != '__root__' || !hasEarlierNodes) return siblings.length - 1;
    childrenByParent;
    final at = siblings.indexWhere((n) => n.id == newestBranchTopId);
    return at < 0 ? siblings.length - 1 : at;
  }

  /// Schedules a deferred node delete, hiding [nodeId] and reparenting its children immediately.
  void schedulePendingNodeDelete(
    String threadId,
    String nodeId,
    void Function(int token) onFire,
  ) {
    pendingNodeDeletes.schedule((threadId, nodeId), onFire);
    nodes = visibleNodesFor(threadId, nodes);
    selectedChildIndex.remove(nodeId);
    branchSelectionVersion++;
    branchGeneration++;
    bumpThreadRevision(threadId);
  }

  /// Drains and commits pending node deletes via [gateway]; returns true if any were drained.
  Future<bool> flushPendingNodeDeletesWith(
    EngineThreadGateway gateway,
    void Function(String where, Object error) onError, {
    String? threadId,
  }) async {
    final keys = pendingNodeDeletes.drain(
      threadId == null ? null : (key) => key.$1 == threadId,
    );
    if (keys.isEmpty) return false;
    for (final (tid, nid) in keys) {
      try {
        await gateway.deleteNode(threadId: tid, nodeId: nid);
      } catch (e) {
        onError('flush_pending_node_delete', e);
      }
    }
    return true;
  }

  /// Hides pending-deleted nodes for [threadId] and reparents direct children to the nearest kept ancestor.
  List<EngineNode> visibleNodesFor(String threadId, List<EngineNode> allNodes) {
    if (pendingNodeDeletes.isEmpty || allNodes.isEmpty) return allNodes;
    return withoutPendingDeletedNodes(allNodes, <String>{
      for (final (tid, nid) in pendingNodeDeletes.keys)
        if (tid == threadId) nid,
    });
  }

  /// Removes [hiddenIds] from [allNodes] while reparenting direct children to the nearest kept ancestor.
  static List<EngineNode> withoutPendingDeletedNodes(
    List<EngineNode> allNodes,
    Set<String> hiddenIds,
  ) {
    if (hiddenIds.isEmpty || allNodes.isEmpty) return allNodes;
    final byId = <String, EngineNode>{for (final n in allNodes) n.id: n};
    var changed = false;
    final out = <EngineNode>[];
    for (final node in allNodes) {
      if (hiddenIds.contains(node.id)) {
        changed = true;
        continue;
      }
      var parent = node.parentId;
      for (
        var hops = 0;
        hops <= hiddenIds.length &&
            parent != null &&
            hiddenIds.contains(parent);
        hops++
      ) {
        parent = byId[parent]?.parentId;
      }
      if (parent != null && hiddenIds.contains(parent)) parent = null;
      if (parent != node.parentId) {
        changed = true;
        out.add(_reparentNode(node, parent));
      } else {
        out.add(node);
      }
    }
    return changed ? out : allNodes;
  }

  static EngineNode _reparentNode(EngineNode node, String? parentId) =>
      EngineNode(
        id: node.id,
        threadId: node.threadId,
        parentId: parentId,
        role: node.role,
        content: node.content,
        providerMetaJson: node.providerMetaJson,
        createdAtMs: node.createdAtMs,
        attachments: node.attachments,
        interrupted: node.interrupted,
        truncated: node.truncated,
      );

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

  /// Walks the active (latest) linear branch of [allNodes] without mixing sibling branches (`A-094`).
  static List<EngineNode> activeBranchOf(
    List<EngineNode> allNodes, {
    bool hasEarlier = false,
  }) {
    if (allNodes.isEmpty) return const <EngineNode>[];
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
    if (pinnedNodeIds.isEmpty) return const <EngineNode>[];
    final seen = <String>{};
    return <EngineNode>[
      for (final n in pinnedNodesCache)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
      for (final n in nodes)
        if (pinnedNodeIds.contains(n.id) && seen.add(n.id)) n,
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
    return <EngineNode>[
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

/// Manages Undo-window pending deletes with optional timers and monotonic tokens per key.
class PendingDeleteQueue<K> {
  final Map<K, (Timer?, int)> _entries = <K, (Timer?, int)>{};
  int _seq = 0;

  bool get isEmpty => _entries.isEmpty;
  Iterable<K> get keys => _entries.keys;
  bool containsKey(K key) => _entries.containsKey(key);

  /// Registers a pending delete whose expiry is driven externally (e.g. an extendable toast).
  int register(K key) {
    _entries.remove(key)?.$1?.cancel();
    final token = ++_seq;
    _entries[key] = (null, token);
    return token;
  }

  void schedule(K key, void Function(int token) onFire) {
    _entries.remove(key)?.$1?.cancel();
    final token = ++_seq;
    _entries[key] = (
      Timer(const Duration(seconds: 8), () => onFire(token)),
      token,
    );
  }

  int scheduleBatch(Iterable<K> keys, void Function(int token) onFire) {
    final token = ++_seq;
    final timer = Timer(const Duration(seconds: 8), () => onFire(token));
    for (final key in keys) {
      _entries.remove(key)?.$1?.cancel();
      _entries[key] = (timer, token);
    }
    return token;
  }

  bool cancel(K key) {
    final entry = _entries.remove(key);
    if (entry == null) return false;
    entry.$1?.cancel();
    return true;
  }

  bool claim(K key, int token) {
    if (_entries[key]?.$2 != token) return false;
    _entries.remove(key);
    return true;
  }

  List<K> drain([bool Function(K key)? where]) {
    if (_entries.isEmpty) return <K>[];
    final matched = where == null
        ? _entries.keys.toList()
        : _entries.keys.where(where).toList();
    for (final key in matched) {
      _entries.remove(key)?.$1?.cancel();
    }
    return matched;
  }
}
