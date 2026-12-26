import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../../../../bridge/bistre_engine.dart';
import '../folio_controller_base.dart';
import '../thread_store.dart';

/// Upper bound matching Rust's `list_nodes_window_on` cap.
const int kMaxRenderProjectionWindow = 500;

String _renderProjectionKey(FolioControllerBase ctrl, String threadId) {
  final store = ctrl.threadStore;
  final visible = ctrl.visibleBranchNodes;
  final streaming = ctrl.isStreaming;
  final showThink = ctrl.prefs.uiPrefs.showThinkingCards;
  final showTools = ctrl.prefs.uiPrefs.showToolCards;
  return '$threadId|${visible.length}|${visible.firstOrNull?.id}|'
      '${visible.lastOrNull?.id}|${store.branchSelectionVersion}|'
      '$streaming|$showThink|$showTools|${store.pinnedContextNodeId}|'
      '${store.threadExtrasVersion}|${store.pinnedNodeIds.length}';
}

int _activeProjectionWindowLimit(ThreadStore store) {
  final loaded = store.nodes.length;
  if (loaded <= 0) return ThreadStore.kFeedPage;
  return loaded.clamp(ThreadStore.kFeedPage, kMaxRenderProjectionWindow);
}

EngineRenderProjection _prependProjectionPage(
  EngineRenderProjection current,
  EngineRenderProjection older,
) {
  final existingKeys = <String>{for (final r in current.rows) r.key};
  final mergedRows = <EngineRenderRow>[
    for (final r in older.rows)
      if (!existingKeys.contains(r.key)) r,
    ...current.rows,
  ];
  return EngineRenderProjection(
    schemaVersion: current.schemaVersion,
    threadId: current.threadId,
    rows: mergedRows,
    visibleNodeCount: current.visibleNodeCount + older.visibleNodeCount,
    navTurnCount: mergedRows.where((r) => r.isNavigableTurn).length,
    committedToolCallIds: <String>{
      ...older.committedToolCallIds,
      ...current.committedToolCallIds,
    },
    trailingLiveSteps: current.trailingLiveSteps,
    trailingDurationMs: current.trailingDurationMs,
    trailingHasSignature: current.trailingHasSignature,
    hasEarlier: older.hasEarlier,
    oldestNodeId: older.oldestNodeId ?? current.oldestNodeId,
  );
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

/// Loads the next older projected page using [EngineRenderProjection.oldestNodeId]
/// and prepends its rows cleanly onto [FolioControllerBase.threadStore.renderProjection].
Future<bool> loadEarlierRenderProjectionPage(FolioControllerBase ctrl) async {
  if (ctrl.session.disposed) return false;
  final store = ctrl.threadStore;
  final threadId = store.activeThread?.id;
  final current = store.renderProjection;
  final cursor = current.oldestNodeId;
  if (threadId == null ||
      current.threadId != threadId ||
      !current.hasEarlier ||
      cursor == null) {
    return false;
  }
  final seq = ++store.renderProjectionSeq;
  final req = EngineRenderProjectionRequest(
    threadId: threadId,
    selectedChildren: Map<String, int>.of(store.selectedChildIndex),
    showThinkingCards: ctrl.prefs.uiPrefs.showThinkingCards,
    showToolCards: ctrl.prefs.uiPrefs.showToolCards,
    beforeNodeId: cursor,
    limit: ThreadStore.kFeedPage,
  );
  try {
    final older = await ctrl.gateway.getThreadRenderProjection(req);
    if (seq != store.renderProjectionSeq ||
        ctrl.session.disposed ||
        store.activeThread?.id != threadId) {
      return false;
    }
    store
      ..renderProjection = _applyUnfoldedBranches(
        _prependProjectionPage(current, older),
        store.unfoldedBranches,
      )
      ..renderProjectionKey = _renderProjectionKey(ctrl, threadId);
    return older.rows.isNotEmpty;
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
void seedThreadRenderProjection(
  FolioControllerBase ctrl,
  String threadId,
  EngineRenderProjection projection,
) {
  final store = ctrl.threadStore;
  ++store.renderProjectionSeq;
  store
    ..renderProjection = _reconcileProjectionRows(
      store.renderProjection,
      projection,
    )
    ..renderProjectionKey = _renderProjectionKey(ctrl, threadId);
}

/// Synchronizes [FolioControllerBase.threadStore.renderProjection] from Rust
/// whenever the active thread, branch selection, or display flags change.
void syncThreadRenderProjection(
  FolioControllerBase ctrl, [
  int mask = StoreMask.all,
]) {
  if ((mask & (StoreMask.thread | StoreMask.run | StoreMask.prefs)) == 0) {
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
  if (store.unfoldedThreadId != threadId) {
    store.resetUnfoldedBranches(threadId);
  }
  final key = _renderProjectionKey(ctrl, threadId);
  if (key == store.renderProjectionKey) return;
  store.renderProjectionKey = key;
  final seq = ++store.renderProjectionSeq;
  final req = EngineRenderProjectionRequest(
    threadId: threadId,
    selectedChildren: Map<String, int>.of(store.selectedChildIndex),
    showThinkingCards: ctrl.prefs.uiPrefs.showThinkingCards,
    showToolCards: ctrl.prefs.uiPrefs.showToolCards,
    isStreaming: ctrl.isStreaming,
    limit: _activeProjectionWindowLimit(store),
  );
  unawaited(
    ctrl.gateway
        .getThreadRenderProjection(req)
        .then(
          (proj) {
            if (seq != store.renderProjectionSeq || ctrl.session.disposed) {
              return;
            }
            store.renderProjection = _reconcileProjectionRows(
              store.renderProjection,
              _applyUnfoldedBranches(proj, store.unfoldedBranches),
            );
            store.notify();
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
