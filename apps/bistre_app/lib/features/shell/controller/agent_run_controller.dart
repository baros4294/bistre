import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../subagents/subagent_models.dart'
    show hasActiveThreadSubagentActivity;
import 'folio_controller.dart';

/// Manages live agent runs, streaming turn buffers, unread-done tracking,
/// interrupted run recovery, and subagent run loading.
class AgentRunController {
  AgentRunController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;

  bool applyRunsSnapshot(
    List<EngineAgentRun> active,
    List<EngineAgentRun> recent, {
    required int snapshotSeq,
    bool preserveStarted = false,
  }) {
    final activeChanged = _ses.applyAgentRunsSnapshot(
      active,
      recent,
      snapshotSeq: snapshotSeq,
      now: _folio.now(),
      preserveStarted: preserveStarted,
    );
    final activeTid = _ts.activeThread?.id;
    for (final tid in _ses.activeRunThreadIds()) {
      final run = _ses.activeRunForThread(tid);
      if (run != null) {
        _seedTurnBufferForRun(run, isActiveThread: tid == activeTid);
      }
    }
    return activeChanged;
  }

  void _seedTurnBufferForRun(
    EngineAgentRun run, {
    required bool isActiveThread,
    String? nodeIdOverride,
  }) {
    final tid = run.threadId;
    final nodeId = (nodeIdOverride != null && nodeIdOverride.isNotEmpty)
        ? nodeIdOverride
        : (run.rootNodeId ?? '');
    final startedAtMs = run.createdAtMs > 0
        ? run.createdAtMs
        : _folio.now().millisecondsSinceEpoch;
    if (isActiveThread) {
      final current = _folio.liveTurn.value;
      if (current != null && current.threadId == tid) return;
      final stored = _ses.backgroundTurns.remove(tid);
      _folio.liveTurn
        ..start(
          tid,
          stored != null && stored.nodeId.isNotEmpty ? stored.nodeId : nodeId,
          runStartedAtMs: stored?.runStartedAtMs ?? startedAtMs,
        )
        ..seed(
          text: stored != null && stored.text.isNotEmpty
              ? stored.text
              : run.partialTextBuffer,
          thinking: stored != null && stored.thinking.isNotEmpty
              ? stored.thinking
              : run.partialThinkingBuffer,
          thinkingStartedAtMs: stored?.thinkingStartedAtMs,
        );
      return;
    }
    if (_ses.backgroundTurns.containsKey(tid)) return;
    _ses.backgroundTurns[tid] = BackgroundTurnBuffer(
      threadId: tid,
      nodeId: nodeId,
      runStartedAtMs: startedAtMs,
      initialText: run.partialTextBuffer,
      initialThinking: run.partialThinkingBuffer,
    );
  }

  Future<void> refreshRunsAndPower({bool preserveStarted = false}) =>
      _folio.nonFatalVoid('runs_power_refresh', () async {
        final snapshotSeq = _ses.nextRunSnapshotSeq();
        final (activeRuns, recentRuns, power) = await (
          _gw.listAgentRuns(onlyActive: true),
          _gw.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
          _gw.powerGuardStatus(),
        ).wait;
        if (_ses.disposed) return;
        final activeChanged = applyRunsSnapshot(
          activeRuns,
          recentRuns,
          snapshotSeq: snapshotSeq,
          preserveStarted: preserveStarted,
        );
        _ses
          ..fullAgentRunsLoaded = true
          ..recentRunsStale = false
          ..powerStatus = power;
        _folio.notify(activeChanged ? StoreMask.run : StoreMask.session);
      });

  Future<void> resolveIndeterminateRun(
    String runId, {
    required bool confirmCompleted,
  }) => _folio.guardVoid(() async {
    await _gw.resolveIndeterminateRun(
      runId: runId,
      confirmCompleted: confirmCompleted,
    );
    await refreshRunsAndPower();
  });

  ThreadRunState threadRunState(String threadId) {
    final activeRun = _ses.activeRunForThread(threadId);
    if (activeRun != null) {
      final waiting =
          (_ses.toolActivitiesByThread[threadId]?.any(
                (e) => e.status == 'awaiting_approval',
              ) ??
              false) ||
          activeRun.status == EngineRunStatus.waitingApproval;
      return waiting ? ThreadRunState.awaitingApproval : ThreadRunState.running;
    }
    if (_ses.hasPendingRunStart(threadId, _folio.now())) {
      return ThreadRunState.running;
    }
    if (_ses.unreadDone.contains(threadId)) {
      return _latestRunOf(threadId)?.status == EngineRunStatus.failed
          ? ThreadRunState.failed
          : ThreadRunState.doneUnread;
    }
    return ThreadRunState.idle;
  }

  EngineAgentRun? _latestRunOf(String threadId) {
    EngineAgentRun? latest;
    for (final run in _ses.agentRuns) {
      if (run.threadId != threadId) continue;
      if (latest == null || run.updatedAtMs > latest.updatedAtMs) latest = run;
    }
    return latest;
  }

  EngineAgentRun? get interruptedRun {
    final tid = _ts.activeThread?.id;
    if (tid == null || _folio.isThreadStreaming(tid)) return null;
    final run = _latestRunOf(tid);
    if (run == null ||
        run.errorKey != 'diag.run.interrupted' ||
        _ses.dismissedInterruptions.contains(run.id)) {
      return null;
    }
    return run;
  }

  void dismissInterruptedRun() {
    final run = interruptedRun;
    if (run == null) return;
    _ses.dismissedInterruptions.add(run.id);
    _folio.notify(StoreMask.sessionComposer);
  }

  Future<void> retryInterruptedRun() async {
    final run = interruptedRun, lastUser = _folio.lastVisibleByRole('user');
    if (run == null || lastUser == null) return;
    dismissInterruptedRun();
    await _folio.guardVoid(
      () =>
          _gw.regenerateReply(threadId: run.threadId, userNodeId: lastUser.id),
    );
  }

  void onRunStarted(String threadId, String nodeId) {
    final nowMs = _folio.now().millisecondsSinceEpoch;
    final isNewRun = !_ses.hasActiveRunForThread(threadId);
    _ses.clearPendingRunStart(threadId);
    _ses.upsertStartedRun(threadId, nodeId, nowMs);
    _ses.unreadDone.remove(threadId);
    if (isNewRun) {
      final startedRunId = _ses.activeRunForThread(threadId)?.id;
      if (startedRunId != null && startedRunId.isNotEmpty) {
        _ses.initRunToolBucket(startedRunId);
      }
    }
    if (threadId == _ts.activeThread?.id) {
      _folio.liveTurn.start(threadId, nodeId);
    } else {
      _ses.backgroundTurns[threadId] = BackgroundTurnBuffer(
        threadId: threadId,
        nodeId: nodeId,
        runStartedAtMs: nowMs,
      );
    }
  }

  void onStepCommitted(EngineNode node) {
    if (node.role != 'assistant' ||
        !_ses.hasActiveRunForThread(node.threadId)) {
      return;
    }
    final live = _folio.liveTurn.value;
    if (live != null && live.threadId == node.threadId) {
      _folio.liveTurn.start(
        live.threadId,
        live.nodeId,
        runStartedAtMs: live.runStartedAtMs,
      );
    }
    _ses.backgroundTurns[node.threadId]?.clearBuffers();
  }

  void _appendTurnDelta(
    String threadId,
    String delta,
    String nodeId, {
    required bool thinking,
  }) {
    final isActive = _ts.activeThread?.id == threadId;
    if (_folio.liveTurn.value?.threadId != threadId &&
        !_ses.backgroundTurns.containsKey(threadId)) {
      final run = _ses.activeRunForThread(threadId);
      if (run == null) return;
      _seedTurnBufferForRun(
        run,
        isActiveThread: isActive,
        nodeIdOverride: nodeId,
      );
    }
    if (_folio.liveTurn.value?.threadId == threadId) {
      thinking
          ? _folio.liveTurn.appendThinking(threadId, delta, nodeId: nodeId)
          : _folio.liveTurn.appendText(threadId, delta, nodeId: nodeId);
      return;
    }
    final turn = _ses.backgroundTurns[threadId];
    if (turn == null ||
        (nodeId.isNotEmpty &&
            turn.nodeId.isNotEmpty &&
            turn.nodeId != nodeId)) {
      return;
    }
    thinking ? turn.appendThinking(delta) : turn.appendText(delta);
  }

  void onTextDelta(String threadId, String delta, String nodeId) =>
      _appendTurnDelta(threadId, delta, nodeId, thinking: false);

  void onThinkingDelta(String threadId, String delta, String nodeId) =>
      _appendTurnDelta(threadId, delta, nodeId, thinking: true);

  Future<void> markThreadViewed(String threadId, {int? historyRev}) =>
      _folio.nonFatalVoid('thread_viewed', () async {
        final rev = historyRev ?? await _gw.threadHistoryRev(threadId);
        await _gw.setKvMeta('thread.last_viewed_rev:$threadId', '$rev');
      });

  Future<void> restoreUnreadDone() async {
    final entries = await _folio.runNonFatal(
      'unread_restore',
      _gw.listUnreadDoneSummary,
      const <EngineUnreadDoneEntry>[],
    );
    if (_ses.disposed || entries.isEmpty) return;
    final activeId = _ts.activeThread?.id;
    var added = false;
    for (final entry in entries) {
      if (!entry.hasViewedRev || entry.threadId == activeId) continue;
      if (entry.latestRev > entry.lastViewedRev &&
          _ses.unreadDone.add(entry.threadId)) {
        added = true;
      }
    }
    if (added) _folio.notify(StoreMask.session | StoreMask.sidebarRun);
  }

  bool onRunFinished(
    String threadId,
    String nodeId, {
    required bool cancelled,
  }) {
    final now = _folio.now();
    final activeRun = _ses.activeRunForThread(threadId);
    final hadPending = _ses.hasPendingRunStart(threadId, now);
    final hadBuffer =
        _folio.liveTurn.value?.threadId == threadId ||
        _ses.backgroundTurns.containsKey(threadId);
    if (activeRun == null && !hadPending && !hadBuffer) return false;
    final expectedNodeId =
        activeRun?.rootNodeId ??
        (_folio.liveTurn.value?.threadId == threadId
            ? _folio.liveTurn.value?.nodeId
            : _ses.backgroundTurns[threadId]?.nodeId) ??
        '';
    if (nodeId.isNotEmpty &&
        expectedNodeId.isNotEmpty &&
        expectedNodeId != nodeId) {
      return false;
    }
    _ses.endLiveRun(threadId, now: now);
    if (threadId == _ts.activeThread?.id) {
      unawaited(markThreadViewed(threadId));
    } else if (!cancelled) {
      _ses.unreadDone.add(threadId);
    }
    return true;
  }

  Future<void> ensureAgentRunsLoaded() async {
    if (_ses.fullAgentRunsLoaded && !_ses.recentRunsStale) return;
    _ses
      ..fullAgentRunsLoaded = true
      ..recentRunsStale = false;
    await refreshRunsAndPower();
  }

  void maybeEnsureSubagentRunsLoaded({bool forceRefresh = false}) {
    if (_ses.disposed) return;
    if (forceRefresh) {
      _ses.fullAgentRunsLoaded = true;
      unawaited(refreshRunsAndPower());
      return;
    }
    if (!_ses.fullAgentRunsLoaded && hasActiveThreadSubagentActivity(_folio)) {
      unawaited(ensureAgentRunsLoaded());
    }
  }

  void swapLiveTurnFor(String? previousThreadId, String nextThreadId) {
    _folio.liveTurn.flush();
    final current = _folio.liveTurn.value;
    if (previousThreadId != null &&
        current != null &&
        current.threadId == previousThreadId &&
        _ses.hasActiveRunForThread(previousThreadId)) {
      _ses.backgroundTurns[previousThreadId] = BackgroundTurnBuffer(
        threadId: current.threadId,
        nodeId: current.nodeId,
        runStartedAtMs: current.runStartedAtMs,
        thinkingStartedAtMs: current.thinkingStartedAtMs,
        initialText: current.text,
        initialThinking: current.thinking,
      );
    }
    final activeRun = _ses.activeRunForThread(nextThreadId);
    if (activeRun == null) {
      if (current != null && current.threadId != nextThreadId) {
        _folio.liveTurn.clear();
      }
      return;
    }
    _seedTurnBufferForRun(activeRun, isActiveThread: true);
  }
}
