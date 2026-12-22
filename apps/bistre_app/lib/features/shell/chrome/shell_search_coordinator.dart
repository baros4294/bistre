import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../chat/feed/search_highlight_spans.dart';
import '../controller/folio_controller_base.dart';
import '../controller/folio_controller_models.dart';
import '../controller/thread_store.dart';

/// One navigable match inside the active conversation for `Ctrl+F` inline find.
typedef InlineFindMatch = ({
  String nodeId,
  int occurrenceInNode,
  int createdAtMs,
  bool isLoaded,
});

const Duration _kInlineScanDebounce = Duration(milliseconds: 50);

List<InlineFindMatch> buildInlineFindMatches({
  required String query,
  required List<EngineNode> visibleNodes,
  required List<EngineSearchHit> ftsHits,
}) {
  final compiled = compileSearchQuery(query);
  if (compiled == null) return const [];
  final loadedIds = <String>{};
  final nodeMatches =
      <
        ({String nodeId, int count, int createdAtMs, bool isLoaded, int? order})
      >[];
  void addNode(String id, int count, int ts, bool loaded, int? order) =>
      nodeMatches.add((
        nodeId: id,
        count: count,
        createdAtMs: ts,
        isLoaded: loaded,
        order: order,
      ));
  for (var i = 0; i < visibleNodes.length; i++) {
    final node = visibleNodes[i];
    loadedIds.add(node.id);
    if (node.role.startsWith('tool')) continue;
    final count = countCompiledSearchMatches(node.content, compiled);
    if (count > 0) addNode(node.id, count, node.createdAtMs, true, i);
  }
  final seenUnloaded = <String>{};
  for (final hit in ftsHits) {
    if (!loadedIds.contains(hit.nodeId) && seenUnloaded.add(hit.nodeId)) {
      addNode(hit.nodeId, 1, hit.createdAtMs, false, null);
    }
  }
  nodeMatches.sort((a, b) {
    final timeCmp = a.createdAtMs.compareTo(b.createdAtMs);
    if (timeCmp != 0) return timeCmp;
    if (a.order != null && b.order != null && a.order != b.order) {
      return a.order!.compareTo(b.order!);
    }
    return a.nodeId.compareTo(b.nodeId);
  });
  return <InlineFindMatch>[
    for (final n in nodeMatches)
      for (var occ = 0; occ < n.count; occ++)
        (
          nodeId: n.nodeId,
          occurrenceInNode: occ,
          createdAtMs: n.createdAtMs,
          isLoaded: n.isLoaded,
        ),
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

/// In-chat inline find and filtered cross-chat FTS5 search mixin for `FolioController`.
mixin FolioSearchMixin on FolioControllerBase {
  bool get globalSearchOpen => prefs.globalSearchOpen;
  String get searchQuery => threadStore.search.query;
  List<EngineSearchHit> get searchHits => threadStore.search.hits;
  List<InlineFindMatch> get searchMatches => threadStore.search.matches;
  int get activeSearchMatchIndex => threadStore.search.activeMatchIndex;
  InlineFindMatch? get activeSearchMatch => threadStore.search.activeMatch;

  (List<InlineFindMatch>, int) _publishInlineMatches(
    String query, {
    required List<EngineSearchHit> ftsHits,
    bool updateHits = false,
    String? preferredNodeId,
  }) {
    final prev = search.activeMatch;
    final matches = buildInlineFindMatches(
      query: query,
      visibleNodes: visibleBranchNodes,
      ftsHits: ftsHits,
    );
    final idx = resolveInlineFindIndex(
      matches: matches,
      preferredNodeId: preferredNodeId ?? prev?.nodeId,
      preferredOccurrence: preferredNodeId != null
          ? 0
          : (prev?.occurrenceInNode ?? 0),
    );
    search.update(
      query: query,
      hits: updateHits ? ftsHits : null,
      matches: matches,
      activeMatchIndex: idx,
    );
    return (matches, idx);
  }

  @override
  Future<void> updateSearch(
    String query, {
    String? preferredNodeId,
    bool revealMatch = true,
  }) async {
    final seq = ++threadStore.searchSeq;
    final trimmed = query.trim();
    final tid = threadStore.activeThread?.id;
    if (trimmed.isEmpty) {
      search.clear();
      return;
    }
    bool stale() =>
        seq != threadStore.searchSeq ||
        session.disposed ||
        threadStore.activeThread?.id != tid;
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
      unawaited(revealNode(tid, immediate[immediateIdx].nodeId));
    }
    if (tid == null) return;
    final ftsDelay = preferredNodeId == null
        ? ThreadStore.searchDebounce - _kInlineScanDebounce
        : ThreadStore.searchDebounce;
    await Future<void>.delayed(ftsDelay);
    if (stale()) return;
    await guardVoid(() async {
      final hits = await gateway.searchNodes(
        trimmed,
        threadId: tid,
        limit: 200,
      );
      if (stale()) return;
      final visibleIds = <String>{for (final n in visibleBranchNodes) n.id};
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
        await revealNode(tid, merged[nextIdx].nodeId);
        if (seq == threadStore.searchSeq && !session.disposed) {
          refreshInlineFindMatches(preferredNodeId: merged[nextIdx].nodeId);
        }
      }
    });
  }

  @override
  void refreshInlineFindMatches({
    String? preferredNodeId,
    List<EngineSearchHit>? hits,
  }) {
    final trimmed = search.query.trim();
    if (trimmed.isEmpty) return;
    _publishInlineMatches(
      trimmed,
      ftsHits: hits ?? search.hits,
      updateHits: hits != null,
      preferredNodeId: preferredNodeId,
    );
  }

  Future<void> stepInlineFind(int delta) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    final target = search.step(delta);
    if (target == null) return;
    await revealNode(tid, target.nodeId);
    if (!session.disposed && !target.isLoaded) {
      refreshInlineFindMatches(preferredNodeId: target.nodeId);
    }
  }

  Future<void> seedInlineFindFromGlobalHit({
    required String query,
    required String threadId,
    required String nodeId,
  }) async {
    final trimmed = query.trim();
    prefs.globalSearchOpen = false;
    if (trimmed.isNotEmpty) prefs.searchPanelOpen = true;
    notify(StoreMask.prefs);
    await revealNode(threadId, nodeId);
    if (session.disposed || trimmed.isEmpty) return;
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
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    return guardOr(
      const <EngineSearchHit>[],
      () => gateway.searchNodes(
        trimmed,
        limit: limit,
        workspaceId: workspaceId,
        role: role,
        createdAfterMs: createdAfterMs,
        createdBeforeMs: createdBeforeMs,
      ),
    );
  }
}
