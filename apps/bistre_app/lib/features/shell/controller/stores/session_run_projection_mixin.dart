import 'package:flutter/foundation.dart' show ValueNotifier;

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

  bool hasAnyActiveOrPendingRun(DateTime now) {
    if (agentRuns.any((r) => r.isActive)) return true;
    _pruneExpiredPendingStarts(now);
    return _pendingRunStarts.isNotEmpty;
  }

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
      if (liveTurn.value?.threadId case final liveTid?) liveTid,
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
    agentRuns = <EngineAgentRun>[
      for (final r in agentRuns)
        if (r.threadId != threadId) r,
    ];
    backgroundTurns.remove(threadId);
    unreadDone.remove(threadId);
    toolActivitiesByThread.remove(threadId);
    pendingSteeringByThread.remove(threadId);
    if (liveTurn.value?.threadId == threadId) liveTurn.clear();
    if (hadPending || agentRuns.length != prevLen) _bumpRunProjection();
  }

  void disposeRunProjection() => runProjectionRevision.dispose();
}
