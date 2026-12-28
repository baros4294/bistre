import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show VoidCallback;

import '../../../../bridge/bistre_engine.dart';
import '../folio_controller_base.dart';
import '../thread_store.dart';

String renderProjectionKeyFor(FolioControllerBase ctrl, String threadId) {
  final store = ctrl.threadStore;
  final proj = store.renderProjection;
  final streaming = ctrl.isStreaming;
  final showThink = ctrl.prefs.uiPrefs.showThinkingCards;
  final showTools = ctrl.prefs.uiPrefs.showToolCards;
  return '$threadId|${proj.rows.length}|${proj.oldestNodeId}|'
      '${store.activeWindowLimit}|${store.branchSelectionVersion}|'
      '$streaming|$showThink|$showTools|${store.pinnedContextNodeId}|'
      '${store.threadExtrasVersion}|${store.pinnedNodeIds.length}|'
      '${ctrl.session.chatState.excluded.length}|'
      '${Object.hashAllUnordered(ctrl.session.chatState.excluded)}';
}

/// Returns true when the streaming and card-visibility flags used to request a
/// projection still match the controller's live state.
bool isRenderProjectionFresh(
  FolioControllerBase ctrl, {
  required bool requestedIsStreaming,
  bool? requestedShowThinkingCards,
  bool? requestedShowToolCards,
}) =>
    requestedIsStreaming == ctrl.isStreaming &&
    (requestedShowThinkingCards == null ||
        requestedShowThinkingCards == ctrl.prefs.uiPrefs.showThinkingCards) &&
    (requestedShowToolCards == null ||
        requestedShowToolCards == ctrl.prefs.uiPrefs.showToolCards);

int _activeProjectionWindowLimit(ThreadStore store) =>
    math.max(store.activeWindowLimit, ThreadStore.kFeedPage);

String? _activeProjectionFromNodeId(ThreadStore store, String threadId) {
  if (store.activeWindowLimit <= ThreadStore.kFeedPage) return null;
  if (store.activeThread?.id != threadId) return null;
  return store.oldestLoadedNodeId;
}

/// Runs render-projection sync alongside store fan-out for [FolioControllerBase.notify].
void dispatchControllerNotify(
  FolioControllerBase ctrl,
  int mask,
  VoidCallback onAggregate,
) {
  syncThreadRenderProjection(ctrl, mask);
  ctrl.stores.dispatch(
    mask,
    onAttachments: ctrl.reconcileStagedAttachments,
    onContextUsage: ctrl.syncContextUsage,
    onAggregate: onAggregate,
  );
}

EngineRenderProjection _applyUnfoldedBranches(
  EngineRenderProjection proj,
  Map<String, EngineUnfoldBranchResult> unfolded,
) {
  if (unfolded.isEmpty || proj.rows.isEmpty) return proj;
  final keepKeys = <String>{
    for (final r in proj.rows)
      if (!unfolded.containsKey(r.key)) r.key,
  };
  final keepNodeIds = <String>{
    for (final r in proj.rows)
      if (!unfolded.containsKey(r.key) && r.nodeId != null) r.nodeId!,
  };
  final out = <EngineRenderRow>[];
  var replaced = false;
  for (final r in proj.rows) {
    final res = unfolded[r.key];
    if (res == null) {
      out.add(r);
      continue;
    }
    replaced = true;
    for (final u in res.rows) {
      if (keepKeys.contains(u.key)) continue;
      final uid = u.nodeId;
      if (uid != null && keepNodeIds.contains(uid)) continue;
      keepKeys.add(u.key);
      if (uid != null) keepNodeIds.add(uid);
      out.add(u);
    }
  }
  if (!replaced) return proj;
  return EngineRenderProjection(
    schemaVersion: proj.schemaVersion,
    threadId: proj.threadId,
    rows: out,
    visibleNodeCount: proj.visibleNodeCount,
    navTurnCount: out.where((r) => r.isNavigableTurn).length,
    committedToolCallIds: proj.committedToolCallIds,
    trailingLiveSteps: proj.trailingLiveSteps,
    trailingDurationMs: proj.trailingDurationMs,
    trailingHasSignature: proj.trailingHasSignature,
    hasEarlier: proj.hasEarlier,
    oldestNodeId: proj.oldestNodeId,
  );
}

/// Calls Rust's `unfold_branch` RPC and swaps the folded banner row with the replayed rows.
Future<bool> unfoldThreadBranch(
  FolioControllerBase ctrl, {
  required String rowKey,
  required String foldedBranchHead,
  String? foldNodeId,
}) async {
  if (ctrl.session.disposed) return false;
  final store = ctrl.threadStore;
  final threadId = store.activeThread?.id;
  if (threadId == null ||
      foldedBranchHead.isEmpty ||
      store.unfoldingBranchKeys.contains(rowKey)) {
    return false;
  }
  if (store.unfoldedThreadId != threadId) {
    store.resetUnfoldedBranches(threadId);
  }
  store.unfoldingBranchKeys.add(rowKey);
  store.notify();
  try {
    final res = await ctrl.gateway.unfoldBranch(
      EngineUnfoldBranchRequest(
        threadId: threadId,
        foldedBranchHead: foldedBranchHead,
        foldNodeId: foldNodeId,
        showThinkingCards: ctrl.prefs.uiPrefs.showThinkingCards,
        showToolCards: ctrl.prefs.uiPrefs.showToolCards,
      ),
    );
    if (ctrl.session.disposed || store.activeThread?.id != threadId) {
      return false;
    }
    store.unfoldingBranchKeys.remove(rowKey);
    store.unfoldedBranches[rowKey] = res;
    store.renderProjection = _applyUnfoldedBranches(
      store.renderProjection,
      store.unfoldedBranches,
    );
    store.notify();
    return true;
  } on Object catch (e) {
    if (!ctrl.session.disposed) {
      store.unfoldingBranchKeys.remove(rowKey);
      ctrl.noteNonFatal('unfold_branch', e);
      store.notify();
    }
    return false;
  }
}

/// Re-projects the full loaded window from the new oldest loaded node cursor so
/// multi-node turns and all loaded pages stay intact without Dart row stitching.
Future<bool> loadEarlierRenderProjectionPage(
  FolioControllerBase ctrl, {
  String? beforeNodeId,
  String? fromNodeId,
  int? limit,
}) async {
  if (ctrl.session.disposed) return false;
  final store = ctrl.threadStore;
  final threadId = store.activeThread?.id;
  if (threadId == null) return false;
  final prevCount = store.renderProjection.rows.length;
  final seq = ++store.renderProjectionSeq;
  final req = EngineRenderProjectionRequest(
    threadId: threadId,
    selectedChildren: Map<String, int>.of(store.selectedChildIndex),
    showThinkingCards: ctrl.prefs.uiPrefs.showThinkingCards,
    showToolCards: ctrl.prefs.uiPrefs.showToolCards,
    isStreaming: ctrl.isStreaming,
    beforeNodeId: beforeNodeId,
    fromNodeId: fromNodeId,
    limit: limit ?? _activeProjectionWindowLimit(store),
  );
  try {
    final updated = await ctrl.gateway.getThreadRenderProjection(req);
    if (seq != store.renderProjectionSeq ||
        ctrl.session.disposed ||
        store.activeThread?.id != threadId ||
        updated.threadId != threadId) {
      return false;
    }
    if (!isRenderProjectionFresh(
      ctrl,
      requestedIsStreaming: req.isStreaming,
      requestedShowThinkingCards: req.showThinkingCards,
      requestedShowToolCards: req.showToolCards,
    )) {
      store.renderProjectionKey = null;
      syncThreadRenderProjection(ctrl, StoreMask.thread);
      return false;
    }
    store
      ..renderProjection = _applyUnfoldedBranches(
        updated,
        store.unfoldedBranches,
      )
      ..renderProjectionKey = renderProjectionKeyFor(ctrl, threadId);
    return updated.rows.length > prevCount;
  } on Object catch (e) {
    if (seq == store.renderProjectionSeq && !ctrl.session.disposed) {
      store.renderProjectionKey = null;
      ctrl.noteNonFatal('render_projection', e);
    }
    return false;
  }
}

EngineRenderProjection _reconcileProjectionRows(
  EngineRenderProjection prev,
  EngineRenderProjection next,
) {
  if (prev.threadId != next.threadId ||
      prev.rows.isEmpty ||
      next.rows.isEmpty) {
    return next;
  }
  final prevByKey = <String, EngineRenderRow>{
    for (final row in prev.rows) row.key: row,
  };
  var reused = false;
  final reconciled = List<EngineRenderRow>.generate(next.rows.length, (i) {
    final incoming = next.rows[i];
    final existing = prevByKey[incoming.key];
    if (existing != null &&
        existing.kind == incoming.kind &&
        existing.body == incoming.body &&
        existing.title == incoming.title &&
        existing.createdAtMs == incoming.createdAtMs &&
        existing.style.isExcluded == incoming.style.isExcluded &&
        existing.style.isPinnedReply == incoming.style.isPinnedReply &&
        existing.style.isPinnedContextStart ==
            incoming.style.isPinnedContextStart &&
        existing.style.isIncomplete == incoming.style.isIncomplete &&
        existing.style.isTruncated == incoming.style.isTruncated &&
        existing.style.showBottomDivider == incoming.style.showBottomDivider &&
        existing.style.canAct == incoming.style.canAct &&
        (existing.turn?.steps.length ?? -1) ==
            (incoming.turn?.steps.length ?? -1)) {
      reused = true;
      return existing;
    }
    return incoming;
  }, growable: false);
  if (!reused) return next;
  return EngineRenderProjection(
    schemaVersion: next.schemaVersion,
    threadId: next.threadId,
    rows: reconciled,
    visibleNodeCount: next.visibleNodeCount,
    navTurnCount: next.navTurnCount,
    committedToolCallIds: next.committedToolCallIds,
    trailingLiveSteps: next.trailingLiveSteps,
    trailingDurationMs: next.trailingDurationMs,
    trailingHasSignature: next.trailingHasSignature,
    hasEarlier: next.hasEarlier,
    oldestNodeId: next.oldestNodeId,
  );
}

/// Seeds [FolioControllerBase.threadStore.renderProjection] from a transactional
/// boot or thread snapshot so [syncThreadRenderProjection] skips a redundant RPC.
/// Rejects snapshots whose request flags no longer match live controller state.
void seedThreadRenderProjection(
  FolioControllerBase ctrl,
  String threadId,
  EngineRenderProjection projection, {
  required bool requestedIsStreaming,
  bool? requestedShowThinkingCards,
  bool? requestedShowToolCards,
}) {
  final store = ctrl.threadStore;
  if (projection.threadId != threadId || store.activeThread?.id != threadId) {
    return;
  }
  if (!isRenderProjectionFresh(
    ctrl,
    requestedIsStreaming: requestedIsStreaming,
    requestedShowThinkingCards: requestedShowThinkingCards,
    requestedShowToolCards: requestedShowToolCards,
  )) {
    return;
  }
  ++store.renderProjectionSeq;
  store
    ..renderProjection = _reconcileProjectionRows(
      store.renderProjection,
      projection,
    )
    ..renderProjectionKey = renderProjectionKeyFor(ctrl, threadId);
}

/// Synchronizes [FolioControllerBase.threadStore.renderProjection] from Rust
/// whenever the active thread, branch selection, or display flags change.
void syncThreadRenderProjection(
  FolioControllerBase ctrl, [
  int mask = StoreMask.all,
]) {
  if ((mask &
          (StoreMask.thread |
              StoreMask.run |
              StoreMask.prefs |
              StoreMask.feed)) ==
      0) {
    return;
  }
  if (ctrl.session.disposed) return;
  final store = ctrl.threadStore;
  final threadId = store.activeThread?.id;
  if (threadId == null) {
    if (store.renderProjection.rows.isNotEmpty ||
        store.renderProjectionKey != null) {
      store.renderProjectionKey = null;
      store.renderProjection = EngineRenderProjection.empty;
      store.resetUnfoldedBranches();
    }
    return;
  }
  if (store.renderProjection.threadId.isNotEmpty &&
      store.renderProjection.threadId != threadId) {
    store.renderProjection = EngineRenderProjection.empty;
  }
  if (store.unfoldedThreadId != threadId) {
    store.resetUnfoldedBranches(threadId);
  }
  final key = renderProjectionKeyFor(ctrl, threadId);
  if (key == store.renderProjectionKey) return;
  store.renderProjectionKey = key;
  final seq = ++store.renderProjectionSeq;
  final req = EngineRenderProjectionRequest(
    threadId: threadId,
    selectedChildren: Map<String, int>.of(store.selectedChildIndex),
    showThinkingCards: ctrl.prefs.uiPrefs.showThinkingCards,
    showToolCards: ctrl.prefs.uiPrefs.showToolCards,
    isStreaming: ctrl.isStreaming,
    fromNodeId: _activeProjectionFromNodeId(store, threadId),
    limit: _activeProjectionWindowLimit(store),
  );
  final branchVersion = store.branchSelectionVersion;
  final branchChanged = branchVersion != store.lastProjectedBranchVersion;
  unawaited(
    ctrl.gateway
        .getThreadRenderProjection(req)
        .then(
          (proj) {
            if (seq != store.renderProjectionSeq ||
                ctrl.session.disposed ||
                store.activeThread?.id != threadId ||
                proj.threadId != threadId) {
              return;
            }
            if (!isRenderProjectionFresh(
              ctrl,
              requestedIsStreaming: req.isStreaming,
              requestedShowThinkingCards: req.showThinkingCards,
              requestedShowToolCards: req.showToolCards,
            )) {
              store.renderProjectionKey = null;
              syncThreadRenderProjection(ctrl, StoreMask.thread);
              return;
            }
            store.lastProjectedBranchVersion = branchVersion;
            store.renderProjection = _reconcileProjectionRows(
              store.renderProjection,
              _applyUnfoldedBranches(proj, store.unfoldedBranches),
            );
            store.renderProjectionKey = renderProjectionKeyFor(ctrl, threadId);
            store.notify();
            if (branchChanged) {
              ctrl.onBranchProjectionSynced();
            }
          },
          onError: (Object e) {
            if (seq != store.renderProjectionSeq || ctrl.session.disposed) {
              return;
            }
            store.renderProjectionKey = null;
            ctrl.noteNonFatal('render_projection', e);
          },
        ),
  );
}
