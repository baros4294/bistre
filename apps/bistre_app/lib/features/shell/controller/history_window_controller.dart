import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/fuzzy_search.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'stores/render_projection_sync.dart';

/// Manages windowed history paging, active render-projection reloads, thread
/// summary/outline metadata refreshes, and memoized fuzzy sidebar projections.
class HistoryWindowController {
  HistoryWindowController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  List<EngineThread>? _threadIndexSource;
  int _threadIndexSnippetsRev = -1;
  FuzzySearchIndex<EngineThread>? _threadFuzzyIndex;
  (
    List<EngineThread>,
    SidebarThreadScope,
    int,
    int,
    String,
    List<EngineThread>,
  )?
  _filteredThreadsMemo;
  (List<EngineThread>, int, int, String, List<EngineThread>)?
  _pinnedThreadsMemo;
  (int, String, List<EngineNode>)? _filteredPinnedNodesMemo;
  (int, FuzzySearchIndex<EngineNode>)? _pinnedNodesIndexMemo;

  FuzzySearchIndex<EngineThread> _threadIndexFor(List<EngineThread> source) {
    if (identical(_threadIndexSource, source) &&
        _threadIndexSnippetsRev == _ts.snippetsRevision &&
        _threadFuzzyIndex != null) {
      return _threadFuzzyIndex!;
    }
    _threadIndexSource = source;
    _threadIndexSnippetsRev = _ts.snippetsRevision;
    final assistantNames = <String, String>{
      for (final a in _folio.assistants)
        if (!a.isBuiltin) a.id: a.name,
    };
    return _threadFuzzyIndex = FuzzySearchIndex<EngineThread>(
      source,
      fieldsOf: (t) => <String>[
        t.title,
        if (_ts.threadSnippets[t.id] case final s? when s.isNotEmpty) s,
        if (assistantNames[t.assistantId] case final name? when name.isNotEmpty)
          name,
        t.topic,
      ],
    );
  }

  bool _matchesScope(EngineThread t, SidebarThreadScope scope) {
    final archived = _ts.isThreadArchived(t.id);
    return switch (scope) {
      SidebarThreadScope.active => !archived,
      SidebarThreadScope.pinned => t.isPinned && !archived,
      SidebarThreadScope.archived => archived,
      SidebarThreadScope.all => true,
    };
  }

  List<EngineThread> get filteredThreads {
    final source = _ts.threads;
    final scope = _prefs.sidebarThreadScope;
    final archRev = _ts.archivedRevision;
    final snipRev = _ts.snippetsRevision;
    final q = normalizeFuzzyText(_prefs.sidebarFilterQuery.value.trim());
    if (_filteredThreadsMemo
        case (final s, final sc, final ar, final sr, final k, final list)
        when identical(s, source) &&
            sc == scope &&
            ar == archRev &&
            sr == snipRev &&
            k == q) {
      return list;
    }
    final list = q.isEmpty
        ? (scope == SidebarThreadScope.all ||
                  (scope == SidebarThreadScope.active &&
                      _ts.archivedThreadIds.isEmpty)
              ? source
              : <EngineThread>[
                  for (final t in source)
                    if (_matchesScope(t, scope)) t,
                ])
        : _threadIndexFor(source)
              .search(q, where: (t) => _matchesScope(t, scope));
    _filteredThreadsMemo = (source, scope, archRev, snipRev, q, list);
    return list;
  }

  int get totalScopedThreadCount {
    final source = _ts.threads;
    final scope = _prefs.sidebarThreadScope;
    if (scope == SidebarThreadScope.all ||
        (scope == SidebarThreadScope.active && _ts.archivedThreadIds.isEmpty)) {
      return source.length;
    }
    var count = 0;
    for (final t in source) {
      if (_matchesScope(t, scope)) count++;
    }
    return count;
  }

  int get archivedThreadCount {
    if (_ts.archivedThreadIds.isEmpty) return 0;
    var count = 0;
    for (final t in _ts.threads) {
      if (_ts.isThreadArchived(t.id)) count++;
    }
    return count;
  }

  List<EngineThread> get pinnedThreads {
    final source = _ts.threads;
    final archRev = _ts.archivedRevision;
    final snipRev = _ts.snippetsRevision;
    final q = normalizeFuzzyText(_prefs.sidebarFilterQuery.value.trim());
    if (_pinnedThreadsMemo
        case (final s, final ar, final sr, final k, final list)
        when identical(s, source) && ar == archRev && sr == snipRev && k == q) {
      return list;
    }
    final list = q.isEmpty
        ? <EngineThread>[
            for (final t in source)
              if (t.isPinned && !_ts.isThreadArchived(t.id)) t,
          ]
        : _threadIndexFor(
            source,
          ).search(q, where: (t) => t.isPinned && !_ts.isThreadArchived(t.id));
    _pinnedThreadsMemo = (source, archRev, snipRev, q, list);
    return list;
  }

  List<EngineNode> get filteredPinnedNodes {
    final pinned = _ts.pinnedNodes;
    final q = _prefs.sidebarFilterQuery.value.trim();
    if (q.isEmpty) return pinned;
    final srcSig = Object.hash(pinned.length, _ts.pinnedNodeIds.length);
    if (_filteredPinnedNodesMemo case (final s, final k, final list)
        when s == srcSig && k == q) {
      return list;
    }
    final index = switch (_pinnedNodesIndexMemo) {
      (final s, final idx) when s == srcSig => idx,
      _ => (_pinnedNodesIndexMemo = (
        srcSig,
        FuzzySearchIndex<EngineNode>(
          pinned,
          fieldsOf: (n) => <String>[n.content, n.role],
        ),
      )).$2,
    };
    final normQ = normalizeFuzzyText(q);
    final ranked = index.search(q);
    final hasSubstring = ranked.any(
      (n) => normalizeFuzzyText(n.content).contains(normQ),
    );
    final list = hasSubstring
        ? ranked
              .where((n) => normalizeFuzzyText(n.content).contains(normQ))
              .toList(growable: false)
        : ranked;
    _filteredPinnedNodesMemo = (srcSig, q, list);
    return list;
  }

  Future<void> reloadActiveNodes(String threadId) async {
    final requestedIsStreaming = _folio.isThreadStreaming(threadId);
    final requestedShowThinkingCards = _prefs.uiPrefs.showThinkingCards;
    final requestedShowToolCards = _prefs.uiPrefs.showToolCards;
    final proj = await _gw.getThreadRenderProjection(
      EngineRenderProjectionRequest(
        threadId: threadId,
        selectedChildren: Map<String, int>.of(_ts.selectedChildIndex),
        showThinkingCards: requestedShowThinkingCards,
        showToolCards: requestedShowToolCards,
        isStreaming: requestedIsStreaming,
        limit: _ts.activeWindowLimit,
      ),
    );
    final spend = proj.hasEarlier
        ? await _gw.getThreadSpendMicros(threadId)
        : null;
    if (_ts.activeThread?.id != threadId) return;
    seedThreadRenderProjection(
      _folio,
      threadId,
      proj,
      requestedIsStreaming: requestedIsStreaming,
      requestedShowThinkingCards: requestedShowThinkingCards,
      requestedShowToolCards: requestedShowToolCards,
    );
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
  int get totalScopedThreadCount =>
      historyWindowController.totalScopedThreadCount;
  int get archivedThreadCount => historyWindowController.archivedThreadCount;
  bool isThreadArchived(String threadId) =>
      threadStore.isThreadArchived(threadId);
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
