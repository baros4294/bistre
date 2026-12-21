import 'dart:async';

import 'package:flutter/foundation.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../chat/markdown/search_highlight_spans.dart';
import '../controller/folio_controller_base.dart';
import '../controller/folio_controller_models.dart';
import '../controller/thread_store.dart';

/// One navigable match inside the active conversation for `Ctrl+F` inline find.
@immutable
class InlineFindMatch {
  const InlineFindMatch({
    required this.nodeId,
    required this.occurrenceInNode,
    required this.createdAtMs,
    required this.isLoaded,
  });

  final String nodeId;
  final int occurrenceInNode;
  final int createdAtMs;
  final bool isLoaded;

  @override
  bool operator ==(Object other) =>
      other is InlineFindMatch &&
      other.nodeId == nodeId &&
      other.occurrenceInNode == occurrenceInNode &&
      other.createdAtMs == createdAtMs &&
      other.isLoaded == isLoaded;

  @override
  int get hashCode =>
      Object.hash(nodeId, occurrenceInNode, createdAtMs, isLoaded);
}

List<InlineFindMatch> buildInlineFindMatches({
  required String query,
  required List<EngineNode> visibleNodes,
  required List<EngineSearchHit> ftsHits,
}) {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const [];
  final loadedOrder = <String, int>{};
  final matches = <InlineFindMatch>[];
  for (var i = 0; i < visibleNodes.length; i++) {
    final node = visibleNodes[i];
    loadedOrder[node.id] = i;
    if (node.role.startsWith('tool')) continue;
    final count = countSearchMatches(node.content, trimmed);
    for (var occ = 0; occ < count; occ++) {
      matches.add(
        InlineFindMatch(
          nodeId: node.id,
          occurrenceInNode: occ,
          createdAtMs: node.createdAtMs,
          isLoaded: true,
        ),
      );
    }
  }
  final seenUnloaded = <String>{};
  for (final hit in ftsHits) {
    if (loadedOrder.containsKey(hit.nodeId) || !seenUnloaded.add(hit.nodeId)) {
      continue;
    }
    matches.add(
      InlineFindMatch(
        nodeId: hit.nodeId,
        occurrenceInNode: 0,
        createdAtMs: hit.createdAtMs,
        isLoaded: false,
      ),
    );
  }
  matches.sort((a, b) {
    final timeCmp = a.createdAtMs.compareTo(b.createdAtMs);
    if (timeCmp != 0) return timeCmp;
    final aOrder = loadedOrder[a.nodeId];
    final bOrder = loadedOrder[b.nodeId];
    if (aOrder != null && bOrder != null && aOrder != bOrder) {
      return aOrder.compareTo(bOrder);
    }
    final idCmp = a.nodeId.compareTo(b.nodeId);
    return idCmp != 0
        ? idCmp
        : a.occurrenceInNode.compareTo(b.occurrenceInNode);
  });
  return matches;
}

int resolveInlineFindIndex({
  required List<InlineFindMatch> matches,
  String? preferredNodeId,
  int preferredOccurrence = 0,
}) {
  if (matches.isEmpty) return -1;
  if (preferredNodeId != null) {
    final exact = matches.indexWhere(
      (m) =>
          m.nodeId == preferredNodeId &&
          m.occurrenceInNode == preferredOccurrence,
    );
    if (exact >= 0) return exact;
    final sameNode = matches.indexWhere((m) => m.nodeId == preferredNodeId);
    if (sameNode >= 0) return sameNode;
  }
  return 0;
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
    final (immediate, immediateIdx) = _publishInlineMatches(
      trimmed,
      ftsHits: const [],
      preferredNodeId: preferredNodeId,
    );
    if (revealMatch && tid != null && immediateIdx >= 0) {
      unawaited(revealNode(tid, immediate[immediateIdx].nodeId));
    }
    if (tid == null) return;
    await Future<void>.delayed(ThreadStore.searchDebounce);
    if (seq != threadStore.searchSeq || session.disposed) return;
    await guardVoid(() async {
      final hits = await gateway.searchNodes(
        trimmed,
        threadId: tid,
        limit: 200,
      );
      if (seq != threadStore.searchSeq ||
          session.disposed ||
          threadStore.activeThread?.id != tid) {
        return;
      }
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
