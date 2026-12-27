import 'dart:async';
import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';

/// Direct thread lifecycle controller: selection, creation, deletion, titles,
/// pinning, forking, overrides, and mode switching.
///
/// Calls [BistreEngineGateway] directly for all mutations (including deletes)
/// with no undo-timer queues.
class ThreadController {
  ThreadController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

  String get builtInTitlePrompt => _gw.defaultTitlePrompt();

  Future<void> loadMoreThreads({
    int limit = ThreadStore.kThreadsPageSize,
  }) async {
    if (_ses.disposed || _ts.loadingMoreThreads || !_ts.hasMoreThreads) return;
    _ts.loadingMoreThreads = true;
    try {
      final page = await _gw.listThreadsPage(
        limit: limit,
        offset: _ts.threads.length,
      );
      if (_ses.disposed) return;
      if (page.isEmpty) {
        _ts.totalThreadCount = _ts.threads.length;
        return;
      }
      final seen = <String>{for (final t in _ts.threads) t.id};
      final added = <EngineThread>[
        for (final t in page)
          if (seen.add(t.id)) t,
      ];
      if (added.isNotEmpty) {
        _ts.threads = <EngineThread>[..._ts.threads, ...added];
      }
      if (page.length < limit) {
        _ts.totalThreadCount = _ts.threads.length;
      } else if (_ts.totalThreadCount <= _ts.threads.length) {
        _ts.totalThreadCount = _ts.threads.length + 1;
      }
      if (added.isNotEmpty) {
        _folio.notify(StoreMask.thread);
      }
    } finally {
      _ts.loadingMoreThreads = false;
    }
  }

  Future<void> ensureAllThreadsLoaded() async {
    if (_ses.disposed || !_ts.hasMoreThreads) return;
    final all = await _gw.listThreads();
    if (_ses.disposed) return;
    _ts.threads = all;
    _ts.totalThreadCount = all.length;
    _folio.notify(StoreMask.thread);
  }

  Future<void> selectThread(String threadId) async {
    var target = _ts.findThread(threadId);
    if (target == null && _ts.hasMoreThreads) {
      await ensureAllThreadsLoaded();
      if (_ses.disposed) return;
      target = _ts.findThread(threadId);
    }
    if (target == null) return;
    if (_ts.activeThread?.id != target.id) _ses.chatState.dictationSeq++;
    await _folio.guardVoid(() async {
      await _folio.threadActivationController.activateThread(target!);
      _folio.notify(
        StoreMask.threadSwitch |
            _folio.settingsController.dismissSettingsForChatMask(),
      );
    });
  }

  Future<void> createNewFolio({
    String? title,
    String? assistantId,
    String? projectId,
  }) => _folio.guardVoid(() async {
    final requested = assistantId ?? _folio.activeAssistantId;
    final resolvedAssistantId =
        _cat.assistants.isEmpty || _cat.assistants.any((a) => a.id == requested)
        ? requested
        : _cat.assistants.first.id;
    final created = await _gw.createThread(
      title != null && title.trim().isNotEmpty
          ? title.trim()
          : _ts.defaultThreadTitle,
      'act',
      topic: 'general',
      assistantId: resolvedAssistantId,
      projectId: projectId,
    );
    if (_ses.disposed) return;
    _ts.upsertThread(created, reorder: true);
    final (_, health, stats) = await (
      _folio.threadActivationController.activateThread(created),
      _gw.getHealth(),
      _gw.getStorageStats(),
    ).wait;
    if (_ses.disposed) return;
    _ses.health = health;
    _ts.totalThreadCount = health.threadCount > _ts.threads.length
        ? health.threadCount
        : _ts.threads.length;
    _cat.storageStats = stats;
    _folio.notify(
      StoreMask.threadSwitch |
          StoreMask.catalog |
          _folio.settingsController.dismissSettingsForChatMask(),
    );
  });

  Future<void> deleteThread(String threadId) async {
    if (_ts.pendingDraft?.threadId == threadId) {
      _ts.draftDebounce?.cancel();
      _ts.pendingDraft = null;
    }
    _ts.transitions.cancelForThread(threadId);
    await _folio.nonFatalVoid(
      'delete_cancel_run',
      () => _gw.cancelActiveRun(threadId),
    );
    _folio.cleanupThreadState(threadId);
    _ts.openTabIds.remove(threadId);
    if (_ts.archivedThreadIds.remove(threadId)) {
      _ts.archivedRevision++;
      unawaited(_persistArchivedThreadIds());
    }
    _ts.threadSnippets.remove(threadId);
    await _folio.guardVoid(() async {
      final reloadLimit = _ts.threads.length.clamp(
        ThreadStore.kBootThreadsPageSize,
        500,
      );
      await _gw.deleteThread(threadId);
      if (_ses.disposed) return;
      _ts.threads = await _gw.listThreadsPage(limit: reloadLimit, offset: 0);
      if (_ses.disposed) return;
      if (_ts.threads.isEmpty) {
        _ts.totalThreadCount = 0;
        await createNewFolio();
      } else if (_ts.activeThread?.id == threadId) {
        await (_prefs.uiPrefs.newChatAfterDelete
            ? createNewFolio()
            : _folio.threadActivationController.activateThread(
                _ts.threads.first,
              ));
      }
      if (_ses.disposed) return;
      await refreshStorageHealth(_folio);
      final hc = _ses.health?.threadCount ?? _ts.threads.length;
      _ts.totalThreadCount = hc > _ts.threads.length ? hc : _ts.threads.length;
      _folio.showToast(L10nKey.toastDeleted);
      _folio.notify(StoreMask.threadSwitch | StoreMask.catalog);
    });
  }

  Future<void> clearAllThreads() async {
    _ts.draftDebounce?.cancel();
    _ts.pendingDraft = null;
    _ts.transitions.cancelAll();
    if (_ts.hasMoreThreads) {
      await ensureAllThreadsLoaded();
      if (_ses.disposed) return;
    }
    final ids = <String>{for (final t in _ts.threads) t.id};
    final activeIds = _folio.activeThreadIdsIn(ids);
    ids.forEach(_folio.cleanupThreadState);
    _ts
      ..openTabIds.clear()
      ..archivedThreadIds.clear()
      ..threadSnippets.clear()
      ..threads = const <EngineThread>[]
      ..totalThreadCount = 0
      ..activeThread = null
      ..renderProjection = EngineRenderProjection.empty
      ..activeTodos = const <EngineTodoItemRecord>[];
    _ts.archivedRevision++;
    _ts.snippetsRevision++;
    _ses.activeThreadId = null;
    _folio.liveTurn.clear();
    await cancelActiveRunsBounded(_folio, activeIds, 'clear_all_cancel');
    if (ids.isNotEmpty) {
      await _folio.nonFatalVoid(
        'clear_all_delete',
        () => _gw.deleteThreadsBatch(ids.toList()),
      );
    }
    if (_ses.disposed) return;
    await createNewFolio();
    if (_ses.disposed) return;
    await _folio.nonFatalVoid(
      'clear_all_stats',
      () => refreshStorageHealth(_folio),
    );
    if (_ses.disposed) return;
    _folio.showToast(L10nKey.toastChatsCleared);
    _folio.notify(StoreMask.threadSwitch | StoreMask.catalog | StoreMask.prefs);
  }

  Future<void> renameThread(String threadId, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    _ts.manuallyRenamedThreads.add(threadId);
    await _folio.guardVoid(() async {
      final updated = await _gw.updateThread(
        threadId: threadId,
        title: trimmed,
      );
      if (_ses.disposed) return;
      _ts.upsertThread(updated);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> togglePinThread(String threadId) async {
    final target = _ts.findThread(threadId);
    if (target == null) return;
    await _folio.guardVoid(() async {
      final nextPinned = !target.isPinned;
      final updated = await _gw.updateThread(
        threadId: threadId,
        isPinned: nextPinned,
      );
      if (_ses.disposed) return;
      _ts.upsertThread(updated, reorder: true);
      _folio.showToast(
        nextPinned ? L10nKey.toastPinned : L10nKey.toastUnpinned,
      );
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> _persistArchivedThreadIds() => _folio.nonFatalVoid(
    'save_archived_threads',
    () => _gw.setKvMeta(
      ThreadStore.kArchivedThreadsKvKey,
      jsonEncode(_ts.archivedThreadIds.toList(growable: false)),
    ),
  );

  Future<void> toggleArchiveThread(String threadId) => setThreadsArchived(
    <String>[threadId],
    archived: !_ts.isThreadArchived(threadId),
  );

  Future<void> setThreadsArchived(
    Iterable<String> threadIds, {
    required bool archived,
  }) async {
    final ids = threadIds.toSet();
    if (ids.isEmpty) return;
    var changed = false;
    for (final id in ids) {
      if (archived) {
        if (_ts.archivedThreadIds.add(id)) changed = true;
      } else {
        if (_ts.archivedThreadIds.remove(id)) changed = true;
      }
    }
    if (!changed) return;
    _ts.archivedRevision++;
    _folio.showToast(
      archived ? L10nKey.toastArchived : L10nKey.toastUnarchived,
    );
    _folio.notify(StoreMask.thread);
    await _persistArchivedThreadIds();
  }

  Future<void> setThreadsPinned(
    Iterable<String> threadIds, {
    required bool pinned,
  }) async {
    final targets = <EngineThread>[
      for (final id in threadIds)
        if (_ts.findThread(id) case final t? when t.isPinned != pinned) t,
    ];
    if (targets.isEmpty) return;
    await _folio.guardVoid(() async {
      await runBoundedConcurrency<EngineThread>(targets, (t) async {
        final updated = await _gw.updateThread(
          threadId: t.id,
          isPinned: pinned,
        );
        if (_ses.disposed) return;
        _ts.upsertThread(updated, reorder: true);
      });
      if (_ses.disposed) return;
      _folio.showToast(pinned ? L10nKey.toastPinned : L10nKey.toastUnpinned);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> deleteThreadsBulk(Iterable<String> threadIds) async {
    final ids = threadIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return;
    if (ids.length == 1) {
      await deleteThread(ids.first);
      return;
    }
    if (_ts.pendingDraft != null && ids.contains(_ts.pendingDraft!.threadId)) {
      _ts.draftDebounce?.cancel();
      _ts.pendingDraft = null;
    }
    for (final id in ids) {
      _ts.transitions.cancelForThread(id);
      _folio.cleanupThreadState(id);
      _ts.openTabIds.remove(id);
      _ts.threadSnippets.remove(id);
    }
    var archivedChanged = false;
    for (final id in ids) {
      if (_ts.archivedThreadIds.remove(id)) archivedChanged = true;
    }
    if (archivedChanged) {
      _ts.archivedRevision++;
      unawaited(_persistArchivedThreadIds());
    }
    final activeIds = _folio.activeThreadIdsIn(ids);
    await cancelActiveRunsBounded(_folio, activeIds, 'bulk_delete_cancel');
    final deletedActive =
        _ts.activeThread != null && ids.contains(_ts.activeThread!.id);
    await _folio.guardVoid(() async {
      final reloadLimit = _ts.threads.length.clamp(
        ThreadStore.kBootThreadsPageSize,
        500,
      );
      await _gw.deleteThreadsBatch(ids.toList(growable: false));
      if (_ses.disposed) return;
      _ts.threads = await _gw.listThreadsPage(limit: reloadLimit, offset: 0);
      if (_ses.disposed) return;
      if (_ts.threads.isEmpty) {
        _ts.totalThreadCount = 0;
        await createNewFolio();
      } else if (deletedActive) {
        await (_prefs.uiPrefs.newChatAfterDelete
            ? createNewFolio()
            : _folio.threadActivationController.activateThread(
                _ts.threads.first,
              ));
      }
      if (_ses.disposed) return;
      await refreshStorageHealth(_folio);
      final hc = _ses.health?.threadCount ?? _ts.threads.length;
      _ts.totalThreadCount = hc > _ts.threads.length ? hc : _ts.threads.length;
      _folio.showToast(L10nKey.toastDeleted);
      _folio.notify(StoreMask.threadSwitch | StoreMask.catalog);
    });
  }

  Future<void> regenerateThreadTitle(
    String threadId, {
    bool quiet = false,
    bool respectManualRename = false,
  }) async {
    if (!_ses.chatState.generatingTitleThreads.add(threadId)) return;
    _folio.notify(StoreMask.thread | StoreMask.session);
    try {
      final updated = await _gw.generateThreadTitle(threadId);
      if (_ses.disposed) return;
      if (respectManualRename &&
          _ts.manuallyRenamedThreads.contains(threadId)) {
        final manual = _ts.findThread(threadId)?.title;
        if (manual != null && manual.isNotEmpty && manual != updated.title) {
          await _gw.updateThread(threadId: threadId, title: manual);
        }
        return;
      }
      _ts.upsertThread(updated);
      final spend = await _gw.getWalletDailySpendMicros();
      if (_ses.disposed) return;
      _cat.walletDailySpendMicros = spend;
    } catch (e) {
      quiet ? _folio.noteNonFatal('auto_title', e) : _folio.fail(e);
    } finally {
      _ses.chatState.generatingTitleThreads.remove(threadId);
      if (!_ses.disposed) {
        _folio.notify(StoreMask.thread | StoreMask.session | StoreMask.catalog);
      }
    }
  }

  Future<void> branchIntoNewChat(String nodeId) async {
    final tid = _ts.activeThread?.id;
    if (tid == null) return;
    await _folio.guardVoid(() async {
      final fork = await _gw.forkThread(threadId: tid, nodeId: nodeId);
      if (_ses.disposed) return;
      _ts.upsertThread(fork, reorder: true);
      await _folio.threadActivationController.activateThread(fork);
      if (_ses.disposed) return;
      _folio.showToast(L10nKey.toastBranched);
      _folio.notify(StoreMask.threadSwitch);
    }, threadId: tid);
  }

  Future<void> updateActiveThreadOverrides({
    String? threadId,
    String? providerIdOverride,
    bool clearProviderOverride = false,
    String? modelIdOverride,
    bool clearModelOverride = false,
    String? systemPromptOverride,
    bool clearSystemPromptOverride = false,
    int? temperatureMilli,
    bool clearTemperature = false,
    int? maxOutputTokens,
    bool clearMaxOutputTokens = false,
    int? topPMilli,
    bool clearTopP = false,
  }) async {
    final targetId = threadId ?? _ts.activeThread?.id;
    if (targetId == null) return;
    await _ts.runSerializedOverride(() async {
      if (_ses.disposed) return;
      await _folio.guardVoid(() async {
        final updated = await _gw.updateThread(
          threadId: targetId,
          providerIdOverride: providerIdOverride,
          clearProviderOverride: clearProviderOverride,
          modelIdOverride: modelIdOverride,
          clearModelOverride: clearModelOverride,
          systemPromptOverride: systemPromptOverride,
          clearSystemPromptOverride: clearSystemPromptOverride,
          temperatureMilli: temperatureMilli,
          clearTemperature: clearTemperature,
          maxOutputTokens: maxOutputTokens,
          clearMaxOutputTokens: clearMaxOutputTokens,
          topPMilli: topPMilli,
          clearTopP: clearTopP,
        );
        if (_ses.disposed) return;
        _ts.upsertThread(updated);
        _folio.notify(StoreMask.thread);
      });
    });
  }

  Future<void> setActiveThreadMode(String mode) async {
    final active = _ts.activeThread;
    final normalized = mode == 'plan' ? 'plan' : 'act';
    if (active == null || active.mode == normalized) return;
    await _folio.guardVoid(() async {
      final updated = await _gw.updateThread(
        threadId: active.id,
        mode: normalized,
      );
      _ts
        ..threads = await _gw.listThreads()
        ..replaceActiveIfMatch(updated);
      _folio.notify(StoreMask.thread);
    });
  }
}
