import 'dart:async';

import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller_base.dart';
import '../shell/controller/kv_persistence_helper.dart';

/// Atomic multi-thread sidebar actions (bulk move, bulk pin/unpin, direct bulk delete).
extension SidebarBatchActions on FolioControllerBase {
  List<String> _dedupIds(List<String> ids) =>
      ids.where((id) => id.isNotEmpty).toSet().toList();

  void _syncActiveThread() {
    final activeId = threadStore.activeThread?.id;
    if (activeId == null) return;
    final refreshed = threadStore.threads
        .where((t) => t.id == activeId)
        .firstOrNull;
    if (refreshed != null) threadStore.activeThread = refreshed;
  }

  Future<void> moveThreadsToProjectBatch(
    List<String> threadIds,
    String? projectId,
  ) async {
    final unique = _dedupIds(threadIds);
    if (unique.isEmpty) return;
    try {
      final moved = await gateway.moveThreadsToProjectBatch(unique, projectId);
      if (session.disposed) return;
      final threads = await gateway.listThreads();
      if (session.disposed) return;
      threadStore.threads = threads;
      _syncActiveThread();
      syncChatFolder();
      if (moved > 0) {
        showToast(L10nKey.toastChatsMoved, args: {'count': moved});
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
    final unique = _dedupIds(threadIds);
    if (unique.isEmpty) return;
    try {
      final updated = await gateway.setThreadsPinnedBatch(unique, isPinned);
      if (session.disposed) return;
      threadStore.threads = await gateway.listThreads();
      if (session.disposed) return;
      _syncActiveThread();
      if (updated > 0) {
        showToast(
          isPinned ? L10nKey.toastChatsPinned : L10nKey.toastChatsUnpinned,
          args: {'count': updated},
        );
      }
      notify();
    } catch (e) {
      fail(e);
    }
  }

  /// Directly deletes [threadIds] in SQLite after stopping any active runs.
  Future<void> deleteThreadsBatch(
    List<String> threadIds, {
    bool single = false,
  }) async {
    final ids = _dedupIds(threadIds);
    if (ids.isEmpty) return;
    final idSet = ids.toSet();
    final activeIds = activeThreadIdsIn(idSet);
    for (final id in ids) {
      cleanupThreadState(id);
      threadStore.openTabIds.remove(id);
    }
    if (activeIds.isNotEmpty) {
      await cancelActiveRunsBounded(
        this,
        activeIds,
        single ? 'delete_cancel_run' : 'batch_delete_cancel_run',
      );
    }
    threadStore.branchGeneration++;
    await guardVoid(() async {
      if (single && ids.length == 1) {
        await gateway.deleteThread(ids.first);
      } else {
        await gateway.deleteThreadsBatch(ids);
      }
      if (session.disposed) return;
      final remaining = await gateway.listThreads();
      if (session.disposed) return;
      threadStore.threads = remaining;
      final activeDeleted =
          threadStore.activeThread != null &&
          idSet.contains(threadStore.activeThread!.id);
      if (activeDeleted || remaining.isEmpty) {
        if (remaining.isNotEmpty && !prefs.uiPrefs.newChatAfterDelete) {
          await activateThread(remaining.first);
        } else {
          await createNewFolio();
        }
      }
      if (session.disposed) return;
      await refreshStorageHealth(this);
      if (session.disposed) return;
      showToast(
        single ? L10nKey.toastDeleted : L10nKey.toastChatsDeleted,
        args: single ? null : <String, Object?>{'count': ids.length},
      );
      notify();
    });
  }
}
