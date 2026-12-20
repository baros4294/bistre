import 'dart:async';

import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller_base.dart';

/// Atomic multi-thread sidebar actions (bulk move, bulk pin/unpin, bulk delete with 8 s Undo).
extension SidebarBatchActions on FolioControllerBase {
  Future<void> moveThreadsToProjectBatch(
    List<String> threadIds,
    String? projectId,
  ) async {
    final unique = threadIds.where((id) => id.isNotEmpty).toSet().toList();
    if (unique.isEmpty) return;
    try {
      final moved = await gateway.moveThreadsToProjectBatch(unique, projectId);
      if (session.disposed) return;
      final (projects, threads) = await (
        gateway.listProjects(),
        gateway.listThreads(),
      ).wait;
      if (session.disposed) return;
      catalog.projects = projects;
      threadStore.threads = withoutPendingDeletes(threads);
      final activeId = threadStore.activeThread?.id;
      if (activeId != null) {
        final refreshed = threadStore.threads
            .where((t) => t.id == activeId)
            .firstOrNull;
        if (refreshed != null) threadStore.activeThread = refreshed;
      }
      syncChatFolder();
      if (moved > 0) {
        showToast(
          L10nKey.toastChatsMoved,
          args: <String, Object?>{'count': moved},
        );
      }
      notify();
    } catch (e) {
      fail(e);
    }
  }

  Future<void> setThreadsPinnedBatch(
    List<String> threadIds, {
    required bool isPinned,
  }) async {
    final unique = threadIds.where((id) => id.isNotEmpty).toSet().toList();
    if (unique.isEmpty) return;
    try {
      final updated = await gateway.setThreadsPinnedBatch(unique, isPinned);
      if (session.disposed) return;
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (session.disposed) return;
      final activeId = threadStore.activeThread?.id;
      if (activeId != null) {
        final refreshed = threadStore.threads
            .where((t) => t.id == activeId)
            .firstOrNull;
        if (refreshed != null) threadStore.activeThread = refreshed;
      }
      if (updated > 0) {
        showToast(
          isPinned ? L10nKey.toastChatsPinned : L10nKey.toastChatsUnpinned,
          args: <String, Object?>{'count': updated},
        );
      }
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Bulk-deletes [threadIds] after an 8 s Undo window. Active runs stop immediately;
  /// SQLite deletion commits in one atomic transaction only when the window expires.
  Future<void> deleteThreadsBatch(List<String> threadIds) async {
    final ids = threadIds.where((id) => id.isNotEmpty).toSet().toList();
    if (ids.isEmpty) return;
    final idSet = ids.toSet();
    final batchToken = ++threadStore.deleteTokenSeq;
    final timer = Timer(
      const Duration(seconds: 8),
      () => unawaited(_commitThreadDeleteBatch(ids, batchToken)),
    );
    for (final id in ids) {
      threadStore.pendingThreadDeletes.remove(id)?.cancel();
      threadStore.pendingThreadDeletes[id] = timer;
      threadStore.pendingDeleteTokens[id] = batchToken;
      unawaited(_cancelBatchRunOf(id));
      cleanupThreadState(id);
      threadStore.openTabIds.remove(id);
    }
    threadStore.branchGeneration++;
    final remaining = threadStore.threads
        .where((t) => !idSet.contains(t.id))
        .toList();
    threadStore.threads = remaining;
    final activeDeleted =
        threadStore.activeThread != null &&
        idSet.contains(threadStore.activeThread!.id);
    if (activeDeleted) {
      if (remaining.isNotEmpty && !prefs.uiPrefs.newChatAfterDelete) {
        await activateThread(remaining.first);
      } else {
        await createNewFolio();
      }
    }
    if (session.disposed) return;
    showToast(
      L10nKey.toastChatsDeleted,
      args: <String, Object?>{'count': ids.length},
      actionKey: L10nKey.toastUndo,
      onAction: () => unawaited(undoDeleteThreadsBatch(ids)),
      duration: const Duration(seconds: 8),
    );
    notify();
  }

  /// Restores every chat in a pending bulk-delete batch before SQLite commit.
  Future<void> undoDeleteThreadsBatch(List<String> threadIds) async {
    var cancelledAny = false;
    for (final id in threadIds) {
      final timer = threadStore.pendingThreadDeletes.remove(id);
      threadStore.pendingDeleteTokens.remove(id);
      if (timer != null) {
        timer.cancel();
        cancelledAny = true;
      }
    }
    if (!cancelledAny || session.disposed) return;
    dismissToast();
    try {
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (!session.disposed) showToast(L10nKey.toastRestored);
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
    }
    if (!session.disposed) notify();
  }

  Future<void> _cancelBatchRunOf(String threadId) async {
    try {
      await gateway.cancelActiveRun(threadId);
    } catch (e) {
      noteNonFatal('batch_delete_cancel_run', e);
    }
  }

  Future<void> _commitThreadDeleteBatch(
    List<String> threadIds,
    int batchToken,
  ) async {
    if (session.disposed) return;
    final commitIds = <String>[];
    for (final id in threadIds) {
      if (threadStore.pendingDeleteTokens[id] != batchToken) continue;
      threadStore.pendingThreadDeletes.remove(id);
      threadStore.pendingDeleteTokens.remove(id);
      cleanupThreadState(id);
      commitIds.add(id);
    }
    if (commitIds.isEmpty) return;
    try {
      await gateway.deleteThreadsBatch(commitIds);
      if (session.disposed) return;
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      if (session.disposed) return;
      if (threadStore.threads.isEmpty) {
        await createNewFolio();
      } else if (threadStore.activeThread != null &&
          commitIds.contains(threadStore.activeThread!.id)) {
        await activateThread(threadStore.threads.first);
      }
      if (session.disposed) return;
      session.health = await gateway.getHealth();
      catalog.storageStats = await gateway.getStorageStats();
      if (!session.disposed) notify();
    } catch (e) {
      fail(e);
    }
  }
}
