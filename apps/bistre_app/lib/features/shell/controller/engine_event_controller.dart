import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../platform/host_bridge.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'stores/thread_workspace_helpers.dart';

/// Manages engine event-bus subscriptions, reconnect/lag reconciliation, and
/// typed event dispatch to domain controllers.
class EngineEventController {
  EngineEventController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  bool get _inactive => _ses.disposed || _ses.engineShutDown;

  void subscribeEvents() {
    _ses.eventReconnectTimer?.cancel();
    unawaited(_ses.eventSub?.cancel());
    _ses.eventSub = _gw.subscribeEvents().listen(
      (event) {
        final wasDisconnected = _ses.eventStreamDisconnected;
        _ses.eventResubscribesLeft = SessionStore.kMaxEventResubscribes;
        if (wasDisconnected &&
            event is! DiagnosticRaisedEvent &&
            event is! EventStreamRestoredEvent) {
          _ses.markEventStreamRestored();
          unawaited(reconcileAfterReconnect());
        }
        handleEngineEvent(event);
      },
      onError: _onEventStreamLost,
      onDone: () => _onEventStreamLost(null),
      cancelOnError: true,
    );
  }

  Future<void> reconnectEventStream() async {
    if (_inactive) return;
    _ses.markEventStreamReconnecting(attempt: _ses.reconnectAttempt + 1);
    _folio.notify(StoreMask.sessionComposer);
    try {
      await _gw.reconnectEventStream();
    } catch (e) {
      if (_inactive) return;
      _ses.markEventStreamDisconnected(
        'diag.daemon.disconnected',
        detail: FolioControllerBase.extractDiagDetail(e),
      );
      _folio.notify(StoreMask.sessionComposer);
      return;
    }
    if (_inactive) return;
    _ses.markEventStreamRestored();
    subscribeEvents();
    _folio.notify(StoreMask.sessionComposer);
    await reconcileAfterReconnect();
  }

  void _onEventStreamLost(Object? error) {
    if (_inactive || (_ses.eventReconnectTimer?.isActive ?? false)) return;
    unawaited(_ses.eventSub?.cancel());
    _ses.eventSub = null;
    if (_ses.eventResubscribesLeft <= 0) {
      _ses.markEventStreamDisconnected(
        error == null
            ? 'diag.daemon.disconnected'
            : FolioControllerBase.extractDiagKey(error),
        detail: error == null
            ? 'event_stream_closed'
            : FolioControllerBase.extractDiagDetail(error),
      );
      _folio.notify(StoreMask.sessionComposer);
      return;
    }
    final attempt =
        SessionStore.kMaxEventResubscribes - _ses.eventResubscribesLeft;
    _ses.eventResubscribesLeft--;
    final delay = Duration(milliseconds: 250 << attempt);
    _ses.markEventStreamReconnecting(
      retryAt: DateTime.now().add(delay),
      attempt: attempt + 1,
    );
    _folio.notify(StoreMask.sessionComposer);
    _ses.eventReconnectTimer = Timer(delay, () {
      if (_inactive) return;
      subscribeEvents();
      unawaited(reconcileAfterReconnect());
    });
  }

  Future<void> reconcileAfterReconnect() async {
    if (_inactive) return;
    final activeTid = _ts.activeThread?.id;
    await Future.wait<void>(<Future<void>>[
      _folio.toolApprovalController.restorePendingApprovals(),
      _folio.agentRunController.refreshRunsAndPower(),
      if (activeTid != null) _folio.reloadActiveNodes(activeTid),
      if (activeTid != null)
        _folio.nonFatalVoid(
          'reconnect_steering',
          () => _folio.sessionOpsController.reloadSteering(activeTid),
        ),
    ]);
    _folio.notify(StoreMask.run | (activeTid != null ? StoreMask.thread : 0));
  }

  void handleEngineEvent(BistreEvent event) {
    if (_ses.disposed || !_ses.acceptEventWatermark(event)) return;
    switch (event) {
      case RunStartedEvent():
        _onRunStarted(event);
      case DeltaBatchEvent():
        _onDeltaBatch(event);
      case ThinkingDeltaEvent():
        _folio.agentRunController.onThinkingDelta(
          event.threadId,
          event.delta,
          event.nodeId,
        );
      case RunStateChangedEvent() || PowerStatusChangedEvent():
        unawaited(_folio.agentRunController.refreshRunsAndPower());
      case RunFinishedEvent():
        _onRunFinished(event);
      case SteeringQueueChangedEvent():
        unawaited(
          _folio.nonFatalVoid(
            'steering_refresh',
            () => _folio.sessionOpsController.reloadSteering(event.threadId),
          ),
        );
      case NodeCommittedEvent():
        _handleNodeCommitted(event.node);
      case DraftSavedEvent():
        break;
      case DiagnosticRaisedEvent():
        _onDiagnosticRaised(event);
      case LiveVoiceStateEvent():
        _folio.voiceController.handleLiveVoiceStateEvent(event);
      case LiveVoiceTranscriptEvent():
        _folio.voiceController.handleLiveVoiceTranscriptEvent(event);
      case LiveVoiceAudioEvent():
        _folio.voiceController.handleLiveVoiceAudioEvent(event);
      case HostActionRequestedEvent():
        unawaited(
          _folio.hostHandoffController.handleHostActionRequested(event),
        );
      case ToolApprovalRequestedEvent() || ToolExecutionUpdatedEvent():
        _folio.toolApprovalController.onToolActivityEvent(event);
      case UpdateDownloadProgressEvent():
        _folio.updateDownloadProgress.value = event.progress;
      case BackgroundTaskUpdatedEvent():
        _onBackgroundTaskUpdated(event);
      case GoalUpdatedEvent():
        _onGoalUpdated(event);
      case EventsLaggedEvent():
        _onEventsLagged();
      case WindowActionRequestedEvent():
        _onWindowActionRequested(event);
      case EventStreamRestoredEvent():
        _onEventStreamRestored();
      case SubagentTranscriptUpdatedEvent(:final subRunId) ||
          SubagentMailboxUpdatedEvent(:final subRunId):
        _onSubagentUpdated(subRunId);
      case ContextStateInvalidatedEvent():
        _onContextStateInvalidated(event);
      case UnknownEngineEvent():
        debugPrint('Ignoring unknown engine event kind: ${event.kind}');
    }
  }

  void _onRunStarted(RunStartedEvent event) {
    _folio.lifecycleController.cancelPostStreamIdleCompaction();
    _ses.clearBackoffFor(event.threadId);
    BistreHostBridge.desktop?.clearFailureAlertForThread(event.threadId);
    _folio.agentRunController.onRunStarted(event.threadId, event.nodeId);
    if (!_ts.threads.any((t) => t.id == event.threadId)) {
      unawaited(
        _folio.threadActivationController.refreshAfterRun(event.threadId),
      );
    }
    unawaited(_folio.hostHandoffController.syncAndroidService());
    unawaited(
      _folio.agentRunController.refreshRunsAndPower(preserveStarted: true),
    );
    _folio.notify(StoreMask.run);
  }

  void _onDeltaBatch(DeltaBatchEvent event) {
    if (_ses.backoffFor(event.threadId) != null) {
      _ses.clearBackoffFor(event.threadId);
      if (event.threadId == _ts.activeThread?.id) {
        _folio.notify(StoreMask.sessionComposer);
      }
    }
    for (final chunk in event.effectiveChunks) {
      _folio.agentRunController.onTextDelta(
        event.threadId,
        chunk.textDelta,
        chunk.nodeId,
      );
    }
  }

  void _onRunFinished(RunFinishedEvent event) {
    final finishedRunId = _ses.activeRunForThread(event.threadId)?.id;
    _folio.agentRunController.onRunFinished(
      event.threadId,
      event.nodeId,
      cancelled: event.cancelled,
    );
    _ts.bumpThreadRevision(event.threadId);
    unawaited(_folio.hostHandoffController.syncAndroidService());
    if (!event.cancelled &&
        (event.failed
            ? _prefs.uiPrefs.desktopNotifyOnFailure
            : _prefs.uiPrefs.desktopNotifyOnComplete)) {
      _folio.notifyDesktopAlert(
        event.failed ? 'failure' : 'complete',
        event.threadId,
        key: event.nodeId,
      );
    }
    unawaited(
      _folio.threadActivationController
          .refreshAfterRun(event.threadId)
          .whenComplete(() {
            _folio.lifecycleController.schedulePostStreamIdleCompaction();
            if (_ses.disposed) return;
            final targetRunId =
                (finishedRunId != null && !finishedRunId.startsWith('live:'))
                ? finishedRunId
                : _ses.latestRunIdForThread(event.threadId);
            if (targetRunId == null || targetRunId.isEmpty) return;
            if (_prefs.workbenchOpen ||
                _ses.hasCachedRunSteps(targetRunId) ||
                _ses.hasLiveRunSteps(targetRunId)) {
              unawaited(
                _folio.toolApprovalController.hydrateRunSteps(
                  targetRunId,
                  forceRefresh: true,
                ),
              );
            }
          }),
    );
    _folio.notify(StoreMask.run);
  }

  void _onDiagnosticRaised(DiagnosticRaisedEvent event) {
    _ses.applyDiagnosticEvent(
      event,
      _ts.activeThread?.id,
      FolioControllerBase.extractDiagReason,
    );
    _folio.sessionOpsController.recordUiLog(
      'warn',
      'event_diag',
      '${event.key} ${event.detailCode ?? ''}'.trim(),
    );
    _folio.notify(StoreMask.sessionComposer);
  }

  void _handleNodeCommitted(EngineNode node) {
    _folio.agentRunController.onStepCommitted(node);
    _ts.bumpThreadRevision(node.threadId);
    if (!_ts.threads.any((t) => t.id == node.threadId)) {
      unawaited(
        _folio.threadActivationController.refreshAfterRun(node.threadId),
      );
    }
    if (_ts.activeThread?.id != node.threadId) return;
    final parentKey = node.parentId ?? '__root__';
    _ts.selectedChildIndex.remove(parentKey);
    _ts.branchSelectionVersion++;
    if (!_ts.hasNodeId(node.id) &&
        _ts.activeWindowLimit > ThreadStore.kFeedPage) {
      _ts.activeWindowLimit += 1;
    }
    _ts.renderProjectionKey = null;
    _ts.transitions.invalidateBranch();
    if (_folio.threadBranchController.hasInFlightTodoRefresh) {
      unawaited(_folio.threadBranchController.refreshTodos());
    }
    _folio.notify(StoreMask.threadCtx);
  }

  void _onBackgroundTaskUpdated(BackgroundTaskUpdatedEvent event) {
    if (_ts.activeThread != null &&
        event.task.threadId != _ts.activeThread!.id) {
      return;
    }
    _ses.upsertBackgroundTask(event.task);
    unawaited(_folio.hostHandoffController.syncAndroidService());
    _folio.notify(StoreMask.session);
  }

  void _onGoalUpdated(GoalUpdatedEvent event) {
    if (_ts.activeThread?.id != event.threadId) return;
    _ses.applyGoalUpdate(event);
    _folio.notify(StoreMask.session);
  }

  void _onEventsLagged() {
    _folio.sessionOpsController.recordUiLog(
      'warn',
      'event_bus',
      'events_lagged',
    );
    unawaited(_reconcileEventsLagged());
  }

  void _onWindowActionRequested(WindowActionRequestedEvent event) {
    switch (event.action) {
      case 'open' || 'focus':
        unawaited(
          BistreHostBridge.desktop?.presentWindow(
            activationToken: event.activationToken,
          ),
        );
      case 'quit':
        unawaited(() async {
          await _folio.lifecycleController.shutdownEngine();
          await BistreHostBridge.desktop?.quitWindow();
        }());
    }
  }

  void _onEventStreamRestored() {
    _ses.markEventStreamRestored();
    unawaited(reconcileAfterReconnect());
    _folio.notify(StoreMask.sessionComposer);
  }

  void _onSubagentUpdated(String subRunId) {
    _ses.bumpSubagentTranscriptRevision(subRunId);
    if (!_ses.agentRuns.any(
      (r) => r.id == subRunId || r.subRunId == subRunId,
    )) {
      _folio.agentRunController.maybeEnsureSubagentRunsLoaded(
        forceRefresh: true,
      );
    }
  }

  void _onContextStateInvalidated(ContextStateInvalidatedEvent event) {
    if (event.threadId != null && event.threadId != _ts.activeThread?.id) {
      return;
    }
    _folio.invalidateContextUsage();
    if (event.domain == 'skills') runRefreshSkillsState(_folio);
    if (event.domain == 'vault') unawaited(_refreshVaultState());
    _folio.notify(StoreMask.threadCtx);
  }

  Future<void> _refreshVaultState() =>
      _folio.nonFatalVoid('vault_refresh', () async {
        if (_inactive) return;
        final (providers, health) = await (
          _gw.listProviders(),
          _gw.getHealth(),
        ).wait;
        if (_inactive) return;
        _folio.catalog.providers = providers;
        _ses.health = health;
        _folio.notify(StoreMask.providerSync);
      });

  Future<void> _reconcileEventsLagged() async {
    final tid = _ts.activeThread?.id;
    await Future.wait<void>(<Future<void>>[
      if (tid != null)
        _folio.threadActivationController.refreshAfterRun(tid)
      else
        _gw.listThreads().then((list) {
          if (!_ses.disposed) _ts.threads = list;
        }),
      _folio.refreshAgentRuns(),
      _folio.toolApprovalController.restorePendingApprovals(),
      _folio.sessionOpsController.refreshBackgroundTasks(
        notifyOnComplete: false,
      ),
      if (tid != null) ...<Future<void>>[
        _folio.sessionOpsController.refreshChatActionState(
          notifyOnComplete: false,
        ),
        _folio.threadBranchController.refreshThreadGrounding(
          notifyOnComplete: false,
        ),
        _folio.threadBranchController.refreshTodos(notifyOnComplete: false),
        _folio.libraryController.refreshCheckpoints(),
        _folio.libraryController.refreshChatFiles(notifyOnComplete: false),
      ],
    ]);
    _ses.bumpSubagentTranscriptRevision();
    _folio.notify(StoreMask.threadSwitch | StoreMask.catalog);
  }
}
