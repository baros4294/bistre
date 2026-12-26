import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import '../../../platform/android_host_contract.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_models.dart';
import 'live_turn_notifier.dart';
import 'shell_state_adapter.dart';
import 'stores/session_run_helpers.dart';
import 'ui_display_prefs.dart';

export 'stores/session_run_helpers.dart' show approvalSummary;

/// Mutable O(T) background-thread delta accumulator (avoids O(T^2) string concatenation
/// while streaming runs execute in non-active threads).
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

/// Per-thread retry backoff state.
final class ThreadBackoffState {
  const ThreadBackoffState({this.retryAt, this.attempt, this.reasonDetail});

  final DateTime? retryAt;
  final int? attempt;
  final String? reasonDetail;
}

/// Per-thread (or global pre-boot) diagnostic banner state.
final class ThreadDiagnosticState {
  const ThreadDiagnosticState({required this.key, this.detail, this.reason});

  final String key;
  final String? detail, reason;
}

/// Standalone store for engine boot lifecycle, active runs, live streaming,
/// per-thread backoff/retry/diagnostics/steering, IPC watermarks, power guard, and crash reporting.
class SessionStore extends ChangeNotifier {
  SessionStore({
    String? pendingCrashReport,
    required bool Function() shouldPace,
    ShellStateAdapter? shellState,
  }) : pendingCrashReport = pendingCrashReport,
       _ownsShellState = shellState == null,
       shellState = shellState ?? ShellStateAdapter(),
       liveTurn = LiveTurnNotifier()..shouldPace = shouldPace;

  final bool _ownsShellState;
  final ShellStateAdapter shellState;

  static ToolActivityEntry entryFromApproval(
    ToolApprovalRequestedEvent event,
    String summary,
  ) => ToolActivityEntry(
    id: event.callId,
    toolName: event.toolName,
    summary: summary,
    status: 'awaiting_approval',
    argumentsJson: event.argumentsJson,
    riskTier: event.riskTier,
    outputText: event.argumentsJson,
    threadId: event.threadId,
    runId: event.runId,
    allowlistPrefix: event.allowlistPrefix,
  );

  static ToolActivityEntry entryFromExecution(
    ToolExecutionUpdatedEvent event,
  ) => ToolActivityEntry(
    id: event.callId,
    toolName: event.toolName,
    summary: event.summary,
    status: event.status,
    argumentsJson: event.argumentsJson,
    riskTier: event.riskTier,
    outputText: event.outputText,
    diffText: event.diffText,
    checkpointId: event.checkpointId,
    durationMs: event.durationMs,
    threadId: event.threadId,
    runId: event.runId,
  );

  void upsertBackgroundTask(EngineBackgroundTask task) {
    chatState.backgroundTasks = <EngineBackgroundTask>[
      task,
      for (final t in chatState.backgroundTasks)
        if (t.id != task.id) t,
    ];
  }

  void applyGoalUpdate(GoalUpdatedEvent event) {
    chatState.goal = event.objective.trim().isEmpty
        ? null
        : EngineThreadGoal(
            objective: event.objective,
            completed: event.completed,
            summary: event.summary,
            verification: event.verification,
            status: event.status,
            checkCount: event.checkCount,
            maxChecks: event.maxChecks,
          );
  }

  static Future<EngineBootSnapshot> loadBootPayload({
    required BistreEngineGateway gateway,
    required EngineHealth initialHealth,
    required int nodeWindowLimit,
    required void Function(Object error) onSnapshotFallback,
  }) async {
    try {
      final snap = await gateway.loadBootSnapshot(
        nodeWindowLimit: nodeWindowLimit,
      );
      if (snap != null) return snap;
    } catch (e) {
      onSnapshotFallback(e);
    }
    final (
      settings,
      providers,
      assistants,
      threads,
      rawUiPrefs,
      rawModels,
    ) = await (
      gateway.loadSettings(),
      gateway.listProviders(),
      gateway.listAssistants(),
      gateway.listThreadsPage(limit: 20, offset: 0),
      gateway.getKvMeta(kUiPrefsKvKey),
      gateway.getKvMeta('settings.default_models'),
    ).wait;
    final uiMap = tryDecodeJsonMap(rawUiPrefs, onSnapshotFallback);
    final modelsMap = tryDecodeJsonMap(rawModels, onSnapshotFallback);
    return EngineBootSnapshot(
      health: initialHealth,
      settings: settings,
      providers: providers,
      assistants: assistants,
      threads: threads,
      uiPrefs: uiMap != null
          ? UiDisplayPrefs.fromJson(uiMap)
          : const UiDisplayPrefs(),
      uiSidebarTab: uiMap?['sidebarTab'] as String?,
      defaultModels: modelsMap != null
          ? DefaultModelsConfig.fromJson(modelsMap)
          : const DefaultModelsConfig(),
    );
  }

  static const int kMaxEventResubscribes = 3, kAgentRunsPageLimit = 30;
  static const int kMaxResolvedApprovals = 512;
  static const Duration kDeferredOtaCheckDelay = Duration(seconds: 15);
  static const Duration kDeferredSecondaryMetadataDelay = Duration(seconds: 12);
  static const Duration kPostBootIdleReclaimDelay = Duration(seconds: 3);
  static const Duration kPendingRunStartTimeout = Duration(seconds: 15);

  static final RegExp _reRetryMs = RegExp(r'retry_in_ms=(\d+)');
  static final RegExp _reReason = RegExp(r'reason=([^;]+)');
  static final RegExp _reAttempt = RegExp(r'(?:^|;)attempt=(\d+)');

  BootState bootState = BootState.loading;
  String? bootDataDir, pendingCrashReport;
  String? get activeThreadId => shellState.current.activeThreadId;
  set activeThreadId(String? id) {
    if (shellState.current.activeThreadId == id) return;
    shellState.setActiveThread(id);
  }

  EngineHealth? health;
  bool lowMemoryMode = false, safeMode = false, postBootDeferred = false;
  bool contextUsageDeferred = false, secondaryMetadataLoaded = false;
  int? engineInitMs, bootSnapshotMs, threadActivateMs, bootEventCursor;
  bool disposed = false,
      engineShutDown = false,
      eventStreamDisconnected = false;
  Future<void>? engineShutdownFuture, secondaryMetadataFuture;
  int eventResubscribesLeft = kMaxEventResubscribes;
  StreamSubscription<BistreEvent>? eventSub;
  Timer? eventReconnectTimer,
      otaAutoCheckTimer,
      secondaryMetadataTimer,
      postBootIdleReclaimTimer;

  /// Monotonic IPC event watermark per daemon epoch.
  int? daemonEpoch;
  int lastAppliedEventSeq = -1;
  final Set<String> resolvedApprovalKeys = <String>{};

  final pendingHostHandoffs = <HostHandoff>[];
  final seenHostHandoffIds = <String>{};
  int localHostHandoffSeq = 0;
  bool workspaceConfigHydrated = false;
  void Function()? onFocusComposerRequested;
  AndroidPendingPickerResult? lastRecoveredPickerResult;
  int lastAndroidVoiceFlags = 0;
  final Set<String> _backoffThreadIds = <String>{};
  final pendingSteeringByThread = <String, List<EngineSteeringMessage>>{};

  final unreadDone = <String>{};
  final backgroundTurns = <String, BackgroundTurnBuffer>{};
  final toolActivitiesByThread = <String, List<ToolActivityEntry>>{};
  final dismissedInterruptions = <String>{};
  final _pendingRunStarts =
      <String, ({int generation, DateTime requestedAt})>{};
  int _runProjectionSeq = 0;

  List<EngineAgentRun> agentRuns = const <EngineAgentRun>[];
  bool fullAgentRunsLoaded = false;
  EnginePowerGuardStatus powerStatus = const EnginePowerGuardStatus();

  final FolioChatActionState chatState = FolioChatActionState();
  final LiveTurnNotifier liveTurn;

  /// Narrow notifier for feed-relevant session state (streaming, tool activities, exclusions).
  final ValueNotifier<int> feedRevision = ValueNotifier<int>(0);

  /// Narrow notifier for sidebar run-badge state (streaming / unread-done indicators).
  final ValueNotifier<int> sidebarRunRevision = ValueNotifier<int>(0);

  /// Narrow notifier for composer-relevant session state (streaming, backoff, diagnostics, steering).
  final ValueNotifier<int> composerRevision = ValueNotifier<int>(0);

  /// Narrow notifier for settings-scoped diagnostic banner changes.
  final ValueNotifier<int> settingsDiagnosticRevision = ValueNotifier<int>(0);

  /// Scoped revision notifier for subagent transcript/mailbox updates (`subRunId == null` means wildcard resync).
  final ValueNotifier<({String? subRunId, int rev})>
  subagentTranscriptRevision = ValueNotifier((subRunId: null, rev: 0));
  int _subagentRev = 0;

  // ---: Monotonic Event Watermark & Dead-Approval Guard ---

  /// Returns false for stale/duplicate sequenced events within the same daemon epoch.
  bool acceptEventWatermark(BistreEvent event) {
    final epoch = event.daemonEpoch;
    if (epoch != null && epoch != daemonEpoch) {
      daemonEpoch = epoch;
      lastAppliedEventSeq = -1;
      resolvedApprovalKeys.clear();
    }
    final seq = event.eventSeq;
    if (seq != null) {
      if (seq <= lastAppliedEventSeq) return false;
      lastAppliedEventSeq = seq;
    }
    return true;
  }

  void clearDisconnectDiagnostic() {
    final key = shellState.current.banner.activeDiagnostic?.key;
    if (key == 'diag.daemon.disconnected' || key == 'diag.daemon.unavailable') {
      shellState.clearDiagnostic(scope: 'global');
    }
  }

  void markEventStreamDisconnected(String key, {String? detail}) {
    eventStreamDisconnected = true;
    setDiagnosticFor(
      null,
      key == 'diag.runtime.not_initialized' ? 'diag.daemon.disconnected' : key,
      detail: detail,
    );
  }

  void markEventStreamRestored() {
    eventStreamDisconnected = false;
    eventResubscribesLeft = kMaxEventResubscribes;
    clearDisconnectDiagnostic();
    bumpSubagentTranscriptRevision();
  }

  void applyDiagnosticEvent(
    DiagnosticRaisedEvent event,
    String? activeTid,
    String? Function(String?) extractReason,
  ) {
    if (event.key == 'diag.daemon.disconnected') {
      markEventStreamDisconnected(event.key, detail: event.detailCode);
      return;
    }
    final targetTid = (event.threadId != null && event.threadId!.isNotEmpty)
        ? event.threadId
        : activeTid;
    if (event.key == 'diag.run.backoff_waiting') {
      recordBackoffFromDetail(targetTid, event.detailCode);
      return;
    }
    setDiagnosticFor(
      targetTid,
      event.key,
      detail: event.detailCode,
      reason: extractReason(event.detailCode),
    );
    if (targetTid == activeTid)
      chatState.lastDiagnosticDetail = event.detailCode;
  }

  static List<EngineAgentRun> mergeActiveAndRecentRuns(
    List<EngineAgentRun> active,
    List<EngineAgentRun> recent,
  ) => mergeAgentRuns(active, recent);

  int nextRunSnapshotSeq() => ++_runProjectionSeq;

  int beginPendingRunStart(String threadId, DateTime now) {
    final gen = ++_runProjectionSeq;
    _pendingRunStarts[threadId] = (generation: gen, requestedAt: now);
    return gen;
  }

  bool clearPendingRunStart(String threadId, {int? generation}) {
    final existing = _pendingRunStarts[threadId];
    if (existing == null ||
        (generation != null && existing.generation != generation)) {
      return false;
    }
    _pendingRunStarts.remove(threadId);
    return true;
  }

  bool _pruneExpiredPendingStarts(DateTime now) {
    var removed = false;
    _pendingRunStarts.removeWhere((_, token) {
      final expired =
          now.difference(token.requestedAt) >= kPendingRunStartTimeout;
      if (expired) removed = true;
      return expired;
    });
    return removed;
  }

  bool hasPendingRunStart(String threadId, DateTime now) {
    final token = _pendingRunStarts[threadId];
    if (token == null) return false;
    if (now.difference(token.requestedAt) >= kPendingRunStartTimeout) {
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

  /// Replaces the Rust run projection atomically, reconciling pending-start
  /// tokens and cleaning up buffers for threads whose runs have ended.
  /// Returns true when the active or pending run set/status changed.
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
      final mergedActiveThreads = <String>{
        for (final r in merged)
          if (r.isActive && !r.isSubagent) r.threadId,
      };
      for (final r in agentRuns) {
        if (r.isActive &&
            r.id.startsWith('live:') &&
            !mergedActiveThreads.contains(r.threadId)) {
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
    for (final tid in prevActiveThreads) {
      if (!nextActiveThreads.contains(tid)) _cleanupEndedRun(tid, now: now);
    }
    for (final tid in backgroundTurns.keys.toList()) {
      if (!nextActiveThreads.contains(tid)) _cleanupEndedRun(tid, now: now);
    }
    final liveTid = liveTurn.value?.threadId;
    if (liveTid != null && !nextActiveThreads.contains(liveTid)) {
      _cleanupEndedRun(liveTid, now: now);
    }
    return _activeRunSignature(now) != prevActiveSig;
  }

  String _activeRunSignature(DateTime now) {
    final parts = <String>[
      for (final r in agentRuns)
        if (r.isActive)
          '${r.threadId}:${r.id}:${r.status}:${r.rootNodeId ?? ''}',
      for (final tid in pendingStartThreadIds(now)) 'pending:$tid',
    ]..sort();
    return parts.join('|');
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
      return;
    }
    agentRuns = <EngineAgentRun>[
      EngineAgentRun(
        id: 'live:$threadId:$nodeId',
        threadId: threadId,
        rootNodeId: nodeId,
        mode: 'act',
        status: 'running',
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
    _pendingRunStarts.remove(threadId);
    agentRuns = <EngineAgentRun>[
      for (final r in agentRuns)
        if (!(r.threadId == threadId && r.isActive && !r.isSubagent)) r,
    ];
    _cleanupEndedRun(threadId, now: now);
  }

  bool _hasUnresolvedApproval(List<ToolActivityEntry> entries) => entries.any(
    (e) =>
        e.status == 'awaiting_approval' &&
        !resolvedApprovalKeys.contains(_approvalKey(e.runId, e.id)),
  );

  /// Keeps the active thread, active/pending runs, unresolved approvals, and an LRU tail.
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

  static String _approvalKey(String runId, String callId) => '$runId:$callId';

  void markApprovalResolved(String runId, String callId) {
    if (callId.isEmpty) return;
    final key = _approvalKey(runId, callId);
    if (resolvedApprovalKeys.add(key) &&
        resolvedApprovalKeys.length > kMaxResolvedApprovals) {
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

  // ---: Per-Thread Backoff, Diagnostics & Steering Isolation (Rust-backed) ---

  static ThreadBackoffState _toBackoffState(ShellBackoff b) =>
      ThreadBackoffState(
        retryAt: b.retryAtMs == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(b.retryAtMs!),
        attempt: b.attempt,
        reasonDetail: b.reasonDetail,
      );

  static ThreadDiagnosticState _toDiagState(ShellDiagnostic d) =>
      ThreadDiagnosticState(key: d.key, detail: d.detail, reason: d.reason);

  ThreadBackoffState? backoffFor(String? threadId) {
    if (threadId == null || !_backoffThreadIds.contains(threadId)) return null;
    if (threadId == activeThreadId) {
      final b = shellState.current.banner.activeBackoff;
      return b == null ? null : _toBackoffState(b);
    }
    return const ThreadBackoffState();
  }

  DateTime? get backoffRetryAt => backoffFor(activeThreadId)?.retryAt;
  int? get backoffAttempt => backoffFor(activeThreadId)?.attempt;
  String? get retryReasonDetail => backoffFor(activeThreadId)?.reasonDetail;

  void clearBackoffFor(String? threadId) {
    if (threadId == null) return;
    _backoffThreadIds.remove(threadId);
    shellState.clearBackoff(threadId);
  }

  void recordBackoffFromDetail(String? threadId, String? rawDetail) {
    if (threadId == null || threadId.isEmpty) return;
    final raw = rawDetail ?? '';
    final ms = int.tryParse(_reRetryMs.firstMatch(raw)?.group(1) ?? '');
    if (ms == null) {
      clearBackoffFor(threadId);
      return;
    }
    _backoffThreadIds.add(threadId);
    shellState.setBackoff(
      threadId: threadId,
      retryAtMs: DateTime.now()
          .add(Duration(milliseconds: ms))
          .millisecondsSinceEpoch,
      attempt: int.tryParse(_reAttempt.firstMatch(raw)?.group(1) ?? ''),
      reasonDetail: _reReason.firstMatch(raw)?.group(1),
    );
  }

  ThreadDiagnosticState? diagnosticFor(String? threadId) {
    if (threadId != null && threadId != activeThreadId) return null;
    final d = shellState.current.banner.activeDiagnostic;
    return d == null ? null : _toDiagState(d);
  }

  ThreadDiagnosticState? get settingsDiagnostic {
    final d = shellState.current.banner.settingsDiagnostic;
    return d == null ? null : _toDiagState(d);
  }

  void setDiagnosticFor(
    String? threadId,
    String? key, {
    String? detail,
    String? reason,
  }) {
    final hasTid = threadId != null && threadId.isNotEmpty;
    if (key == null) {
      shellState.clearDiagnostic(
        scope: hasTid ? 'thread' : 'global',
        threadId: hasTid ? threadId : null,
      );
      return;
    }
    shellState.setDiagnostic(
      scope: hasTid ? 'thread' : 'global',
      threadId: hasTid ? threadId : null,
      rawError: key,
      explicitDetail: detail,
      explicitReason: reason,
    );
  }

  void clearDiagnosticFor(String? threadId) {
    shellState.clearDiagnostic(scope: 'thread', threadId: threadId);
  }

  void setSettingsDiagnostic(String? key, {String? detail, String? reason}) {
    if (key == null) {
      clearSettingsDiagnostic();
      return;
    }
    shellState.setDiagnostic(
      scope: 'settings',
      rawError: key,
      explicitDetail: detail,
      explicitReason: reason,
    );
    _bump(settingsDiagnosticRevision);
  }

  void clearSettingsDiagnostic() {
    if (shellState.current.banner.settingsDiagnostic == null) return;
    shellState.clearDiagnostic(scope: 'settings');
    _bump(settingsDiagnosticRevision);
  }

  String? get lastDiagnosticKey =>
      shellState.current.banner.activeDiagnostic?.key;
  set lastDiagnosticKey(String? key) {
    final tid = activeThreadId;
    if (key == null) {
      clearDiagnosticFor(tid);
      return;
    }
    final prev = shellState.current.banner.activeDiagnostic;
    setDiagnosticFor(tid, key, detail: prev?.detail, reason: prev?.reason);
  }

  String? get lastDiagnosticReason =>
      shellState.current.banner.activeDiagnostic?.reason;
  set lastDiagnosticReason(String? reason) {
    final prev = shellState.current.banner.activeDiagnostic;
    if (prev == null) return;
    setDiagnosticFor(
      activeThreadId,
      prev.key,
      detail: prev.detail,
      reason: reason,
    );
  }

  List<EngineSteeringMessage> pendingSteeringFor(String? threadId) =>
      threadId == null
      ? const <EngineSteeringMessage>[]
      : (pendingSteeringByThread[threadId] ?? const <EngineSteeringMessage>[]);

  void setPendingSteeringFor(
    String threadId,
    List<EngineSteeringMessage> items,
  ) {
    if (items.isEmpty)
      pendingSteeringByThread.remove(threadId);
    else
      pendingSteeringByThread[threadId] = items;
  }

  /// Returns the subset of [candidateIds] with an active/pending run or running background task.
  List<String> activeThreadIdsIn(Iterable<String> candidateIds, DateTime now) =>
      findActiveThreadIdsIn(
        candidateIds,
        pendingStartThreadIds(now),
        agentRuns,
        chatState.backgroundTasks,
      );

  /// Removes all per-thread transient maps when [threadId] is deleted or cleared.
  void clearThreadData(String threadId) {
    markThreadApprovalsResolved(threadId);
    _pendingRunStarts.remove(threadId);
    agentRuns = <EngineAgentRun>[
      for (final r in agentRuns)
        if (r.threadId != threadId) r,
    ];
    backgroundTurns.remove(threadId);
    unreadDone.remove(threadId);
    toolActivitiesByThread.remove(threadId);
    _backoffThreadIds.remove(threadId);
    shellState.clearThreadData(threadId);
    pendingSteeringByThread.remove(threadId);
    if (liveTurn.value?.threadId == threadId) liveTurn.clear();
  }

  void _bump(ValueNotifier<int> n) {
    if (!disposed) n.value++;
  }

  void notifyFeed() => _bump(feedRevision);
  void notifySidebarRun() => _bump(sidebarRunRevision);
  void notifyComposer() => _bump(composerRevision);

  void bumpSubagentTranscriptRevision([String? subRunId]) {
    if (disposed) return;
    subagentTranscriptRevision.value = (
      subRunId: (subRunId != null && subRunId.isNotEmpty) ? subRunId : null,
      rev: ++_subagentRev,
    );
  }

  void notify() {
    if (!disposed) notifyListeners();
  }

  @override
  void dispose() {
    disposed = true;
    liveTurn.dispose();
    feedRevision.dispose();
    sidebarRunRevision.dispose();
    composerRevision.dispose();
    settingsDiagnosticRevision.dispose();
    subagentTranscriptRevision.dispose();
    eventReconnectTimer?.cancel();
    otaAutoCheckTimer?.cancel();
    secondaryMetadataTimer?.cancel();
    postBootIdleReclaimTimer?.cancel();
    unawaited(eventSub?.cancel());
    if (_ownsShellState) shellState.dispose();
    super.dispose();
  }
}
