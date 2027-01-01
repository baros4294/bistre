import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/search_highlight_spans.dart';
import 'folio_controller.dart';

/// One navigable match inside the active conversation for `Ctrl+F` inline find.
typedef InlineFindMatch = ({
  String nodeId,
  int occurrenceInNode,
  int createdAtMs,
  bool isLoaded,
});

List<InlineFindMatch> buildInlineFindMatches({
  required String query,
  required List<EngineNode> visibleNodes,
  required List<EngineSearchHit> ftsHits,
}) {
  final compiled = compileSearchQuery(query);
  if (compiled == null) return const [];
  final loadedIds = <String>{};
  final nodeMatches = <(String, int, int, bool, int?)>[];
  for (var i = 0; i < visibleNodes.length; i++) {
    final node = visibleNodes[i];
    loadedIds.add(node.id);
    if (node.role.startsWith('tool')) continue;
    final count = countCompiledSearchMatches(node.content, compiled);
    if (count > 0) nodeMatches.add((node.id, count, node.createdAtMs, true, i));
  }
  final seenUnloaded = <String>{};
  for (final hit in ftsHits) {
    if (!loadedIds.contains(hit.nodeId) && seenUnloaded.add(hit.nodeId)) {
      nodeMatches.add((hit.nodeId, 1, hit.createdAtMs, false, null));
    }
  }
  nodeMatches.sort((a, b) {
    final timeCmp = a.$3.compareTo(b.$3);
    if (timeCmp != 0) return timeCmp;
    if (a.$5 != null && b.$5 != null && a.$5 != b.$5) {
      return a.$5!.compareTo(b.$5!);
    }
    return a.$1.compareTo(b.$1);
  });
  return <InlineFindMatch>[
    for (final (id, count, ts, loaded, _) in nodeMatches)
      for (var occ = 0; occ < count; occ++)
        (nodeId: id, occurrenceInNode: occ, createdAtMs: ts, isLoaded: loaded),
  ];
}

int resolveInlineFindIndex({
  required List<InlineFindMatch> matches,
  String? preferredNodeId,
  int preferredOccurrence = 0,
}) {
  if (matches.isEmpty) return -1;
  if (preferredNodeId == null) return 0;
  final exact = matches.indexWhere(
    (m) =>
        m.nodeId == preferredNodeId &&
        m.occurrenceInNode == preferredOccurrence,
  );
  if (exact >= 0) return exact;
  final same = matches.indexWhere((m) => m.nodeId == preferredNodeId);
  return same >= 0 ? same : 0;
}

const Duration _kInlineScanDebounce = Duration(milliseconds: 50);

/// Coordinates inline find within the active thread and global FTS5 search.
class ThreadSearchController {
  ThreadSearchController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  UiPrefsStore get _prefs => _folio.prefs;

  bool get globalSearchOpen => _prefs.globalSearchOpen;
  String get searchQuery => _ts.search.query;
  List<EngineSearchHit> get searchHits => _ts.search.hits;
  List<InlineFindMatch> get searchMatches => _ts.search.matches;
  int get activeSearchMatchIndex => _ts.search.activeMatchIndex;

  (List<InlineFindMatch>, int) _publishInlineMatches(
    String query, {
    required List<EngineSearchHit> ftsHits,
    bool updateHits = false,
    String? preferredNodeId,
  }) {
    final prev = _folio.search.activeMatch;
    final matches = buildInlineFindMatches(
      query: query,
      visibleNodes: _folio.visibleBranchNodes,
      ftsHits: ftsHits,
    );
    final idx = resolveInlineFindIndex(
      matches: matches,
      preferredNodeId: preferredNodeId ?? prev?.nodeId,
      preferredOccurrence: preferredNodeId != null
          ? 0
          : (prev?.occurrenceInNode ?? 0),
    );
    _folio.search.update(
      query: query,
      hits: updateHits ? ftsHits : null,
      matches: matches,
      activeMatchIndex: idx,
    );
    return (matches, idx);
  }

  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) async {
    final seq = ++_ts.searchSeq;
    final trimmed = query.trim();
    final tid = _ts.activeThread?.id;
    if (trimmed.isEmpty) {
      _folio.search.clear();
      return;
    }
    bool stale() =>
        seq != _ts.searchSeq || _ses.disposed || _ts.activeThread?.id != tid;
    if (preferredNodeId == null) {
      await Future<void>.delayed(_kInlineScanDebounce);
      if (stale()) return;
    }
    final (immediate, immediateIdx) = _publishInlineMatches(
      trimmed,
      ftsHits: const [],
      preferredNodeId: preferredNodeId,
    );
    if (revealMatch && tid != null && immediateIdx >= 0) {
      unawaited(
        _folio.threadBranchController.revealNode(
          tid,
          immediate[immediateIdx].nodeId,
        ),
      );
    }
    if (tid == null) return;
    final ftsDelay = preferredNodeId == null
        ? ThreadStore.searchDebounce - _kInlineScanDebounce
        : ThreadStore.searchDebounce;
    await Future<void>.delayed(ftsDelay);
    if (stale()) return;
    await _folio.guardVoid(() async {
      final hits = await _gw.searchNodes(trimmed, threadId: tid, limit: 200);
      if (stale()) return;
      final visibleIds = <String>{
        for (final n in _folio.visibleBranchNodes) n.id,
      };
      if (!hits.any((h) => !visibleIds.contains(h.nodeId))) return;
      final (merged, nextIdx) = _publishInlineMatches(
        trimmed,
        ftsHits: hits,
        updateHits: true,
        preferredNodeId: preferredNodeId,
      );
      if (revealMatch &&
          nextIdx >= 0 &&
          (preferredNodeId != null || immediate.isEmpty)) {
        await _folio.threadBranchController.revealNode(
          tid,
          merged[nextIdx].nodeId,
        );
        if (seq == _ts.searchSeq && !_ses.disposed) {
          refreshInlineFindMatches(preferredNodeId: merged[nextIdx].nodeId);
        }
      }
    });
  }

  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  }) {
    final trimmed = _folio.search.query.trim();
    if (trimmed.isEmpty) return;
    _publishInlineMatches(
      trimmed,
      ftsHits: hits ?? _folio.search.hits,
      updateHits: hits != null,
      preferredNodeId: preferredNodeId,
    );
  }

  Future<void> stepInlineFind(int delta) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    final target = _folio.search.step(delta);
    if (target == null) return;
    await _folio.threadBranchController.revealNode(tid, target.nodeId);
    if (!_ses.disposed && !target.isLoaded) {
      refreshInlineFindMatches(preferredNodeId: target.nodeId);
    }
  }

  Future<void> seedInlineFindFromGlobalHit({
    required String query,
    required String threadId,
    required String nodeId,
  }) async {
    final trimmed = query.trim();
    _prefs.globalSearchOpen = false;
    if (trimmed.isNotEmpty) _prefs.searchPanelOpen = true;
    _folio.notify(
      StoreMask.panel | _folio.settingsController.dismissSettingsForChatMask(),
    );
    await _folio.threadBranchController.revealNode(threadId, nodeId);
    if (_ses.disposed || trimmed.isEmpty) return;
    await updateSearch(trimmed, preferredNodeId: nodeId);
  }

  Future<List<EngineSearchHit>> searchGlobalMessages(
    String query, {
    String? workspaceId,
    String? role,
    int? createdAfterMs,
    int? createdBeforeMs,
    int limit = 50,
  }) async {
    final q = query.trim();
    return q.isEmpty
        ? const []
        : _gw.searchNodes(
            q,
            limit: limit,
            workspaceId: workspaceId,
            role: role,
            createdAfterMs: createdAfterMs,
            createdBeforeMs: createdBeforeMs,
          );
  }
}
