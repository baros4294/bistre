import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../controller/folio_controller_base.dart';
import '../controller/thread_store.dart';
import 'inline_find_helper.dart';

/// Orchestrates in-chat inline find and filtered cross-chat FTS5 search on behalf of
/// `FolioController` without bloating `folio_controller_threads.dart`.
Future<void> runInlineFindUpdate(
  FolioControllerBase ctrl,
  String query, {
  String? preferredNodeId,
  bool revealMatch = true,
}) async {
  final seq = ++ctrl.threadStore.searchSeq;
  final trimmed = query.trim();
  final tid = ctrl.threadStore.activeThread?.id;
  if (trimmed.isEmpty) {
    ctrl.search.clear();
    return;
  }
  final prev = ctrl.search.activeMatch;
  final immediateMatches = buildInlineFindMatches(
    query: trimmed,
    visibleNodes: ctrl.visibleBranchNodes,
    ftsHits: const <EngineSearchHit>[],
  );
  final immediateIdx = resolveInlineFindIndex(
    matches: immediateMatches,
    preferredNodeId: preferredNodeId ?? prev?.nodeId,
    preferredOccurrence: preferredNodeId != null
        ? 0
        : (prev?.occurrenceInNode ?? 0),
  );
  ctrl.search.update(
    query: trimmed,
    matches: immediateMatches,
    activeMatchIndex: immediateIdx,
  );
  if (revealMatch &&
      tid != null &&
      immediateIdx >= 0 &&
      immediateIdx < immediateMatches.length) {
    unawaited(ctrl.revealNode(tid, immediateMatches[immediateIdx].nodeId));
  }
  if (tid == null) return;
  await Future<void>.delayed(ThreadStore.searchDebounce);
  if (seq != ctrl.threadStore.searchSeq || ctrl.session.disposed) return;
  await ctrl.guardVoid(() async {
    final hits = await ctrl.gateway.searchNodes(
      trimmed,
      threadId: tid,
      limit: 200,
    );
    if (seq != ctrl.threadStore.searchSeq ||
        ctrl.session.disposed ||
        ctrl.threadStore.activeThread?.id != tid) {
      return;
    }
    final currentActive = ctrl.search.activeMatch;
    final merged = buildInlineFindMatches(
      query: trimmed,
      visibleNodes: ctrl.visibleBranchNodes,
      ftsHits: hits,
    );
    final nextIdx = resolveInlineFindIndex(
      matches: merged,
      preferredNodeId: preferredNodeId ?? currentActive?.nodeId,
      preferredOccurrence: preferredNodeId != null
          ? 0
          : (currentActive?.occurrenceInNode ?? 0),
    );
    ctrl.search.update(hits: hits, matches: merged, activeMatchIndex: nextIdx);
    if (revealMatch &&
        nextIdx >= 0 &&
        nextIdx < merged.length &&
        (preferredNodeId != null || immediateMatches.isEmpty)) {
      await ctrl.revealNode(tid, merged[nextIdx].nodeId);
      if (seq == ctrl.threadStore.searchSeq && !ctrl.session.disposed) {
        refreshInlineFindForController(
          ctrl,
          preferredNodeId: merged[nextIdx].nodeId,
        );
      }
    }
  });
}

void refreshInlineFindForController(
  FolioControllerBase ctrl, {
  String? preferredNodeId,
}) {
  final trimmed = ctrl.search.query.trim();
  if (trimmed.isEmpty) return;
  final active = ctrl.search.activeMatch;
  final merged = buildInlineFindMatches(
    query: trimmed,
    visibleNodes: ctrl.visibleBranchNodes,
    ftsHits: ctrl.search.hits,
  );
  final idx = resolveInlineFindIndex(
    matches: merged,
    preferredNodeId: preferredNodeId ?? active?.nodeId,
    preferredOccurrence: preferredNodeId != null
        ? 0
        : (active?.occurrenceInNode ?? 0),
  );
  ctrl.search.update(matches: merged, activeMatchIndex: idx);
}

Future<void> stepInlineFindForController(
  FolioControllerBase ctrl,
  int delta,
) async {
  final tid = ctrl.threadStore.activeThread?.id;
  if (tid == null) return;
  final target = ctrl.search.step(delta);
  if (target == null) return;
  await ctrl.revealNode(tid, target.nodeId);
  if (!ctrl.session.disposed && !target.isLoaded) {
    refreshInlineFindForController(ctrl, preferredNodeId: target.nodeId);
  }
}

Future<void> seedInlineFindFromHitForController(
  FolioControllerBase ctrl, {
  required String query,
  required String threadId,
  required String nodeId,
}) async {
  final trimmed = query.trim();
  ctrl.prefs.globalSearchOpen = false;
  if (trimmed.isNotEmpty) ctrl.prefs.searchPanelOpen = true;
  ctrl.notify(StoreMask.prefs);
  await ctrl.revealNode(threadId, nodeId);
  if (ctrl.session.disposed || trimmed.isEmpty) return;
  await runInlineFindUpdate(ctrl, trimmed, preferredNodeId: nodeId);
}

Future<List<EngineSearchHit>> searchGlobalMessagesForController(
  FolioControllerBase ctrl,
  String query, {
  String? workspaceId,
  String? role,
  int? createdAfterMs,
  int? createdBeforeMs,
  int limit = 50,
}) async {
  final trimmed = query.trim();
  if (trimmed.isEmpty) return const <EngineSearchHit>[];
  var hits = const <EngineSearchHit>[];
  await ctrl.guardVoid(() async {
    hits = await ctrl.gateway.searchNodes(
      trimmed,
      limit: limit,
      workspaceId: workspaceId,
      role: role,
      createdAfterMs: createdAfterMs,
      createdBeforeMs: createdBeforeMs,
    );
  });
  return hits;
}
