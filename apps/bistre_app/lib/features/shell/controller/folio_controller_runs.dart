import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/plain_preview.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'session_store.dart' show BackgroundTurnBuffer;
import 'thread_store.dart' show ThreadStore;

mixin FolioRunsMixin on FolioControllerBase {
  /// The state the sidebar shows for [threadId].
  ThreadRunState threadRunState(String threadId) {
    if (session.liveRuns.containsKey(threadId)) {
      final waiting =
          (session.toolActivitiesByThread[threadId] ??
                  const <ToolActivityEntry>[])
              .any((e) => e.status == 'awaiting_approval') ||
          _latestRunOf(threadId)?.status == 'waiting_approval';
      return waiting ? ThreadRunState.awaitingApproval : ThreadRunState.running;
    }
    if (session.unreadDone.contains(threadId)) {
      return _latestRunOf(threadId)?.status == 'failed'
          ? ThreadRunState.failed
          : ThreadRunState.doneUnread;
    }
    return ThreadRunState.idle;
  }

  EngineAgentRun? _latestRunOf(String threadId) {
    EngineAgentRun? latest;
    for (final run in session.agentRuns) {
      if (run.threadId != threadId) continue;
      if (latest == null || run.updatedAtMs > latest.updatedAtMs) latest = run;
    }
    return latest;
  }

  /// The open chat's last run when a restart cut it off (`diag.run.interrupted`), until a
  /// new reply starts or the user closes the notice.
  EngineAgentRun? get interruptedRun {
    final tid = threadStore.activeThread?.id;
    if (tid == null || session.liveRuns.containsKey(tid)) return null;
    final run = _latestRunOf(tid);
    if (run == null ||
        run.errorKey != 'diag.run.interrupted' ||
        session.dismissedInterruptions.contains(run.id)) {
      return null;
    }
    return run;
  }

  /// Closes the interrupted-reply notice for this session.
  void dismissInterruptedRun() {
    final run = interruptedRun;
    if (run == null) return;
    session.dismissedInterruptions.add(run.id);
    notify(StoreMask.sessionComposer);
  }

  /// Try again on an interrupted reply: asks for the reply to the last message once more.
  Future<void> retryInterruptedRun() async {
    final run = interruptedRun;
    final lastUser = visibleBranchNodes.reversed
        .where((n) => n.role == 'user')
        .firstOrNull;
    if (run == null || lastUser == null) return;
    session.dismissedInterruptions.add(run.id);
    notify(StoreMask.sessionComposer);
    await guardVoid(
      () => gateway.regenerateReply(
        threadId: run.threadId,
        userNodeId: lastUser.id,
      ),
    );
  }

  void onRunStarted(String threadId, String nodeId) {
    final isNewRun = !session.liveRuns.containsKey(threadId);
    session.startingRuns.remove(threadId);
    session.liveRuns[threadId] = nodeId;
    session.unreadDone.remove(threadId);
    if (isNewRun) {
      // A new run starts with no rows from earlier runs (steps of one run keep theirs).
      session.toolActivitiesByThread.remove(threadId);
    }
    if (threadId == threadStore.activeThread?.id) {
      liveTurn.start(threadId, nodeId);
    } else {
      session.backgroundTurns[threadId] = BackgroundTurnBuffer(
        threadId: threadId,
        nodeId: nodeId,
        runStartedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
    }
  }

  /// A run's step reply is in the feed once committed, so the live card drops its copy of
  /// that text and thinking and keeps only what is still running; the next step starts
  /// its own live turn.
  void onStepCommitted(EngineNode node) {
    if (node.role != 'assistant' ||
        !session.liveRuns.containsKey(node.threadId)) {
      return;
    }
    final live = liveTurn.value;
    if (live != null && live.threadId == node.threadId) {
      liveTurn.start(
        live.threadId,
        live.nodeId,
        runStartedAtMs: live.runStartedAtMs,
      );
    }
    final background = session.backgroundTurns[node.threadId];
    if (background != null) {
      background.clearBuffers();
    }
  }

  void onTextDelta(String threadId, String delta, String nodeId) {
    if (liveTurn.value?.threadId == threadId) {
      liveTurn.appendText(threadId, delta, nodeId: nodeId);
      return;
    }
    final turn = session.backgroundTurns[threadId];
    if (turn == null || (nodeId.isNotEmpty && turn.nodeId != nodeId)) return;
    turn.appendText(delta);
  }

  void onThinkingDelta(String threadId, String delta, String nodeId) {
    if (liveTurn.value?.threadId == threadId) {
      liveTurn.appendThinking(threadId, delta, nodeId: nodeId);
      return;
    }
    final turn = session.backgroundTurns[threadId];
    if (turn == null || (nodeId.isNotEmpty && turn.nodeId != nodeId)) return;
    turn.appendThinking(delta);
  }

  static String _viewedKey(String threadId) =>
      'thread.last_viewed_rev:$threadId';

  /// Records that the user has seen [threadId] up to its current history, so a reply that
  /// lands later is still marked new after a restart.
  Future<void> markThreadViewed(String threadId) async {
    try {
      final rev = await gateway.threadHistoryRev(threadId);
      await gateway.setKvMeta(_viewedKey(threadId), '$rev');
    } catch (e) {
      noteNonFatal('thread_viewed', e);
    }
  }

  /// After launch: a chat whose last run finished after it was last seen keeps its badge.
  /// Uses one batched SQLite summary RPC instead of per-thread `getKvMeta` + `threadHistoryRev` loops.
  Future<void> restoreUnreadDone() async {
    final List<EngineUnreadDoneEntry> entries;
    try {
      entries = await gateway.listUnreadDoneSummary();
    } catch (e) {
      noteNonFatal('unread_restore', e);
      return;
    }
    if (session.disposed) return;
    final activeId = threadStore.activeThread?.id;
    var added = false;
    for (final entry in entries) {
      if (!entry.hasViewedRev || entry.threadId == activeId) continue;
      if (entry.latestRev > entry.lastViewedRev &&
          session.unreadDone.add(entry.threadId)) {
        added = true;
      }
    }
    if (added) notify(StoreMask.session | StoreMask.sidebarRun);
  }

  /// Returns whether [threadId]'s live run ended with this event.
  bool onRunFinished(
    String threadId,
    String nodeId, {
    required bool cancelled,
  }) {
    final live = session.liveRuns[threadId];
    if (live == null || (nodeId.isNotEmpty && live != nodeId)) return false;
    _endLiveRun(threadId);
    if (threadId == threadStore.activeThread?.id) {
      unawaited(markThreadViewed(threadId));
    } else if (!cancelled) {
      session.unreadDone.add(threadId);
    }
    return true;
  }

  void _endLiveRun(String threadId) {
    session.startingRuns.remove(threadId);
    session.liveRuns.remove(threadId);
    session.backgroundTurns.remove(threadId);
    session.clearBackoffFor(threadId);
    session.markThreadApprovalsResolved(threadId);
    if (liveTurn.value?.threadId == threadId) liveTurn.clear();
  }

  @override
  Future<void> ensureAgentRunsLoaded() async {
    if (session.fullAgentRunsLoaded) return;
    session.fullAgentRunsLoaded = true;
    await refreshRunsAndPower();
  }

  /// Full active-thread, live-run, steering, and approval reconciliation after an IPC
  /// event-stream drop (`A-039`).
  @override
  Future<void> reconcileAfterReconnect() async {
    if (session.disposed || session.engineShutDown) return;
    final activeTid = threadStore.activeThread?.id;
    await Future.wait<void>(<Future<void>>[
      reconcileLiveRuns(),
      restorePendingApprovals(),
      refreshRunsAndPower(),
      if (activeTid != null) reloadActiveNodes(activeTid),
      if (activeTid != null)
        gateway
            .listPendingSteering(activeTid)
            .then((list) {
              if (!session.disposed)
                session.setPendingSteeringFor(activeTid, list);
            })
            .catchError((Object e) => noteNonFatal('reconnect_steering', e)),
    ]);
    notify(StoreMask.run | (activeTid != null ? StoreMask.thread : 0));
  }

  /// A chat whose `RunFinished` was lost (lagged events) is checked against core's run
  /// list; one with no active run there stops showing Stop and "Replying".
  Future<void> reconcileLiveRuns() async {
    if (session.liveRuns.isEmpty) return;
    if (!await refreshAgentRuns()) return;
    final stale = <String>[
      for (final threadId in session.liveRuns.keys)
        if (!session.agentRuns.any((r) => r.threadId == threadId && r.isActive))
          threadId,
    ];
    for (final threadId in stale) {
      _endLiveRun(threadId);
    }
    if (stale.isNotEmpty) {
      notify(StoreMask.run);
    }
  }

  /// Shows again every approval core still waits on: one asked while events lagged, or
  /// while no window was open and the daemon kept the run going.
  Future<void> restorePendingApprovals() async {
    final List<BistreEvent> waiting;
    try {
      waiting = await gateway.pendingToolApprovals();
    } catch (e) {
      noteNonFatal('pending_approvals', e);
      return;
    }
    if (session.disposed) return;
    for (final ev in waiting) {
      if (ev is ToolApprovalRequestedEvent &&
          session.isToolActivityTerminal(ev.threadId, ev.runId, ev.callId)) {
        continue;
      }
      handleEngineEvent(ev);
    }
  }

  /// The app came back to the foreground.
  Future<void> onAppResumed() async {
    if (session.bootState != BootState.ready) return;
    final isAndroid = BistrePowerGuardHost.isAndroid;
    await Future.wait<void>(<Future<void>>[
      gateway
          .notifyPowerEvent('app_resumed')
          .then<void>(
            (_) {},
            onError: (Object e) => noteNonFatal('app_resumed', e),
          ),
      reconcileLiveRuns(),
      restorePendingApprovals(),
      if (isAndroid) refreshAndroidHostStates(),
    ]);
    if (!session.disposed && isAndroid) await syncAndroidService();
  }

  /// Moves the live text between the leaf notifier and the background buffers when the open
  /// chat changes, so a chat opened mid-reply shows its text so far.
  void swapLiveTurnFor(String? previousThreadId, String nextThreadId) {
    liveTurn.flush();
    final current = liveTurn.value;
    if (previousThreadId != null &&
        current != null &&
        current.threadId == previousThreadId &&
        session.liveRuns.containsKey(previousThreadId)) {
      session.backgroundTurns[previousThreadId] = BackgroundTurnBuffer(
        threadId: current.threadId,
        nodeId: current.nodeId,
        runStartedAtMs: current.runStartedAtMs,
        thinkingStartedAtMs: current.thinkingStartedAtMs,
        initialText: current.text,
        initialThinking: current.thinking,
      );
    }
    final nodeId = session.liveRuns[nextThreadId];
    if (nodeId == null) {
      if (current != null && current.threadId != nextThreadId) liveTurn.clear();
      return;
    }
    final stored = session.backgroundTurns.remove(nextThreadId);
    liveTurn
      ..start(nextThreadId, nodeId, runStartedAtMs: stored?.runStartedAtMs)
      ..seed(
        text: stored?.text ?? '',
        thinking: stored?.thinking ?? '',
        thinkingStartedAtMs: stored?.thinkingStartedAtMs,
      );
  }

  /// Records a tool row for its own chat (a background chat's approval waits there).
  void recordToolActivityFor(ToolActivityEntry entry) {
    final capped = entry.outputText.length > kMaxToolActivityOutputChars
        ? entry.copyWithOutput(
            entry.outputText.substring(
              0,
              wholeUnits(entry.outputText, kMaxToolActivityOutputChars),
            ),
          )
        : entry;
    final list = List<ToolActivityEntry>.of(
      session.toolActivitiesByThread[entry.threadId] ??
          const <ToolActivityEntry>[],
    );
    final idx = list.indexWhere(
      (e) => e.id == capped.id && e.runId == capped.runId,
    );
    if (idx >= 0) {
      list[idx] = capped;
    } else {
      list.add(capped);
      if (list.length > kMaxToolActivitiesPerThread) list.removeAt(0);
    }
    session.toolActivitiesByThread[entry.threadId] = list;
    notify(StoreMask.session | StoreMask.feed | StoreMask.sidebarRun);
    // A run that starts or stops waiting for an approval changes whether locks are held.
    if (entry.status == 'awaiting_approval' || idx >= 0) {
      unawaited(syncAndroidService());
    }
  }

  /// Opens [threadId] at [nodeId]: jumps directly to a centered target window via
  /// `listNodesWindowAround` when [nodeId] is not yet loaded (`A-076`), selects the branch
  /// that holds the message, and asks the feed to scroll it into view.
  Future<void> revealNode(String threadId, String nodeId) async {
    if (threadStore.activeThread?.id != threadId) await selectThread(threadId);
    if (threadStore.activeThread?.id != threadId) return;
    if (!threadStore.nodes.any((n) => n.id == nodeId)) {
      await _jumpToNodeWindow(threadId, nodeId);
      if (threadStore.activeThread?.id != threadId) return;
    }
    if (!threadStore.nodes.any((n) => n.id == nodeId)) return;
    focusBranchNode(nodeId);
    revealRequest
      ..value = null
      ..value = nodeId;
  }

  Future<void> _jumpToNodeWindow(String threadId, String nodeId) async {
    const int kJumpBefore = 30;
    try {
      final window = await gateway.listNodesWindowAround(
        threadId: threadId,
        anchorNodeId: nodeId,
        before: kJumpBefore + 1,
      );
      if (session.disposed ||
          threadStore.activeThread?.id != threadId ||
          window.isEmpty) {
        return;
      }
      final hasEarlier = window.indexWhere((n) => n.id == nodeId) > kJumpBefore;
      final trimmed = hasEarlier ? window.sublist(1) : window;
      threadStore.nodes = ThreadStore.mergeNodeWindow(
        threadStore.nodes,
        trimmed,
      );
      threadStore.hasEarlierNodes = hasEarlier;
      threadStore.selectedChildIndex.remove('__root__');
      threadStore.branchSelectionVersion++;
      if (!hasEarlier) threadStore.partialThreadSpendMicros = null;
      notify(StoreMask.thread);
    } catch (e) {
      noteNonFatal('reveal_node_window', e);
    }
  }

  Future<bool> steerActiveRunNow(String text, {String? threadId}) async {
    final tid = threadId ?? threadStore.activeThread?.id;
    final clean = text.trim();
    if (tid == null || clean.isEmpty) return false;
    final gen = threadStore.threadGeneration;
    try {
      session.clearDiagnosticFor(tid);
      final committed = await gateway.steerActiveRunNow(
        threadId: tid,
        content: clean,
      );
      threadStore.bumpThreadRevision(tid);
      if (session.disposed) return false;
      if (isStillOn(tid, gen) &&
          !threadStore.nodes.any((n) => n.id == committed.id)) {
        threadStore.nodes = <EngineNode>[...threadStore.nodes, committed];
      }
      notify(StoreMask.thread | StoreMask.sessionComposer);
      return true;
    } catch (e) {
      fail(e, threadId: tid);
      return false;
    }
  }

  Future<void> promoteQueuedSteeringNow(EngineSteeringMessage item) async {
    final tid = item.threadId.isNotEmpty
        ? item.threadId
        : threadStore.activeThread?.id;
    await removeSteeringMessage(item.id);
    if (!session.disposed && tid != null) {
      await steerActiveRunNow(item.content, threadId: tid);
    }
  }

  /// Brings the Android service in line with active runs, background tasks, and keep-ready mode.
  Future<void> syncAndroidService() async {
    if (!BistrePowerGuardHost.isAndroid) return;
    final waiting = session.liveRuns.keys
        .where((t) => threadRunState(t) == ThreadRunState.awaitingApproval)
        .length;
    final activeBg = session.chatState.backgroundTasks
        .where((t) => t.status == 'running')
        .length;
    final plan = androidServicePlan(
      liveRuns: session.liveRuns.length,
      waitingForApproval: waiting,
      keepAwake: prefs.settings.keepAwakeWhileRunning,
      startingRuns: session.startingRuns.length,
      activeBackgroundTasks: activeBg,
      keepReadyInBackground: session.chatState.androidKeepReadyInBackground,
    );
    final state = plan.run
        ? await BistrePowerGuardHost.startAndroidAgentService(
            activeCount: plan.activeCount,
            holdLocks: plan.holdLocks,
            keepReady: plan.keepReady,
            summary: prefs.settings.maskWindowTitleAndNotifications
                ? tKey(L10nKey.appTitle)
                : plan.keepReady
                ? tKey(L10nKey.agentNotifReadyBackground)
                : (threadStore.activeThread?.title ??
                      threadStore.defaultThreadTitle),
          )
        : await BistrePowerGuardHost.stopAndroidAgentService();
    if (session.disposed) return;
    session.chatState.androidPowerState = state;
    try {
      session.powerStatus = await gateway.setAndroidPowerState(
        fgsActive: state.fgsActive,
        batteryUnrestricted: state.batteryUnrestricted,
      );
      notify(StoreMask.session);
    } catch (e) {
      noteNonFatal('android_fgs_sync', e);
    }
  }
}
