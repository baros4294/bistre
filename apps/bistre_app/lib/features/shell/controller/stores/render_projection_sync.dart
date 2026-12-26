import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show VoidCallback;

import '../../../../bridge/bistre_engine.dart';
import '../folio_controller_base.dart';
import '../thread_store.dart';

String renderProjectionKeyFor(FolioControllerBase ctrl, String threadId) {
  final store = ctrl.threadStore;
  final visible = ctrl.visibleBranchNodes;
  final streaming = ctrl.isStreaming;
  final showThink = ctrl.prefs.uiPrefs.showThinkingCards;
  final showTools = ctrl.prefs.uiPrefs.showToolCards;
  return '$threadId|${visible.length}|${visible.firstOrNull?.id}|'
      '${visible.lastOrNull?.id}|${store.branchSelectionVersion}|'
      '$streaming|$showThink|$showTools|${store.pinnedContextNodeId}|'
      '${store.threadExtrasVersion}|${store.pinnedNodeIds.length}|'
      '${ctrl.session.chatState.excluded.length}|'
      '${Object.hashAllUnordered(ctrl.session.chatState.excluded)}';
}

int _activeProjectionWindowLimit(ThreadStore store) =>
    math.max(store.nodes.length, ThreadStore.kFeedPage);

String? _activeProjectionFromNodeId(ThreadStore store, String threadId) {
  if (store.nodes.length <= ThreadStore.kFeedPage) return null;
  if (store.activeThread?.id != threadId) return null;
  return store.nodes.firstOrNull?.id;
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

/// Re-projects the full loaded window from the new oldest loaded node cursor so
/// multi-node turns and all loaded pages stay intact without Dart row stitching.
Future<bool> loadEarlierRenderProjectionPage(FolioControllerBase ctrl) async {
  if (ctrl.session.disposed) return false;
  final store = ctrl.threadStore;
  final threadId = store.activeThread?.id;
  final fromNodeId = store.nodes.firstOrNull?.id;
  if (threadId == null || fromNodeId == null) return false;
  final prevCount = store.renderProjection.rows.length;
  final seq = ++store.renderProjectionSeq;
  final req = EngineRenderProjectionRequest(
    threadId: threadId,
    selectedChildren: Map<String, int>.of(store.selectedChildIndex),
    showThinkingCards: ctrl.prefs.uiPrefs.showThinkingCards,
    showToolCards: ctrl.prefs.uiPrefs.showToolCards,
    isStreaming: ctrl.isStreaming,
    fromNodeId: fromNodeId,
    limit: _activeProjectionWindowLimit(store),
  );
  try {
    final updated = await ctrl.gateway.getThreadRenderProjection(req);
    if (seq != store.renderProjectionSeq ||
        ctrl.session.disposed ||
        store.activeThread?.id != threadId ||
        updated.threadId != threadId) {
      return false;
    }
    store
      ..renderProjection = updated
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
    }
    return;
  }
  if (store.renderProjection.threadId.isNotEmpty &&
      store.renderProjection.threadId != threadId) {
    store.renderProjection = EngineRenderProjection.empty;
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
            store.renderProjection = proj;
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
