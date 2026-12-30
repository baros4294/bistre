import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier, ValueNotifier;

import '../../../bridge/bistre_engine.dart';
import '../../../platform/host_handoff_models.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import 'folio_controller_models.dart';
import 'live_turn_notifier.dart';
import 'stores/session_diagnostics_mixin.dart';
import 'stores/session_run_helpers.dart';
import 'stores/session_run_projection_mixin.dart';
import 'ui_display_prefs.dart';

export 'stores/session_diagnostics_mixin.dart'
    show ConnectivityPhase, ThreadBackoffState, ThreadDiagnosticState;
export 'stores/session_run_helpers.dart' show approvalSummary;
export 'stores/session_run_projection_mixin.dart' show BackgroundTurnBuffer;

/// Standalone store for engine boot lifecycle, active runs, live streaming,
/// per-thread backoff/diagnostics/steering, IPC watermarks, power guard, and crash reporting.
class SessionStore extends ChangeNotifier
    with SessionDiagnosticsMixin, SessionRunProjectionMixin {
  SessionStore({
    String? pendingCrashReport,
    required bool Function() shouldPace,
    DateTime Function()? clock,
  }) : pendingCrashReport = pendingCrashReport,
       sessionClock = clock ?? DateTime.now,
       liveTurn = LiveTurnNotifier()..shouldPace = shouldPace;

  static const int kMaxEventResubscribes = 3, kAgentRunsPageLimit = 30;
  static const int kMaxResolvedApprovals = 512;
  static const Duration kDeferredOtaCheckDelay = Duration(seconds: 15);
  static const Duration kDeferredSecondaryMetadataDelay = Duration(seconds: 12);
  static const Duration kPostStreamIdleCompactionDelay = Duration(seconds: 4);
  static const Duration kPendingRunStartTimeout = Duration(seconds: 15);

  @override
  final DateTime Function() sessionClock;
  @override
  final FolioChatActionState chatState = FolioChatActionState();
  @override
  final LiveTurnNotifier liveTurn;
  @override
  int get maxEventResubscribes => kMaxEventResubscribes;
  @override
  Duration get pendingRunStartTimeout => kPendingRunStartTimeout;
  @override
  int get maxResolvedApprovals => kMaxResolvedApprovals;

  BootState bootState = BootState.loading;
  String? bootDataDir, pendingCrashReport;
  @override
  String? activeThreadId;
  EngineHealth? health;
  bool lowMemoryMode = false, safeMode = false, postBootDeferred = false;
  bool contextUsageDeferred = false, secondaryMetadataLoaded = false;
  int? engineInitMs, bootSnapshotMs, threadActivateMs, bootEventCursor;
  @override
  bool disposed = false;
  bool engineShutDown = false;
  Future<void>? engineShutdownFuture, secondaryMetadataFuture;
  StreamSubscription<BistreEvent>? eventSub;
  Timer? eventReconnectTimer,
      otaAutoCheckTimer,
      secondaryMetadataTimer,
      postStreamCompactionTimer;

  final pendingHostHandoffs = <HostHandoff>[];
  final seenHostHandoffIds = <String>{};
  int localHostHandoffSeq = 0;
  bool workspaceConfigHydrated = false;
  void Function()? onFocusComposerRequested;
  AndroidPendingPickerResult? lastRecoveredPickerResult;
  int lastAndroidVoiceFlags = 0;
  EnginePowerGuardStatus powerStatus = const EnginePowerGuardStatus();

  /// Narrow listenables so UI surfaces subscribe only to their state slice.
  final ValueNotifier<int> feedRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> sidebarRunRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> composerRevision = ValueNotifier<int>(0);
  final ValueNotifier<int> bootRevision = ValueNotifier<int>(0);
  final ValueNotifier<({String? subRunId, int rev})>
  subagentTranscriptRevision = ValueNotifier((subRunId: null, rev: 0));
  int _subagentRev = 0;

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

  static List<EngineAgentRun> mergeActiveAndRecentRuns(
    List<EngineAgentRun> active,
    List<EngineAgentRun> recent,
  ) => mergeAgentRuns(active, recent);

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
      defaultModels,
    ) = await (
      gateway.loadSettings(),
      gateway.listProviders(),
      gateway.listAssistants(),
      gateway.listThreadsPage(limit: 20, offset: 0),
      gateway.getKvMeta(kUiPrefsKvKey),
      gateway.getDefaultModels(),
    ).wait;
    final uiMap = tryDecodeJsonMap(rawUiPrefs, onSnapshotFallback);
    return EngineBootSnapshot(
      health: initialHealth,
      settings: settings,
      providers: providers,
      assistants: assistants,
      threads: threads,
      uiPrefs: uiMap != null
          ? UiDisplayPrefs.fromWireMap(uiMap)
          : const UiDisplayPrefs(),
      uiSidebarTab: uiMap?['sidebarTab'] as String?,
      defaultModels: defaultModels,
    );
  }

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

  @override
  void onConnectivityRestored() => bumpSubagentTranscriptRevision();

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
    if (targetTid == activeTid) {
      chatState.lastDiagnosticDetail = event.detailCode;
    }
  }

  void clearThreadData(String threadId) {
    clearRunProjectionForThread(threadId);
    clearDiagnosticsForThread(threadId);
  }

  void _bump(ValueNotifier<int> n) {
    if (!disposed) n.value++;
  }

  void notifyFeed() => _bump(feedRevision);
  void notifySidebarRun() => _bump(sidebarRunRevision);
  void notifyComposer() => _bump(composerRevision);
  void notifyBoot() => _bump(bootRevision);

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
    bootRevision.dispose();
    subagentTranscriptRevision.dispose();
    disposeDiagnostics();
    disposeRunProjection();
    eventReconnectTimer?.cancel();
    otaAutoCheckTimer?.cancel();
    secondaryMetadataTimer?.cancel();
    postStreamCompactionTimer?.cancel();
    unawaited(eventSub?.cancel());
    super.dispose();
  }
}
