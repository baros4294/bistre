import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;

import '../../../../bridge/bistre_engine.dart';
import '../../../chat/timeline/tool_timeline_view.dart';
import '../folio_controller_models.dart';
import '../live_turn_notifier.dart';
import 'session_run_helpers.dart';

/// Mutable O(T) background-thread delta accumulator avoiding O(T^2) string
/// concatenation while streaming runs execute in non-active threads.
final class BackgroundTurnBuffer {
  BackgroundTurnBuffer({
    required this.threadId,
    required this.nodeId,
    this.runStartedAtMs,
    this.thinkingStartedAtMs,
    String initialText = '',
    String initialThinking = '',
  }) {
    if (initialText.isNotEmpty) _textBuf.write(initialText);
    if (initialThinking.isNotEmpty) _thinkingBuf.write(initialThinking);
  }

  final String threadId, nodeId;
  final int? runStartedAtMs;
  int? thinkingStartedAtMs;
  final _textBuf = StringBuffer(), _thinkingBuf = StringBuffer();

  String get text => _textBuf.toString();
  String get thinking => _thinkingBuf.toString();

  void appendText(String delta) {
    if (delta.isNotEmpty) _textBuf.write(delta);
  }

  void appendThinking(String delta) {
    if (delta.isEmpty) return;
    thinkingStartedAtMs ??= DateTime.now().millisecondsSinceEpoch;
    _thinkingBuf.write(delta);
  }

  void clearBuffers() {
    _textBuf.clear();
    _thinkingBuf.clear();
    thinkingStartedAtMs = null;
  }
}

/// Cohesive projection for active/recent agent runs, pending run starts,
/// background turns, tool activities, approvals, and steering queues.
mixin SessionRunProjectionMixin {
  LiveTurnNotifier get liveTurn;
  FolioChatActionState get chatState;
  String? get activeThreadId;
  bool get disposed;
  Duration get pendingRunStartTimeout;
  int get maxResolvedApprovals;
  void clearBackoffFor(String? threadId);

  int _runProjectionSeq = 0;
  List<EngineAgentRun> agentRuns = const <EngineAgentRun>[];
  bool fullAgentRunsLoaded = false;
  final Set<String> resolvedApprovalKeys = <String>{};
  final Set<String> unreadDone = <String>{};
  final Map<String, BackgroundTurnBuffer> backgroundTurns =
      <String, BackgroundTurnBuffer>{};
  final Map<String, List<ToolActivityEntry>> toolActivitiesByThread =
      <String, List<ToolActivityEntry>>{};
  final Map<String, List<ToolActivityEntry>> _hydratedRunStepsByRunId =
      <String, List<ToolActivityEntry>>{};
  final Map<String, List<ToolActivityEntry>> _liveToolActivitiesByRunId =
      <String, List<ToolActivityEntry>>{};
  final Map<String, Future<List<ToolActivityEntry>>> _inFlightRunStepFetches =
      <String, Future<List<ToolActivityEntry>>>{};
  int maxCachedRunStepRuns = kMaxCachedRunStepRuns;
  final Set<String> dismissedInterruptions = <String>{};
  final Map<String, List<EngineSteeringMessage>> pendingSteeringByThread =
      <String, List<EngineSteeringMessage>>{};
  final Map<String, ({int generation, DateTime requestedAt})>
  _pendingRunStarts = <String, ({int generation, DateTime requestedAt})>{};

  /// Narrow listenable fired only when active/pending run membership changes.
  final ValueNotifier<int> runProjectionRevision = ValueNotifier<int>(0);

  void _bumpRunProjection() {
    if (!disposed) runProjectionRevision.value++;
  }

  int nextRunSnapshotSeq() => ++_runProjectionSeq;

  int beginPendingRunStart(String threadId, DateTime now) {
    final gen = ++_runProjectionSeq;
    _pendingRunStarts[threadId] = (generation: gen, requestedAt: now);
    _bumpRunProjection();
    return gen;
  }

  bool clearPendingRunStart(String threadId, {int? generation}) {
    final existing = _pendingRunStarts[threadId];
    if (existing == null ||
        (generation != null && existing.generation != generation)) {
      return false;
    }
    _pendingRunStarts.remove(threadId);
    _bumpRunProjection();
    return true;
  }

  bool _pruneExpiredPendingStarts(DateTime now) {
    var removed = false;
    _pendingRunStarts.removeWhere((_, token) {
      final expired =
          now.difference(token.requestedAt) >= pendingRunStartTimeout;
      if (expired) removed = true;
      return expired;
    });
    return removed;
  }

  bool hasPendingRunStart(String threadId, DateTime now) {
    final token = _pendingRunStarts[threadId];
    if (token == null) return false;
    if (now.difference(token.requestedAt) >= pendingRunStartTimeout) {
      _pendingRunStarts.remove(threadId);
      return false;
    }
    return true;
  }

  Set<String> pendingStartThreadIds(DateTime now) {
    _pruneExpiredPendingStarts(now);
    return _pendingRunStarts.keys.toSet();
  }

  EngineAgentRun? activeRunForThread(String threadId) =>
      selectActiveRunForThread(agentRuns, threadId);

  bool hasActiveRunForThread(String threadId) => agentRuns.any(
    (r) => r.threadId == threadId && r.isActive && !r.isSubagent,
  );

  Set<String> activeRunThreadIds() => <String>{
    for (final r in agentRuns)
      if (r.isActive && !r.isSubagent) r.threadId,
  };

  bool isThreadActiveOrPending(String threadId, DateTime now) =>
      hasActiveRunForThread(threadId) || hasPendingRunStart(threadId, now);

  String _activeRunSignature(DateTime now) {
    final parts = <String>[
      for (final r in agentRuns)
        if (r.isActive)
          '${r.threadId}:${r.id}:${r.status.wireValue}:${r.rootNodeId ?? ''}',
      for (final tid in pendingStartThreadIds(now)) 'pending:$tid',
    ]..sort();
    return parts.join('|');
  }

  /// Replaces the Rust run projection atomically, reconciling pending-start
  /// tokens and cleaning up buffers for threads whose runs have ended.
  bool applyAgentRunsSnapshot(
    List<EngineAgentRun> active,
    List<EngineAgentRun> recent, {
    required int snapshotSeq,
    required DateTime now,
    bool preserveStarted = false,
  }) {
    final prevActiveSig = _activeRunSignature(now);
    final prevActiveThreads = activeRunThreadIds();
    final merged = mergeAgentRuns(active, recent);
    if (preserveStarted) {
      final mergedActive = <String>{
        for (final r in merged)
          if (r.isActive && !r.isSubagent) r.threadId,
      };
      for (final r in agentRuns) {
        if (r.isActive &&
            r.id.startsWith('live:') &&
            !mergedActive.contains(r.threadId)) {
          merged.insert(0, r);
        }
      }
    }
    agentRuns = merged;
    final nextActiveThreads = activeRunThreadIds();
    _pruneExpiredPendingStarts(now);
    _pendingRunStarts.removeWhere(
      (tid, token) =>
          nextActiveThreads.contains(tid) || token.generation < snapshotSeq,
    );
    for (final tid in <String>{
      ...prevActiveThreads,
      ...backgroundTurns.keys,
      ?liveTurn.value?.threadId,
    }) {
      if (!nextActiveThreads.contains(tid)) _cleanupEndedRun(tid, now: now);
    }
    final changed = _activeRunSignature(now) != prevActiveSig;
    if (changed) _bumpRunProjection();
    return changed;
  }

  void upsertStartedRun(String threadId, String nodeId, int nowMs) {
    final existing = activeRunForThread(threadId);
    if (existing != null) {
      if (nodeId.isEmpty || existing.rootNodeId == nodeId) return;
      agentRuns = <EngineAgentRun>[
        for (final r in agentRuns)
          if (r.id == existing.id)
            EngineAgentRun(
              id: r.id,
              threadId: r.threadId,
              parentRunId: r.parentRunId,
              rootNodeId: nodeId,
              mode: r.mode,
              status: r.status,
              stepIndex: r.stepIndex,
              maxSteps: r.maxSteps,
              unattendedPolicy: r.unattendedPolicy,
              worktreePath: r.worktreePath,
              retryAfterMs: r.retryAfterMs,
              lastHeartbeatMs: nowMs,
              costMicros: r.costMicros,
              errorKey: r.errorKey,
              partialTextBuffer: r.partialTextBuffer,
              partialThinkingBuffer: r.partialThinkingBuffer,
              spawnDepth: r.spawnDepth,
              subRunId: r.subRunId,
              worktreeOwner: r.worktreeOwner,
              heldBy: r.heldBy,
              stopReason: r.stopReason,
              createdAtMs: r.createdAtMs,
              updatedAtMs: nowMs,
            )
          else
            r,
      ];
      _bumpRunProjection();
      return;
    }
    agentRuns = <EngineAgentRun>[
      EngineAgentRun(
        id: 'live:$threadId:$nodeId',
        threadId: threadId,
        rootNodeId: nodeId,
        mode: 'act',
        status: EngineRunStatus.running,
        stepIndex: 0,
        maxSteps: 0,
        unattendedPolicy: 'pause_and_notify',
        lastHeartbeatMs: nowMs,
        costMicros: 0,
        createdAtMs: nowMs,
        updatedAtMs: nowMs,
      ),
      ...agentRuns,
    ];
    _bumpRunProjection();
  }

  bool isSubagentRun(String runId) => isSubagentRunId(runId, agentRuns);

  void _cleanupEndedRun(String threadId, {DateTime? now}) {
    backgroundTurns.remove(threadId);
    clearBackoffFor(threadId);
    markThreadApprovalsResolved(threadId);
    if (liveTurn.value?.threadId == threadId) liveTurn.clear();
    trimToolActivities(touchedThreadId: threadId, now: now);
  }

  void endLiveRun(String threadId, {DateTime? now}) {
    final hadPending = _pendingRunStarts.remove(threadId) != null;
    final prevLen = agentRuns.length;
    agentRuns = <EngineAgentRun>[
      for (final r in agentRuns)
        if (!(r.threadId == threadId && r.isActive && !r.isSubagent)) r,
    ];
    _cleanupEndedRun(threadId, now: now);
    if (hadPending || agentRuns.length != prevLen) _bumpRunProjection();
  }

  static String _approvalKey(String runId, String callId) => '$runId:$callId';

  bool _hasUnresolvedApproval(List<ToolActivityEntry> entries) => entries.any(
    (e) =>
        e.status == 'awaiting_approval' &&
        !resolvedApprovalKeys.contains(_approvalKey(e.runId, e.id)),
  );

  void trimToolActivities({String? touchedThreadId, DateTime? now}) {
    if (touchedThreadId != null) {
      final moved = toolActivitiesByThread.remove(touchedThreadId);
      if (moved != null) toolActivitiesByThread[touchedThreadId] = moved;
    }
    final ts = now ?? DateTime.now();
    final evictable = <String>[
      for (final e in toolActivitiesByThread.entries)
        if (e.key != activeThreadId &&
            !isThreadActiveOrPending(e.key, ts) &&
            !_hasUnresolvedApproval(e.value))
          e.key,
    ];
    final excess = evictable.length - kMaxRetainedToolActivityThreads;
    for (var i = 0; i < excess; i++) {
      toolActivitiesByThread.remove(evictable[i]);
    }
  }

  bool isRunActive(String runId) =>
      runId.isNotEmpty && agentRuns.any((r) => r.id == runId && r.isActive);

  String? latestRunIdForThread(String threadId) {
    EngineAgentRun? latest;
    for (final run in agentRuns) {
      if (run.threadId != threadId || run.isSubagent) continue;
      if (latest == null || run.updatedAtMs > latest.updatedAtMs) latest = run;
    }
    return latest?.id;
  }

  bool hasCachedRunSteps(String runId) =>
      _hydratedRunStepsByRunId.containsKey(runId);

  bool hasLiveRunSteps(String runId) =>
      _liveToolActivitiesByRunId[runId]?.isNotEmpty ?? false;

  int get cachedRunStepRunCount => _hydratedRunStepsByRunId.length;

  @visibleForTesting
  int get liveToolActivityRunCount => _liveToolActivitiesByRunId.length;

  /// Trims cached run steps and tool activities for all runs and threads
  /// outside the active thread, active/pending runs, or unresolved approvals.
  void trimIdleRunCaches({DateTime? now}) {
    final ts = now ?? DateTime.now();
    final activeTid = activeThreadId;
    toolActivitiesByThread.removeWhere(
      (tid, entries) =>
          tid != activeTid &&
          !isThreadActiveOrPending(tid, ts) &&
          !_hasUnresolvedApproval(entries),
    );
    final retainedRunIds = <String>{
      for (final r in agentRuns)
        if (r.isActive || (activeTid != null && r.threadId == activeTid)) r.id,
    };
    bool shouldRemoveRun(String runId, List<ToolActivityEntry> entries) {
      if (retainedRunIds.contains(runId) || isRunActive(runId)) return false;
      if (_hasUnresolvedApproval(entries)) return false;
      if (activeTid != null && entries.any((e) => e.threadId == activeTid)) {
        return false;
      }
      return true;
    }

    _hydratedRunStepsByRunId.removeWhere(shouldRemoveRun);
    _liveToolActivitiesByRunId.removeWhere(shouldRemoveRun);
  }

  void _evictRunMapExcess(Map<String, List<ToolActivityEntry>> map) {
    final limit = maxCachedRunStepRuns < 1 ? 1 : maxCachedRunStepRuns;
    while (map.length > limit) {
      String? victim;
      for (final id in map.keys) {
        if (!isRunActive(id)) {
          victim = id;
          break;
        }
      }
      map.remove(victim ?? map.keys.first);
    }
  }

  void initRunToolBucket(String runId) {
    if (runId.isEmpty) return;
    final existing = _liveToolActivitiesByRunId.remove(runId);
    _liveToolActivitiesByRunId[runId] = existing ?? <ToolActivityEntry>[];
    _evictRunMapExcess(_liveToolActivitiesByRunId);
  }

  bool recordLiveToolActivity(ToolActivityEntry capped) {
    var updatedExisting = false;
    if (capped.runId.isNotEmpty) {
      final runList = List<ToolActivityEntry>.of(
        _liveToolActivitiesByRunId.remove(capped.runId) ??
            const <ToolActivityEntry>[],
      );
      final runIdx = runList.indexWhere((e) => e.id == capped.id);
      if (runIdx >= 0) {
        runList[runIdx] = capped;
        updatedExisting = true;
      } else {
        runList.add(capped);
        if (runList.length > kMaxToolActivitiesPerThread) runList.removeAt(0);
      }
      _liveToolActivitiesByRunId[capped.runId] = runList;
      _evictRunMapExcess(_liveToolActivitiesByRunId);
    }
    final list = List<ToolActivityEntry>.of(
      toolActivitiesByThread.remove(capped.threadId) ??
          const <ToolActivityEntry>[],
    );
    final idx = list.indexWhere(
      (e) => e.id == capped.id && e.runId == capped.runId,
    );
    if (idx >= 0) {
      list[idx] = capped;
      updatedExisting = true;
    } else {
      list.add(capped);
      if (list.length > kMaxToolActivitiesPerThread) list.removeAt(0);
    }
    toolActivitiesByThread[capped.threadId] = list;
    return updatedExisting;
  }

  void putHydratedRunSteps(String runId, List<ToolActivityEntry> entries) {
    if (runId.isEmpty) return;
    final bounded = entries.length > kMaxToolActivitiesPerThread
        ? entries.sublist(entries.length - kMaxToolActivitiesPerThread)
        : entries;
    _hydratedRunStepsByRunId.remove(runId);
    _hydratedRunStepsByRunId[runId] = List<ToolActivityEntry>.unmodifiable(
      bounded,
    );
    _evictRunMapExcess(_hydratedRunStepsByRunId);
  }

  List<ToolActivityEntry> toolActivitiesForRun(String runId) {
    if (runId.isEmpty) return const <ToolActivityEntry>[];
    final persisted = _hydratedRunStepsByRunId.remove(runId);
    if (persisted != null) _hydratedRunStepsByRunId[runId] = persisted;
    return mergeRunStepActivities(
      persisted,
      _liveToolActivitiesByRunId[runId],
      runIsActive: isRunActive(runId),
    );
  }

  Future<List<ToolActivityEntry>> hydrateRunSteps(
    String runId,
    Future<List<EngineRunStep>> Function(String runId) fetch, {
    String threadId = '',
    bool forceRefresh = false,
    void Function(Object error)? onError,
    void Function()? onUpdated,
  }) {
    if (runId.isEmpty || runId.startsWith('live:')) {
      return Future<List<ToolActivityEntry>>.value(toolActivitiesForRun(runId));
    }
    if (!forceRefresh && hasCachedRunSteps(runId)) {
      return Future<List<ToolActivityEntry>>.value(toolActivitiesForRun(runId));
    }
    if (!forceRefresh) {
      final inFlight = _inFlightRunStepFetches[runId];
      if (inFlight != null) return inFlight;
    }
    Future<List<ToolActivityEntry>>? task;
    task = (() async {
      try {
        final rawSteps = await fetch(runId);
        if (disposed) return const <ToolActivityEntry>[];
        final mapped = <ToolActivityEntry>[
          for (final step in rawSteps)
            if (step.isToolStep)
              toolActivityFromRunStep(step, threadId: threadId),
        ];
        putHydratedRunSteps(runId, mapped);
        if (!isRunActive(runId)) _liveToolActivitiesByRunId.remove(runId);
        onUpdated?.call();
        return toolActivitiesForRun(runId);
      } catch (e) {
        onError?.call(e);
        return toolActivitiesForRun(runId);
      } finally {
        if (identical(_inFlightRunStepFetches[runId], task)) {
          _inFlightRunStepFetches.removeWhere(
            (id, pending) => id == runId && identical(pending, task),
          );
        }
      }
    })();
    _inFlightRunStepFetches[runId] = task;
    return task;
  }

  void markApprovalResolved(String runId, String callId) {
    if (callId.isEmpty) return;
    final key = _approvalKey(runId, callId);
    if (resolvedApprovalKeys.add(key) &&
        resolvedApprovalKeys.length > maxResolvedApprovals) {
      resolvedApprovalKeys.remove(resolvedApprovalKeys.first);
    }
  }

  bool isToolActivityTerminal(String threadId, String runId, String callId) =>
      resolvedApprovalKeys.contains(_approvalKey(runId, callId)) ||
      isToolActivityEntryTerminal(
        toolActivitiesByThread[threadId],
        runId,
        callId,
      );

  void markThreadApprovalsResolved(String threadId) {
    for (final r
        in toolActivitiesByThread[threadId] ?? const <ToolActivityEntry>[]) {
      if (r.status == 'awaiting_approval') markApprovalResolved(r.runId, r.id);
    }
  }

  List<EngineSteeringMessage> pendingSteeringFor(String? threadId) =>
      threadId == null
      ? const <EngineSteeringMessage>[]
      : (pendingSteeringByThread[threadId] ?? const <EngineSteeringMessage>[]);

  void setPendingSteeringFor(
    String threadId,
    List<EngineSteeringMessage> items,
  ) {
    if (items.isEmpty) {
      pendingSteeringByThread.remove(threadId);
    } else {
      pendingSteeringByThread[threadId] = items;
    }
  }

  List<String> activeThreadIdsIn(Iterable<String> candidateIds, DateTime now) =>
      findActiveThreadIdsIn(
        candidateIds,
        pendingStartThreadIds(now),
        agentRuns,
        chatState.backgroundTasks,
      );

  void clearRunProjectionForThread(String threadId) {
    markThreadApprovalsResolved(threadId);
    final hadPending = _pendingRunStarts.remove(threadId) != null;
    final prevLen = agentRuns.length;
    final removedRunIds = <String>{
      for (final r in agentRuns)
        if (r.threadId == threadId) r.id,
    };
    agentRuns = <EngineAgentRun>[
      for (final r in agentRuns)
        if (r.threadId != threadId) r,
    ];
    for (final runId in removedRunIds) {
      _hydratedRunStepsByRunId.remove(runId);
      _liveToolActivitiesByRunId.remove(runId);
    }
    _inFlightRunStepFetches.removeWhere((id, _) => removedRunIds.contains(id));
    backgroundTurns.remove(threadId);
    unreadDone.remove(threadId);
    toolActivitiesByThread.remove(threadId);
    pendingSteeringByThread.remove(threadId);
    if (liveTurn.value?.threadId == threadId) liveTurn.clear();
    if (hadPending || agentRuns.length != prevLen) _bumpRunProjection();
  }

  void disposeRunProjection() => runProjectionRevision.dispose();
}
