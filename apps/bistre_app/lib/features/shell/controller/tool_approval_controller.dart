import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../chat/timeline/tool_args_cache.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import '../../subagents/subagent_models.dart' show isSubagentToolRef;
import 'folio_controller.dart';
import 'stores/thread_workspace_helpers.dart';

/// Manages live tool activity timelines, payload capping, pending tool
/// approval restoration, and user approval responses.
class ToolApprovalController {
  ToolApprovalController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  UiPrefsStore get _prefs => _folio.prefs;

  List<ToolActivityEntry> get toolActivities =>
      _ses.toolActivitiesByThread[_ts.activeThread?.id] ??
      const <ToolActivityEntry>[];

  /// Returns merged persisted and live tool steps for [runId].
  List<ToolActivityEntry> toolActivitiesForRun(String runId) =>
      _ses.toolActivitiesForRun(runId);

  /// Hydrates persisted tool steps for [runId] via `list_run_steps` into the bounded cache.
  Future<List<ToolActivityEntry>> hydrateRunSteps(
    String runId, {
    bool forceRefresh = false,
  }) {
    final threadId =
        _ses.agentRuns.where((r) => r.id == runId).firstOrNull?.threadId ??
        _ts.activeThread?.id ??
        '';
    return _ses.hydrateRunSteps(
      runId,
      _gw.listRunSteps,
      threadId: threadId,
      forceRefresh: forceRefresh,
      onError: (error) => _folio.noteNonFatal('run_steps_hydrate', error),
      onUpdated: () => _folio.notify(StoreMask.session),
    );
  }

  void onToolActivityEvent(BistreEvent event) {
    final (tid, runId, tool, force) = switch (event) {
      ToolApprovalRequestedEvent()
          when !_ses.isToolActivityTerminal(
            event.threadId,
            event.runId,
            event.callId,
          ) =>
        (() {
          final summary = approvalSummary(event.toolName, event.argumentsJson);
          recordToolActivity(SessionStore.entryFromApproval(event, summary));
          if (_prefs.uiPrefs.desktopNotifyOnApproval) {
            _folio.notifyDesktopAlert(
              'approval',
              event.threadId,
              detail: summary,
            );
          }
          return (event.threadId, event.runId, event.toolName, true);
        })(),
      ToolExecutionUpdatedEvent() => (() {
        if (event.status != 'awaiting_approval') {
          _ses.markApprovalResolved(event.runId, event.callId);
        }
        recordToolActivity(SessionStore.entryFromExecution(event));
        if (event.threadId == _ts.activeThread?.id &&
            (event.checkpointId?.isNotEmpty ?? false)) {
          unawaited(_folio.libraryController.refreshCheckpoints());
        }
        if (event.threadId == _ts.activeThread?.id &&
            _isMutatingTodoToolEvent(event)) {
          unawaited(_folio.threadBranchController.refreshTodos());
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
    if (tid == _ts.activeThread?.id &&
        runId != null &&
        tool != null &&
        (isSubagentToolRef(tool.toLowerCase()) || _ses.isSubagentRun(runId))) {
      _folio.agentRunController.maybeEnsureSubagentRunsLoaded(
        forceRefresh: force,
      );
    }
  }

  bool _isMutatingTodoToolEvent(ToolExecutionUpdatedEvent event) {
    if (event.status != 'completed') return false;
    final name = event.toolName.trim().toLowerCase();
    if (name == 'todo_write') return true;
    if (name != 'todo') return false;
    final args = decodeToolArgsMapCached(event.argumentsJson);
    final action = (args['action'] as String?)?.trim().toLowerCase();
    if (action != null && action.isNotEmpty) return action != 'list';
    return event.riskTier.isNotEmpty && event.riskTier != 'tier0_read_only';
  }

  Future<void> restorePendingApprovals() async {
    final waiting = await _folio.runNonFatal(
      'pending_approvals',
      _gw.pendingToolApprovals,
      const <BistreEvent>[],
    );
    if (_ses.disposed) return;
    for (final ev in waiting) {
      if (ev is ToolApprovalRequestedEvent &&
          _ses.isToolActivityTerminal(ev.threadId, ev.runId, ev.callId)) {
        continue;
      }
      _folio.engineEventController.handleEngineEvent(ev);
    }
  }

  void recordToolActivity(ToolActivityEntry entry) {
    final capped = capToolActivityEntry(entry);
    final updatedExisting = _ses.recordLiveToolActivity(capped);
    _folio.notify(StoreMask.session | StoreMask.feed | StoreMask.sidebarRun);
    if (entry.status == 'awaiting_approval' || updatedExisting) {
      unawaited(_folio.hostHandoffController.syncAndroidService());
    }
  }

  Future<void> respondToolApproval(
    String callId,
    String decision, {
    String? threadId,
    String? runId,
    bool scoped = false,
    String? feedback,
    bool saveAllowlist = false,
  }) => runRespondToolApproval(
    _folio,
    callId: callId,
    decision: decision,
    recordActivity: recordToolActivity,
    threadId: threadId,
    runId: runId,
    scoped: scoped,
    feedback: feedback,
    saveAllowlist: saveAllowlist,
  );
}
