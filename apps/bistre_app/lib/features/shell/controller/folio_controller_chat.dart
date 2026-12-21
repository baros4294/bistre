import 'dart:async';
import 'dart:io';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/power_guard_host.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';

mixin FolioChatMixin on FolioControllerBase {
  /// Whether [nodeId] is left out of the chat's context.
  bool isExcluded(String nodeId) => session.chatState.excluded.contains(nodeId);

  /// The open chat's goal, or null.
  EngineThreadGoal? get threadGoal => session.chatState.goal;

  String? get lastDiagnosticDetail =>
      session.diagnosticFor(threadStore.activeThread?.id)?.detail;
  List<EngineBackgroundTask> get backgroundTasks =>
      session.chatState.backgroundTasks;
  bool get dictationPaused => session.chatState.dictationPaused;
  bool get liveVoiceHandsFree => session.chatState.liveVoiceHandsFree;
  bool get androidKeepReadyInBackground =>
      session.chatState.androidKeepReadyInBackground;
  AndroidPowerState get androidPowerState =>
      session.chatState.androidPowerState;
  AndroidTermuxStatus get androidTermuxStatus =>
      session.chatState.androidTermuxStatus;
  AndroidAccessibilityStatus get androidAccessibilityStatus =>
      session.chatState.androidAccessibilityStatus;

  /// Effective Persistent Mode for the active chat (per-chat override or global setting).
  bool get isPersistentMode =>
      session.chatState.threadPersistentOverride ??
      prefs.settings.persistentMode;

  /// Toggles Persistent Mode for the open chat (`kv_meta['thread_persistent:<id>']`).
  Future<void> setThreadPersistentMode(bool enabled) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    session.chatState.threadPersistentOverride = enabled;
    notify(StoreMask.sessionComposer);
    await guardVoid(
      () =>
          gateway.setKvMeta('thread_persistent:$threadId', enabled ? '1' : '0'),
    );
  }

  /// Saves the global default Persistent Mode setting for new chats.
  Future<void> setDefaultPersistentMode(bool enabled) =>
      updateSettings(prefs.settings.copyWith(persistentMode: enabled));

  Future<void> _syncAndroidPower(AndroidPowerState state, String tag) async {
    try {
      session.powerStatus = await gateway.setAndroidPowerState(
        fgsActive: state.fgsActive,
        batteryUnrestricted: state.batteryUnrestricted,
      );
    } catch (e) {
      noteNonFatal(tag, e);
    }
    notify(StoreMask.session);
  }

  Future<void> requestAndroidBatteryUnrestricted() async {
    final state =
        await BistrePowerGuardHost.requestIgnoreBatteryOptimizations();
    if (session.disposed) return;
    session.chatState.androidPowerState = state;
    await _syncAndroidPower(state, 'android_battery_state');
  }

  Future<void> setAndroidKeepReadyInBackground(bool enabled) async {
    session.chatState.androidKeepReadyInBackground = enabled;
    await updateSettings(prefs.settings.copyWith(androidKeepReady: enabled));
    if (enabled &&
        BistrePowerGuardHost.isAndroid &&
        !session.chatState.androidPowerState.notificationsEnabled) {
      await requestAndroidNotificationPermission();
    }
    await syncAndroidService();
    notify(StoreMask.session);
  }

  Future<void> refreshAndroidHostStates() async {
    if (!BistrePowerGuardHost.isAndroid) return;
    final (power, termux, a11y) = await (
      BistrePowerGuardHost.getAndroidPowerState(),
      BistrePowerGuardHost.getTermuxStatus(),
      BistrePowerGuardHost.getAccessibilityStatus(),
    ).wait;
    if (session.disposed) return;
    session.chatState
      ..androidPowerState = power
      ..androidTermuxStatus = termux
      ..androidAccessibilityStatus = a11y;
    await _syncAndroidPower(power, 'android_power_sync');
  }

  Future<void> requestAndroidNotificationPermission() async {
    final state = await BistrePowerGuardHost.requestNotificationPermission();
    if (session.disposed) return;
    session.chatState.androidPowerState = state;
    await _syncAndroidPower(state, 'android_notif_perm');
  }

  Future<AndroidTermuxPermissionResult> requestAndroidTermuxPermission() async {
    final res = await BistrePowerGuardHost.requestTermuxPermission();
    if (!session.disposed) {
      session.chatState.androidTermuxStatus = res.termuxStatus;
      notify(StoreMask.session);
    }
    return res;
  }

  void insertDraftText(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final nextEpoch = (threadStore.draftInsert?.epoch ?? 0) + 1;
    threadStore.draftInsert = (epoch: nextEpoch, text: clean);
    notify(StoreMask.thread);
  }

  @override
  Future<int> refreshBackgroundTasks({
    bool notifyOnComplete = true,
    int? generation,
  }) async {
    final threadId = threadStore.activeThread?.id;
    try {
      final tasks = await gateway.listBackgroundTasks(threadId: threadId);
      if (threadId != null
          ? !isCurrentThread(threadId, generation)
          : (session.disposed || threadStore.activeThread != null)) {
        return 0;
      }
      session.chatState.backgroundTasks = tasks;
      if (notifyOnComplete) notify(StoreMask.session);
      return StoreMask.session;
    } catch (e) {
      noteNonFatal('background_tasks', e);
      return 0;
    }
  }

  Future<void> killBackgroundTask(String taskId) => guardVoid(() async {
    await gateway.killBackgroundTask(taskId);
    await refreshBackgroundTasks();
  });

  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String taskId) async {
    try {
      return await gateway.getBackgroundTaskOutput(taskId);
    } catch (e) {
      noteNonFatal('background_task_output', e);
      return null;
    }
  }

  String get sideQuestion => session.chatState.sideQuestion;
  String? get sideAnswer => session.chatState.sideAnswer;

  /// Reloads the open chat's left-out messages and goal.
  @override
  Future<int> refreshChatActionState({
    bool notifyOnComplete = true,
    int? generation,
  }) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return 0;
    try {
      final (excluded, goal, persistentRaw) = await (
        gateway.listExcludedNodes(threadId),
        gateway.getThreadGoal(threadId),
        gateway.getKvMeta('thread_persistent:$threadId'),
      ).wait;
      if (!isCurrentThread(threadId, generation)) return 0;
      final persistentOverride = switch (persistentRaw?.trim()) {
        '1' || 'true' => true,
        '0' || 'false' => false,
        _ => null,
      };
      session.chatState
        ..excluded = excluded.toSet()
        ..goal = goal
        ..threadPersistentOverride = persistentOverride;
      const mask = StoreMask.sessionComposer | StoreMask.feed;
      if (notifyOnComplete) notify(mask);
      return mask;
    } catch (e) {
      noteNonFatal('chat_action_state', e);
      return 0;
    }
  }

  /// Leaves [nodeId] out of the chat's context, or brings it back.
  Future<void> toggleNodeExcluded(String nodeId) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    final leaveOut = !isExcluded(nodeId);
    await guardVoid(() async {
      final ids = await gateway.setNodeExcluded(
        threadId: threadId,
        nodeId: nodeId,
        excluded: leaveOut,
      );
      if (threadStore.activeThread?.id != threadId) return;
      session.chatState.excluded = ids.toSet();
      showToast(leaveOut ? L10nKey.toastLeftOut : L10nKey.toastBroughtBack);
      notify(StoreMask.session | StoreMask.feed);
    });
  }

  /// Saves [content] as a new version of the reply [nodeId] and shows it. Returns whether it
  /// was saved.
  Future<bool> editReplyAsNewVersion(String nodeId, String content) async {
    final active = threadStore.activeThread;
    if (active == null || content.trim().isEmpty) return false;
    try {
      final node = await gateway.editReply(
        threadId: active.id,
        nodeId: nodeId,
        content: content,
      );
      await reloadActiveNodes(active.id);
      final loaded = threadStore.nodes
          .where((n) => n.id == node.id)
          .firstOrNull;
      if (loaded != null) {
        selectSiblingNodeById(threadStore.parentKeyOf(loaded), loaded.id);
      }
      showToast(L10nKey.toastVersionSaved);
      notify(StoreMask.thread);
      return true;
    } catch (e) {
      fail(e);
      return false;
    }
  }

  /// `/btw`: answers [question] about the open chat beside it; nothing joins the chat.
  Future<void> askSideQuestion(String question) async {
    final threadId = threadStore.activeThread?.id;
    final q = question.trim();
    if (threadId == null || q.isEmpty || session.chatState.sideBusy) return;
    session.chatState
      ..sideQuestion = q
      ..sideAnswer = null
      ..sideBusy = true;
    notify(StoreMask.sessionComposer);
    try {
      final answer = await gateway.askSideQuestion(
        threadId: threadId,
        question: q,
      );
      if (threadStore.activeThread?.id == threadId)
        session.chatState.sideAnswer = answer;
    } catch (e) {
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      session.chatState.sideQuestion = '';
    } finally {
      session.chatState.sideBusy = false;
      notify(StoreMask.sessionComposer);
    }
  }

  /// Closes the side question.
  void dismissSideQuestion() {
    session.chatState
      ..sideQuestion = ''
      ..sideAnswer = null;
    notify(StoreMask.sessionComposer);
  }

  /// `/summarize`: opens a new chat that starts from a summary of this one.
  Future<void> summarizeIntoNewChat() async {
    final active = threadStore.activeThread;
    if (active == null || visibleBranchNodes.isEmpty) return;
    showToast(L10nKey.toastSummarizing);
    await guardVoid(() async {
      final fresh = await gateway.summarizeIntoNewChat(active.id);
      threadStore.threads = withoutPendingDeletes(await gateway.listThreads());
      await activateThread(fresh);
      showToast(L10nKey.toastResumedFromSummary, tone: ToastTone.ok);
      notify(StoreMask.threadSwitch);
    });
  }

  /// `/goal`: sets a new goal for the open chat; blank [objective] clears it.
  /// When [maxChecks] is supplied, prefixes `--checks N ` so Rust stores the check cap cleanly.
  Future<void> setThreadGoal(String objective, {int? maxChecks}) async {
    final threadId = threadStore.activeThread?.id;
    if (threadId == null) return;
    final clean = objective.trim();
    final encoded = (clean.isNotEmpty && maxChecks != null)
        ? '--checks ${maxChecks.clamp(1, 10)} $clean'
        : clean;
    await guardVoid(() async {
      final goal = await gateway.setThreadGoal(
        threadId: threadId,
        objective: encoded,
      );
      if (threadStore.activeThread?.id != threadId) return;
      session.chatState.goal = goal;
      showToast(goal == null ? L10nKey.toastGoalCleared : L10nKey.toastGoalSet);
      notify(StoreMask.sessionComposer);
    });
  }

  /// The raw request and response of [node] while core keeps them, else null.
  Future<EngineRawExchange?> rawExchangeFor(EngineNode node) async {
    final requestId = node.usageMeta?.requestId ?? '';
    if (requestId.isEmpty) return null;
    try {
      return await gateway.rawExchange(requestId);
    } catch (e) {
      noteNonFatal('raw_exchange', e);
      return null;
    }
  }

  /// Whether a title regeneration request is currently running for [threadId].
  bool isGeneratingTitle(String threadId) =>
      session.chatState.generatingTitleThreads.contains(threadId);

  /// Appends one secret-redacted UI diagnostic line to the in-memory ring buffer.
  void recordUiLog(String level, String category, String message) {
    final now = clock().toUtc();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final ms = now.millisecond.toString().padLeft(3, '0');
    final clean = CrashRecorder.redactSecrets(message)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (clean.isEmpty) return;
    final capped = clean.length > 512 ? '${clean.substring(0, 512)}...' : clean;
    final entries = session.chatState.uiLogEntries;
    if (entries.length >= FolioChatActionState.maxUiLogEntries) {
      entries.removeAt(0);
    }
    entries.add('$hh:$mm:$ss.$ms [ui] [$level] $category: $capped');
  }

  /// Builds a redacted, copyable plain-text debug report combining environment info, core
  /// operational logs, and UI diagnostic logs (never API keys or chat prose).
  Future<String> buildDebugLogReport() async {
    String coreLog = '';
    try {
      coreLog = await gateway.getDiagnosticLog();
    } catch (e) {
      coreLog =
          '[core log unavailable: ${FolioControllerBase.extractDiagKey(e)}]';
    }
    final prov = activeProvider;
    final buf = StringBuffer()
      ..writeln('Bistre app log (secrets and chat messages omitted)')
      ..writeln(
        'version=${session.health?.coreVersion ?? 'unknown'} '
        'os=${Platform.operatingSystem} '
        'schema=${catalog.storageStats?.schemaVersion ?? 0} '
        'wal=${catalog.storageStats?.walModeActive ?? false} '
        'daemon=${session.powerStatus.daemonConnected}',
      )
      ..writeln(
        'provider_dialect=${prov?.dialect ?? 'none'} '
        'model=${activeModelId.isEmpty ? 'none' : activeModelId} '
        'trust=${prefs.settings.trustPreset} '
        'mode=${activeThread?.mode ?? 'none'}',
      );
    if (coreLog.trim().isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- core ---')
        ..writeln(coreLog.trim());
    }
    if (session.chatState.uiLogEntries.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- ui ---')
        ..writeln(session.chatState.uiLogEntries.join('\n'));
    }
    return CrashRecorder.redactSecrets(buf.toString().trim());
  }

  /// Copies the redacted debug log report to the system clipboard.
  Future<void> copyDebugLog() async {
    final report = await buildDebugLogReport();
    await copyText(report);
  }

  /// Clears both the core and UI in-memory diagnostic logs.
  Future<void> clearDebugLog() async {
    session.chatState.uiLogEntries.clear();
    await gateway.clearDiagnosticLog().catchError(
      (Object e) => noteNonFatal('clear_debug_log', e),
    );
    notify(StoreMask.session);
  }

  /// Deletes a single message after an 8 s Undo window (`docs/DESIGN.md` §1.1).
  Future<void> deleteMessageNode(String nodeId) async {
    final tid = threadStore.activeThread?.id;
    if (tid == null) return;
    threadStore.schedulePendingNodeDelete(
      tid,
      nodeId,
      (token) => unawaited(_commitNodeDelete(tid, nodeId, token)),
    );
    showToast(
      L10nKey.toastNodeDeleted,
      actionKey: L10nKey.toastUndo,
      onAction: () => unawaited(undoDeleteMessageNode(tid, nodeId)),
      duration: const Duration(seconds: 8),
    );
    notify(StoreMask.thread);
  }

  /// Restores a message deleted less than 8 s ago.
  Future<void> undoDeleteMessageNode(String threadId, String nodeId) async {
    if (!threadStore.pendingNodeDeletes.cancel((threadId, nodeId)) ||
        session.disposed) {
      return;
    }
    dismissToast();
    try {
      if (threadStore.activeThread?.id == threadId) {
        await reloadActiveNodes(threadId);
        if (!session.disposed && threadStore.activeThread?.id == threadId) {
          threadStore.branchSelectionVersion++;
          threadStore.branchGeneration++;
          threadStore.bumpThreadRevision(threadId);
        }
      }
      if (!session.disposed) showToast(L10nKey.toastRestored);
    } catch (e) {
      fail(e, threadId: threadId);
    }
    if (!session.disposed) notify(StoreMask.thread);
  }

  Future<void> _commitNodeDelete(
    String tid,
    String nodeId,
    int deleteToken,
  ) async {
    if (session.disposed ||
        !threadStore.pendingNodeDeletes.claim((tid, nodeId), deleteToken)) {
      return;
    }
    final gen = threadStore.threadGeneration;
    final bGen = threadStore.branchGeneration;
    try {
      await gateway.deleteNode(threadId: tid, nodeId: nodeId);
      threadStore.bumpThreadRevision(tid);
      if (isSameBranchState(tid, gen, bGen)) {
        await reloadActiveNodes(tid);
        if (isSameBranchState(tid, gen, bGen)) {
          threadStore.selectedChildIndex.clear();
          threadStore.branchSelectionVersion++;
          threadStore.branchGeneration++;
        }
      }
      if (!session.disposed) {
        catalog.storageStats = await gateway.getStorageStats();
        notify(StoreMask.thread | StoreMask.catalog);
      }
    } catch (e) {
      fail(e, threadId: tid);
      if (!session.disposed && threadStore.activeThread?.id == tid) {
        try {
          await reloadActiveNodes(tid);
          if (!session.disposed) notify(StoreMask.thread);
        } catch (reloadErr) {
          noteNonFatal('delete_node_reload', reloadErr);
        }
      }
    }
  }

  /// Commits pending message deletes (for [threadId], or all threads when null).
  @override
  Future<void> flushPendingNodeDeletes({String? threadId}) async {
    final flushed = await threadStore.flushPendingNodeDeletesWith(
      gateway,
      noteNonFatal,
      threadId: threadId,
    );
    if (flushed &&
        !session.disposed &&
        toast.value?.key == L10nKey.toastNodeDeleted) {
      dismissToast();
    }
  }
}
