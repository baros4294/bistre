part of 'thread_controller.dart';

mixin _ThreadMutations on _ThreadControllerBase {
  Future<void> _updateThreadAndNotify(
    Future<EngineThread> Function() update, {
    bool reorder = false,
    L10nKey? toast,
  }) => _folio.guardVoid(() async {
    final updated = await update();
    if (_ses.disposed) return;
    _ts.upsertThread(updated, reorder: reorder);
    if (toast != null) _folio.showToast(toast);
    _folio.notify(StoreMask.thread);
  });

  Future<void> renameThread(String threadId, String newTitle) async {
    final trimmed = newTitle.trim();
    if (_ses.disposed || trimmed.isEmpty) return;
    _ts.manuallyRenamedThreads.add(threadId);
    await _updateThreadAndNotify(
      () => _gw.updateThread(threadId: threadId, title: trimmed),
    );
  }

  Future<void> togglePinThread(String threadId) async {
    final target = _ts.findThread(threadId);
    if (_ses.disposed || target == null) return;
    final nextPinned = !target.isPinned;
    await _updateThreadAndNotify(
      () => _gw.updateThread(threadId: threadId, isPinned: nextPinned),
      reorder: true,
      toast: nextPinned ? L10nKey.toastPinned : L10nKey.toastUnpinned,
    );
  }

  Future<void> toggleArchiveThread(String threadId) => setThreadsArchived(
    <String>[threadId],
    archived: !_ts.isThreadArchived(threadId),
  );

  Future<void> setThreadsArchived(
    Iterable<String> threadIds, {
    required bool archived,
  }) async {
    if (_ses.disposed) return;
    final changed = threadIds.toSet().fold<bool>(
      false,
      (acc, id) =>
          (archived
              ? _ts.archivedThreadIds.add(id)
              : _ts.archivedThreadIds.remove(id)) ||
          acc,
    );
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
    if (_ses.disposed) return;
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
        if (!_ses.disposed) _ts.upsertThread(updated, reorder: true);
      });
      if (_ses.disposed) return;
      _folio.showToast(pinned ? L10nKey.toastPinned : L10nKey.toastUnpinned);
      _folio.notify(StoreMask.thread);
    });
  }

  Future<void> regenerateThreadTitle(
    String threadId, {
    bool quiet = false,
    bool respectManualRename = false,
  }) async {
    if (_ses.disposed || !_ses.chatState.generatingTitleThreads.add(threadId)) {
      return;
    }
    var spendUpdated = false;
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
      spendUpdated = spend != _cat.walletDailySpendMicros;
      _cat.walletDailySpendMicros = spend;
    } catch (e) {
      quiet ? _folio.noteNonFatal('auto_title', e) : _folio.fail(e);
    } finally {
      _ses.chatState.generatingTitleThreads.remove(threadId);
      if (!_ses.disposed) {
        _folio.notify(
          StoreMask.thread |
              StoreMask.session |
              (spendUpdated ? StoreMask.catalog : 0),
        );
      }
    }
  }

  Future<void> branchIntoNewChat(String nodeId) async {
    final tid = _ts.activeThread?.id;
    if (_ses.disposed || tid == null) return;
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
    if (_ses.disposed || targetId == null) return;
    await _ts.runSerializedOverride(() async {
      if (_ses.disposed) return;
      await _updateThreadAndNotify(
        () => _gw.updateThread(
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
        ),
      );
    });
  }

  Future<void> setActiveThreadMode(String mode) async {
    final active = _ts.activeThread;
    final normalized = mode == 'plan' ? 'plan' : 'act';
    if (_ses.disposed || active == null || active.mode == normalized) return;
    await _updateThreadAndNotify(
      () => _gw.updateThread(threadId: active.id, mode: normalized),
    );
  }
}
