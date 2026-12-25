import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;

import '../../../../bridge/bistre_engine.dart';
import '../folio_controller_base.dart';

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
    }
    return;
  }
  final visible = ctrl.visibleBranchNodes;
  final streaming = ctrl.isStreaming;
  final showThink = ctrl.prefs.uiPrefs.showThinkingCards;
  final showTools = ctrl.prefs.uiPrefs.showToolCards;
  final key =
      '$threadId|${visible.length}|${visible.firstOrNull?.id}|'
      '${visible.lastOrNull?.id}|${store.branchSelectionVersion}|'
      '$streaming|$showThink|$showTools|${store.pinnedContextNodeId}|'
      '${store.threadExtrasVersion}|${store.pinnedNodeIds.length}';
  if (key == store.renderProjectionKey) return;
  store.renderProjectionKey = key;
  final seq = ++store.renderProjectionSeq;
  final req = EngineRenderProjectionRequest(
    threadId: threadId,
    selectedChildren: Map<String, int>.of(store.selectedChildIndex),
    showThinkingCards: showThink,
    showToolCards: showTools,
    isStreaming: streaming,
  );
  unawaited(
    ctrl.gateway
        .getThreadRenderProjection(req)
        .then(
          (proj) {
            if (seq != store.renderProjectionSeq || ctrl.session.disposed) {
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
