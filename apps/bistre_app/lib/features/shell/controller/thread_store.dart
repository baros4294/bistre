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
  final Map<String, Timer> pendingThreadDeletes = <String, Timer>{};
  final Map<String, int> pendingDeleteTokens = <String, int>{};
  final Map<(String, String), Timer> pendingNodeDeletes =
      <(String, String), Timer>{};
  final Map<(String, String), int> pendingNodeDeleteTokens =
      <(String, String), int>{};
  int deleteTokenSeq = 0;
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

  void ensureOpenTab(String threadId) {
    if (openTabIds.contains(threadId)) return;
    openTabIds.add(threadId);
    if (openTabIds.length > kMaxOpenTabs) openTabIds.removeAt(0);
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
    final key = (threadId, nodeId);
    pendingNodeDeletes.remove(key)?.cancel();
    final token = ++deleteTokenSeq;
    pendingNodeDeleteTokens[key] = token;
    pendingNodeDeletes[key] = Timer(
      const Duration(seconds: 8),
      () => onFire(token),
    );
    nodes = visibleNodesFor(threadId, nodes);
    selectedChildIndex.remove(nodeId);
    branchSelectionVersion++;
    branchGeneration++;
    bumpThreadRevision(threadId);
  }

  /// Cancels and removes a single pending node delete; returns true if one was active.
  bool cancelPendingNodeDelete(String threadId, String nodeId) {
    final key = (threadId, nodeId);
    final timer = pendingNodeDeletes.remove(key);
    pendingNodeDeleteTokens.remove(key);
    if (timer == null) return false;
    timer.cancel();
    return true;
  }

  /// Claims a pending node delete when [token] matches; returns false if cancelled or superseded.
  bool claimPendingNodeDelete(String threadId, String nodeId, int token) {
    final key = (threadId, nodeId);
    if (pendingNodeDeleteTokens[key] != token) return false;
    pendingNodeDeletes.remove(key);
    pendingNodeDeleteTokens.remove(key);
    return true;
  }

  /// Cancels and returns all thread IDs currently waiting in their delete undo window.
  List<String> drainPendingThreadDeletes() {
    final ids = pendingThreadDeletes.keys.toList();
    for (final id in ids) {
      pendingThreadDeletes.remove(id)?.cancel();
      pendingDeleteTokens.remove(id);
    }
    return ids;
  }

  /// Cancels and returns pending node deletes (all threads when [threadId] is null).
  List<(String, String)> drainPendingNodeDeletes({String? threadId}) {
    if (pendingNodeDeletes.isEmpty) return const <(String, String)>[];
    final keys = <(String, String)>[
      for (final key in pendingNodeDeletes.keys)
        if (threadId == null || key.$1 == threadId) key,
    ];
    for (final key in keys) {
      pendingNodeDeletes.remove(key)?.cancel();
      pendingNodeDeleteTokens.remove(key);
    }
    return keys;
  }

  /// Drains and commits pending node deletes via [gateway]; returns true if any were drained.
  Future<bool> flushPendingNodeDeletesWith(
    EngineThreadGateway gateway,
    void Function(String where, Object error) onError, {
    String? threadId,
  }) async {
    final keys = drainPendingNodeDeletes(threadId: threadId);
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
    final hidden = <String>{
      for (final (tid, nid) in pendingNodeDeletes.keys)
        if (tid == threadId) nid,
    };
    return withoutPendingDeletedNodes(allNodes, hidden);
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
    if (pinnedNodesCache.isNotEmpty) {
      final cached = <EngineNode>[
        for (final n in pinnedNodesCache)
          if (pinnedNodeIds.contains(n.id)) n,
      ];
      final cachedIds = <String>{for (final n in cached) n.id};
      for (final n in nodes) {
        if (pinnedNodeIds.contains(n.id) && cachedIds.add(n.id)) {
          cached.add(n);
        }
      }
      return cached;
    }
    return <EngineNode>[
      for (final n in nodes)
        if (pinnedNodeIds.contains(n.id)) n,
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
    final merged = <EngineNode>[];
    final seen = <String>{};
    for (final n in existingFirst ? existing : trimmed) {
      if (seen.add(n.id)) merged.add(n);
    }
    for (final n in existingFirst ? trimmed : existing) {
      if (seen.add(n.id)) merged.add(n);
    }
    return merged;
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
