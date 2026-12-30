import 'dart:async';
import 'dart:convert';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'folio_controller.dart';
import 'kv_persistence_helper.dart';

part 'thread_mutations.dart';

abstract class _ThreadControllerBase {
  _ThreadControllerBase(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  ThreadStore get _ts => _folio.threadStore;
  SessionStore get _ses => _folio.session;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

  String get builtInTitlePrompt => _gw.defaultTitlePrompt();

  Future<void> _persistArchivedThreadIds() => _folio.nonFatalVoid(
    'save_archived_threads',
    () => _gw.setKvMeta(
      ThreadStore.kArchivedThreadsKvKey,
      jsonEncode(_ts.archivedThreadIds.toList(growable: false)),
    ),
  );

  void _clearPendingDraft() {
    _ts.draftDebounce?.cancel();
    _ts.pendingDraft = null;
  }

  void _syncTotalThreadCount(int reported) => _ts.totalThreadCount =
      reported > _ts.threads.length ? reported : _ts.threads.length;
}

/// Direct thread lifecycle controller: selection, creation, deletion, titles,
/// pinning, forking, overrides, and mode switching.
class ThreadController extends _ThreadControllerBase with _ThreadMutations {
  ThreadController(super.folio);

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
      final added = page.where((t) => seen.add(t.id)).toList(growable: false);
      if (added.isNotEmpty) {
        _ts.threads = <EngineThread>[..._ts.threads, ...added];
      }
      if (page.length < limit) {
        _ts.totalThreadCount = _ts.threads.length;
      } else if (_ts.totalThreadCount <= _ts.threads.length) {
        _ts.totalThreadCount = _ts.threads.length + 1;
      }
      if (added.isNotEmpty) _folio.notify(StoreMask.thread);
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
    if (_ses.disposed) return;
    var target = _ts.findThread(threadId);
    if (target == null && _ts.hasMoreThreads) {
      await ensureAllThreadsLoaded();
      if (_ses.disposed) return;
      target = _ts.findThread(threadId);
    }
    if (target == null) return;
    if (_ts.activeThread?.id != target.id) {
      _ses.chatState.dictationSeq++;
      unawaited(_folio.voiceController.cancelDictation());
    }
    await _folio.guardVoid(() async {
      await _folio.threadActivationController.activateThread(target!);
      if (_ses.disposed) return;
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
    if (_ses.disposed) return;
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
    unawaited(_folio.voiceController.cancelDictation());
    _ts.upsertThread(created, reorder: true);
    final (_, health, stats) = await (
      _folio.threadActivationController.activateThread(created),
      _gw.getHealth(),
      _gw.getStorageStats(),
    ).wait;
    if (_ses.disposed) return;
    _ses.health = health;
    _syncTotalThreadCount(health.threadCount);
    _cat.storageStats = stats;
    _folio.notify(
      StoreMask.threadSwitch |
          StoreMask.catalog |
          _folio.settingsController.dismissSettingsForChatMask(),
    );
  });

  Future<void> deleteThread(String threadId) =>
      _deleteThreadSet({if (threadId.isNotEmpty) threadId});

  Future<void> deleteThreadsBulk(Iterable<String> threadIds) =>
      _deleteThreadSet(threadIds.where((id) => id.isNotEmpty).toSet());

  Future<void> _deleteThreadSet(Set<String> ids) async {
    if (_ses.disposed || ids.isEmpty) return;
    if (_ts.pendingDraft != null && ids.contains(_ts.pendingDraft!.threadId)) {
      _clearPendingDraft();
    }
    var archivedChanged = false, snippetsChanged = false;
    for (final id in ids) {
      _ts.transitions.cancelForThread(id);
      _folio.cleanupThreadState(id);
      _ts.openTabIds.remove(id);
      if (_ts.threadSnippets.remove(id) != null) snippetsChanged = true;
      if (_ts.archivedThreadIds.remove(id)) archivedChanged = true;
    }
    if (snippetsChanged) _ts.snippetsRevision++;
    if (archivedChanged) {
      _ts.archivedRevision++;
      unawaited(_persistArchivedThreadIds());
    }
    await (ids.length == 1
        ? _folio.nonFatalVoid(
            'delete_cancel_run',
            () => _gw.cancelActiveRun(ids.first),
          )
        : cancelActiveRunsBounded(
            _folio,
            _folio.activeThreadIdsIn(ids),
            'bulk_delete_cancel',
          ));
    if (_ses.disposed) return;
    final deletedActive =
        _ts.activeThread != null && ids.contains(_ts.activeThread!.id);
    await _folio.guardVoid(() async {
      final reloadLimit = _ts.threads.length.clamp(
        ThreadStore.kBootThreadsPageSize,
        500,
      );
      await (ids.length == 1
          ? _gw.deleteThread(ids.first)
          : _gw.deleteThreadsBatch(ids.toList(growable: false)));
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
      _syncTotalThreadCount(_ses.health?.threadCount ?? _ts.threads.length);
      _folio.showToast(L10nKey.toastDeleted);
      _folio.notify(StoreMask.threadSwitch | StoreMask.catalog);
    });
  }

  Future<void> clearAllThreads() async {
    if (_ses.disposed) return;
    _clearPendingDraft();
    _ts.transitions.cancelAll();
    if (_ts.hasMoreThreads) {
      await ensureAllThreadsLoaded();
      if (_ses.disposed) return;
    }
    final ids = <String>{for (final t in _ts.threads) t.id};
    final activeIds = _folio.activeThreadIdsIn(ids);
    final hadArchived = _ts.archivedThreadIds.isNotEmpty;
    ids.forEach(_folio.cleanupThreadState);
    _ts
      ..openTabIds.clear()
      ..archivedThreadIds.clear()
      ..threadSnippets.clear()
      ..threads = const <EngineThread>[]
      ..totalThreadCount = 0
      ..activeThread = null
      ..renderProjection = EngineRenderProjection.empty
      ..activeTodos = const <EngineTodoItemRecord>[]
      ..archivedRevision += 1
      ..snippetsRevision += 1;
    if (hadArchived) unawaited(_persistArchivedThreadIds());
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
}
