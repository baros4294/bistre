import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'stores/render_projection_sync.dart';

/// Manages windowed history paging, active render-projection reloads, thread
/// summary/outline metadata refreshes, and memoized sidebar thread projections.
class HistoryWindowController {
  HistoryWindowController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  (List<EngineThread>, List<String>, List<EngineThread>)? _filteredThreadsMemo;
  (List<EngineThread>, List<String>, List<EngineThread>)? _pinnedThreadsMemo;
  (int, List<String>, List<EngineNode>)? _filteredPinnedNodesMemo;
  (List<EngineThread>, String, List<EngineThread>)? _fallbackFilteredMemo;
  (List<EngineThread>, String, List<EngineThread>)? _fallbackPinnedMemo;
  (int, String, List<EngineNode>)? _fallbackPinnedNodesMemo;

  static bool _matchesThreadQuery(EngineThread t, String q) =>
      t.title.toLowerCase().contains(q) || t.topic.toLowerCase().contains(q);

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

  static bool _sameStringList(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  List<EngineThread> get filteredThreads {
    final source = _ts.threads;
    if (!_folio.isNativeShellHydrated) {
      final q = _folio.prefs.sidebarFilterQuery.value.trim().toLowerCase();
      if (q.isEmpty) return source;
      if (_fallbackFilteredMemo case (final s, final k, final list)
          when identical(s, source) && k == q) {
        return list;
      }
      final list = <EngineThread>[
        for (final t in source)
          if (_matchesThreadQuery(t, q)) t,
      ];
      _fallbackFilteredMemo = (source, q, list);
      return list;
    }
    _folio.ensureShellStateSynced();
    final ids = _folio.shellState.current.sidebar.filteredThreadIds;
    if (ids.length == source.length) return source;
    if (_filteredThreadsMemo case (final s, final k, final list)
        when identical(s, source) && _sameStringList(k, ids)) {
      return list;
    }
    final list = _selectById(source, ids, (t) => t.id);
    _filteredThreadsMemo = (source, ids, list);
    return list;
  }

  List<EngineThread> get pinnedThreads {
    final source = _ts.threads;
    if (!_folio.isNativeShellHydrated) {
      final q = _folio.prefs.sidebarFilterQuery.value.trim().toLowerCase();
      if (_fallbackPinnedMemo case (final s, final k, final list)
          when identical(s, source) && k == q) {
        return list;
      }
      final list = <EngineThread>[
        for (final t in source)
          if (t.isPinned && (q.isEmpty || _matchesThreadQuery(t, q))) t,
      ];
      _fallbackPinnedMemo = (source, q, list);
      return list;
    }
    _folio.ensureShellStateSynced();
    final ids = _folio.shellState.current.sidebar.pinnedThreadIds;
    if (_pinnedThreadsMemo case (final s, final k, final list)
        when identical(s, source) && _sameStringList(k, ids)) {
      return list;
    }
    final list = _selectById(source, ids, (t) => t.id);
    _pinnedThreadsMemo = (source, ids, list);
    return list;
  }

  List<EngineNode> get filteredPinnedNodes {
    final pinned = _ts.pinnedNodes;
    if (!_folio.isNativeShellHydrated) {
      final q = _folio.prefs.sidebarFilterQuery.value.trim().toLowerCase();
      if (q.isEmpty) return pinned;
      final srcSig = Object.hash(pinned.length, _ts.pinnedNodeIds.length);
      if (_fallbackPinnedNodesMemo case (final s, final k, final list)
          when s == srcSig && k == q) {
        return list;
      }
      final list = <EngineNode>[
        for (final n in pinned)
          if (n.content.toLowerCase().contains(q)) n,
      ];
      _fallbackPinnedNodesMemo = (srcSig, q, list);
      return list;
    }
    _folio.ensureShellStateSynced();
    final ids = _folio.shellState.current.sidebar.filteredPinnedNodeIds;
    final srcSig = Object.hash(pinned.length, _ts.pinnedNodeIds.length);
    if (_filteredPinnedNodesMemo case (final s, final k, final list)
        when s == srcSig && _sameStringList(k, ids)) {
      return list;
    }
    final list = _selectById(pinned, ids, (n) => n.id);
    _filteredPinnedNodesMemo = (srcSig, ids, list);
    return list;
  }

  Future<void> reloadActiveNodes(String threadId) async {
    final proj = await _gw.getThreadRenderProjection(
      EngineRenderProjectionRequest(
        threadId: threadId,
        selectedChildren: Map<String, int>.of(_ts.selectedChildIndex),
        showThinkingCards: _prefs.uiPrefs.showThinkingCards,
        showToolCards: _prefs.uiPrefs.showToolCards,
        isStreaming: _folio.isThreadStreaming(threadId),
        limit: _ts.activeWindowLimit,
      ),
    );
    final spend = proj.hasEarlier
        ? await _gw.getThreadSpendMicros(threadId)
        : null;
    if (_ts.activeThread?.id != threadId) return;
    seedThreadRenderProjection(_folio, threadId, proj);
    _ts.partialThreadSpendMicros = spend;
  }

  Future<bool> loadEarlierNodes() async {
    final thread = _ts.activeThread?.id;
    final anchor = _ts.oldestLoadedNodeId;
    if (thread == null ||
        anchor == null ||
        !_ts.hasEarlierNodes ||
        _ts.loadingEarlierNodes) {
      return false;
    }
    _ts.loadingEarlierNodes = true;
    try {
      return await _folio.guardOr<bool>(false, () async {
        final page = await _gw.listNodesWindow(
          threadId: thread,
          beforeNodeId: anchor,
          limit: kFeedPage + 1,
        );
        if (_ts.activeThread?.id != thread ||
            _ts.oldestLoadedNodeId != anchor) {
          return false;
        }
        final more = page.length > kFeedPage;
        final trimmed = more ? page.sublist(1) : page;
        if (trimmed.isEmpty) return false;
        final prevLimit = _ts.activeWindowLimit;
        _ts
          ..activeWindowLimit = prevLimit + trimmed.length
          ..selectedChildIndex.remove('__root__')
          ..branchSelectionVersion += 1;
        await loadEarlierRenderProjectionPage(
          _folio,
          fromNodeId: trimmed.first.id,
        );
        if (!more) {
          _ts.partialThreadSpendMicros = null;
        }
        _folio.notify(StoreMask.thread);
        return true;
      });
    } finally {
      _ts.loadingEarlierNodes = false;
    }
  }

  Future<void> loadEarlierUntil(bool Function() found) async {
    while (!found() && _ts.hasEarlierNodes) {
      if (!await loadEarlierNodes()) return;
    }
  }

  Future<int> _refreshActiveThreadMeta(
    String tag,
    Future<bool> Function(String tid, bool Function() isAlive) loader, {
    bool notifyOnComplete = true,
    int mask = StoreMask.thread,
  }) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return 0;
    final gen = _folio.threadEpoch;
    return _folio.runNonFatal(tag, () async {
      if (!await loader(tid, () => _folio.isStillOn(tid, gen))) return 0;
      if (notifyOnComplete) _folio.notify(mask);
      return mask;
    }, 0);
  }

  Future<int> refreshThreadSummary({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'thread_summary',
        (tid, alive) => _ts.loadThreadSummary(_gw, tid, alive),
        notifyOnComplete: notifyOnComplete,
        mask: StoreMask.panel,
      );

  Future<int> refreshTreeOutline({bool notifyOnComplete = true}) =>
      _refreshActiveThreadMeta(
        'tree_outline',
        (tid, alive) => _ts.loadTreeOutline(_gw, tid, alive),
        notifyOnComplete: notifyOnComplete,
      );
}

/// Forwarding facade on [FolioController] delegating to [HistoryWindowController].
mixin HistoryWindowFacade on FolioControllerBase {
  HistoryWindowController get historyWindowController;

  @override
  Future<void> reloadActiveNodes(String threadId) =>
      historyWindowController.reloadActiveNodes(threadId);

  List<EngineThread> get filteredThreads =>
      historyWindowController.filteredThreads;
  List<EngineThread> get pinnedThreads => historyWindowController.pinnedThreads;
  List<EngineNode> get filteredPinnedNodes =>
      historyWindowController.filteredPinnedNodes;
  bool get hasEarlierNodes => threadStore.hasEarlierNodes;
  bool get hasMoreThreads => threadStore.hasMoreThreads;
  bool get loadingMoreThreads => threadStore.loadingMoreThreads;
  bool isNodePinned(String nodeId) =>
      threadStore.pinnedNodeIds.contains(nodeId);
  EngineThreadSummary? get activeThreadSummary =>
      threadStore.activeThreadSummary;
  List<EngineTreeOutlineNode> get treeOutline => threadStore.treeOutline;
  List<EngineNode> get pinnedNodes => threadStore.pinnedNodes;
  EngineRenderProjection get renderProjection => threadStore.renderProjection;
  List<EngineTodoItemRecord> get activeTodos => threadStore.activeTodos;
  @visibleForTesting
  int get debugBranchIndexBuilds => 0;
  Future<bool> loadEarlierNodes() => historyWindowController.loadEarlierNodes();
  Future<void> loadEarlierUntil(bool Function() found) =>
      historyWindowController.loadEarlierUntil(found);
  Future<int> refreshThreadSummary({bool notifyOnComplete = true}) =>
      historyWindowController.refreshThreadSummary(
        notifyOnComplete: notifyOnComplete,
      );
  Future<int> refreshTreeOutline({bool notifyOnComplete = true}) =>
      historyWindowController.refreshTreeOutline(
        notifyOnComplete: notifyOnComplete,
      );
}
