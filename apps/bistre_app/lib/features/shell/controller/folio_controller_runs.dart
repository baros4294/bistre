import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/plain_preview.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import '../../subagents/subagent_models.dart'
    show hasActiveThreadSubagentActivity, isSubagentToolRef;
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'session_store.dart'
    show BackgroundTurnBuffer, SessionStore, approvalSummary;
import 'thread_store.dart' show ThreadStore;

mixin FolioRunsMixin on FolioControllerBase {
  /// The state the sidebar shows for [threadId].
  ThreadRunState threadRunState(String threadId) {
    if (session.liveRuns.containsKey(threadId)) {
      final waiting =
          (session.toolActivitiesByThread[threadId]?.any(
                (e) => e.status == 'awaiting_approval',
              ) ??
              false) ||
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
    final run = interruptedRun, lastUser = lastVisibleByRole('user');
    if (run == null || lastUser == null) return;
    dismissInterruptedRun();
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
    // A new run starts with no rows from earlier runs (steps of one run keep theirs).
    if (isNewRun) session.toolActivitiesByThread.remove(threadId);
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
    session.backgroundTurns[node.threadId]?.clearBuffers();
  }

  void _appendTurnDelta(
    String threadId,
    String delta,
    String nodeId, {
    required bool thinking,
  }) {
    if (liveTurn.value?.threadId == threadId) {
      thinking
          ? liveTurn.appendThinking(threadId, delta, nodeId: nodeId)
          : liveTurn.appendText(threadId, delta, nodeId: nodeId);
      return;
    }
    final turn = session.backgroundTurns[threadId];
    if (turn == null || (nodeId.isNotEmpty && turn.nodeId != nodeId)) return;
    thinking ? turn.appendThinking(delta) : turn.appendText(delta);
  }

  void onTextDelta(String threadId, String delta, String nodeId) =>
      _appendTurnDelta(threadId, delta, nodeId, thinking: false);

  void onThinkingDelta(String threadId, String delta, String nodeId) =>
      _appendTurnDelta(threadId, delta, nodeId, thinking: true);

  /// Records that the user has seen [threadId] up to its current history, so a reply that
  /// lands later is still marked new after a restart.
  Future<void> markThreadViewed(String threadId) =>
      nonFatalVoid('thread_viewed', () async {
        final rev = await gateway.threadHistoryRev(threadId);
        await gateway.setKvMeta('thread.last_viewed_rev:$threadId', '$rev');
      });

  /// After launch: a chat whose last run finished after it was last seen keeps its badge.
  /// Uses one batched SQLite summary RPC instead of per-thread `getKvMeta` + `threadHistoryRev` loops.
  Future<void> restoreUnreadDone() async {
    final entries = await runNonFatal(
      'unread_restore',
      gateway.listUnreadDoneSummary,
      const <EngineUnreadDoneEntry>[],
    );
    if (session.disposed || entries.isEmpty) return;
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
    session.endLiveRun(threadId);
    if (threadId == threadStore.activeThread?.id) {
      unawaited(markThreadViewed(threadId));
    } else if (!cancelled) {
      session.unreadDone.add(threadId);
    }
    return true;
  }

  Future<void> ensureAgentRunsLoaded() async {
    if (session.fullAgentRunsLoaded) return;
    session.fullAgentRunsLoaded = true;
    await refreshRunsAndPower();
  }

  /// Whether the active thread shows delegated subagent runs, tool rows, or wakeup notes.
  bool activeThreadHasSubagentActivity() =>
      hasActiveThreadSubagentActivity(this);

  @override
  void onToolActivityEvent(BistreEvent event) {
    final (tid, runId, tool, force) = switch (event) {
      ToolApprovalRequestedEvent()
          when !session.isToolActivityTerminal(
            event.threadId,
            event.runId,
            event.callId,
          ) =>
        (() {
          final summary = approvalSummary(event.toolName, event.argumentsJson);
          recordToolActivity(SessionStore.entryFromApproval(event, summary));
          if (prefs.uiPrefs.desktopNotifyOnApproval) {
            notifyDesktopAlert('approval', event.threadId, detail: summary);
          }
          return (event.threadId, event.runId, event.toolName, true);
        })(),
      ToolExecutionUpdatedEvent() => (() {
        if (event.status != 'awaiting_approval') {
          session.markApprovalResolved(event.runId, event.callId);
        }
        recordToolActivity(SessionStore.entryFromExecution(event));
        if (event.threadId == threadStore.activeThread?.id &&
            (event.checkpointId?.isNotEmpty ?? false)) {
          unawaited(refreshCheckpoints());
        }
        return (
          event.threadId,
          event.runId,
          event.toolName,
          event.status != 'running',
        );
      })(),
      _ => (null, null, null, false),
    };
    if (tid == threadStore.activeThread?.id &&
        runId != null &&
        tool != null &&
        (isSubagentToolRef(tool.toLowerCase()) ||
            session.isSubagentRun(runId))) {
      maybeEnsureSubagentRunsLoaded(forceRefresh: force);
    }
  }

  @override
  void maybeEnsureSubagentRunsLoaded({bool forceRefresh = false}) {
    if (session.disposed) return;
    if (forceRefresh) {
      session.fullAgentRunsLoaded = true;
      unawaited(refreshRunsAndPower());
      return;
    }
    if (!session.fullAgentRunsLoaded && activeThreadHasSubagentActivity()) {
      unawaited(ensureAgentRunsLoaded());
    }
  }

  /// Full active-thread, live-run, steering, and approval reconciliation after an IPC
  /// event-stream drop.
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
        nonFatalVoid('reconnect_steering', () => reloadSteering(activeTid)),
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
    stale.forEach(session.endLiveRun);
    if (stale.isNotEmpty) notify(StoreMask.run);
  }

  /// Shows again every approval core still waits on: one asked while events lagged, or
  /// while no window was open and the daemon kept the run going.
  Future<void> restorePendingApprovals() async {
    final waiting = await runNonFatal(
      'pending_approvals',
      gateway.pendingToolApprovals,
      const <BistreEvent>[],
    );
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
      nonFatalVoid(
        'app_resumed',
        () => gateway.notifyPowerEvent('app_resumed'),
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
  /// `listNodesWindowAround` when [nodeId] is not yet loaded, selects the branch
  /// that holds the message, and asks the feed to scroll it into view.
  Future<void> revealNode(String threadId, String nodeId) async {
    if (threadStore.activeThread?.id != threadId) await selectThread(threadId);
    if (threadStore.activeThread?.id != threadId) return;
    if (!threadStore.nodes.any((n) => n.id == nodeId)) {
      await _jumpToNodeWindow(threadId, nodeId);
      if (threadStore.activeThread?.id != threadId) return;
    }
    if (!threadStore.nodes.any((n) => n.id == nodeId)) return;
    if (!visibleBranchNodes.any((n) => n.id == nodeId)) {
      focusBranchNode(nodeId);
    }
    revealRequest
      ..value = null
      ..value = nodeId;
  }

  Future<void> _jumpToNodeWindow(
    String threadId,
    String nodeId,
  ) => nonFatalVoid('reveal_node_window', () async {
    const int kJumpBefore = 30;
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
    threadStore.nodes = ThreadStore.mergeNodeWindow(threadStore.nodes, trimmed);
    threadStore.hasEarlierNodes = hasEarlier;
    threadStore.selectedChildIndex.remove('__root__');
    threadStore.branchSelectionVersion++;
    if (!hasEarlier) threadStore.partialThreadSpendMicros = null;
    notify(StoreMask.thread);
  });

  @override
  Future<void> reloadSteering(String tid, {L10nKey? toast}) async {
    final list = await gateway.listPendingSteering(tid);
    if (session.disposed) return;
    session.setPendingSteeringFor(tid, list);
    if (toast != null) showToast(toast);
    if (threadStore.activeThread?.id == tid) notify(StoreMask.sessionComposer);
  }

  Future<T?> _steeringOp<T>(
    Future<T?> Function(String tid) fn, {
    String? threadId,
    L10nKey? toast,
  }) async {
    final id = threadId ?? threadStore.activeThread?.id;
    if (id == null || id.isEmpty) return null;
    return guardNullable<T>(() async {
      final result = await fn(id);
      await reloadSteering(id, toast: toast);
      return result;
    }, id);
  }

  @override
  Future<bool> enqueueSteeringMessage(
    String rawText, {
    String lane = 'steer',
  }) async {
    final clean = rawText.trim();
    if (clean.isEmpty) return false;
    Future<bool> send(String tid) async {
      await gateway.enqueueSteering(threadId: tid, content: clean, lane: lane);
      return true;
    }

    return await _steeringOp(send, toast: L10nKey.toastSteeringQueued) ?? false;
  }

  Future<void> removeSteeringMessage(String steeringId) =>
      _steeringOp((_) => gateway.deleteSteering(steeringId));

  Future<void> promoteQueuedSteering(EngineSteeringMessage item) => _steeringOp(
    (_) => gateway.promoteSteering(item.id),
    threadId: item.threadId,
  );

  Future<EngineSteeringMessage?> pullSteeringMessageToComposer({
    String? steeringId,
  }) => _steeringOp(
    (tid) => gateway.takeSteeringMessage(tid, steeringId: steeringId),
  );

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
      dictatingActive: media.dictatingActive,
      liveVoiceActive: media.liveVoiceSessionId != null,
      liveVoiceConnecting: media.liveVoiceConnecting,
      speakingActive: media.speakingNodeId != null,
    );
    final state = plan.run
        ? await BistrePowerGuardHost.startAndroidAgentService(
            activeCount: plan.activeCount,
            holdLocks: plan.holdLocks,
            keepReady: plan.keepReady,
            needsMic: plan.needsMic,
            needsMediaPlayback: plan.needsMediaPlayback,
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
    await nonFatalVoid('android_fgs_sync', () async {
      session.powerStatus = await gateway.setAndroidPowerState(
        fgsActive: state.fgsActive,
        batteryUnrestricted: state.batteryUnrestricted,
      );
      notify(StoreMask.session);
    });
  }
}
