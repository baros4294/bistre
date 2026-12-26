import 'dart:async';
import 'dart:io';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/crash_recorder.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Manages steering message queues, background tasks, per-thread chat action
/// state (excluded nodes, goals, persistence), and UI/core diagnostic logs.
class SessionOpsController {
  SessionOpsController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

  bool isExcluded(String nodeId) => _ses.chatState.excluded.contains(nodeId);
  String? get lastDiagnosticDetail =>
      _ses.diagnosticFor(_ts.activeThread?.id)?.detail;
  List<EngineBackgroundTask> get backgroundTasks =>
      _ses.chatState.backgroundTasks;
  String get sideQuestion => _ses.chatState.sideQuestion;
  String? get sideAnswer => _ses.chatState.sideAnswer;
  String? get retryReasonDetail => _ses.retryReasonDetail;
  int? get backoffAttempt => _ses.backoffAttempt;
  bool isGeneratingTitle(String threadId) =>
      _ses.chatState.generatingTitleThreads.contains(threadId);

  Future<void> reloadSteering(String tid, {L10nKey? toast}) async {
    final list = await _gw.listPendingSteering(tid);
    if (_ses.disposed) return;
    _ses.setPendingSteeringFor(tid, list);
    if (toast != null) _folio.showToast(toast);
    if (_ts.activeThread?.id == tid) _folio.notify(StoreMask.sessionComposer);
  }

  Future<T?> _steeringOp<T>(
    Future<T?> Function(String tid) fn, {
    String? threadId,
    L10nKey? toast,
  }) async {
    final id = threadId ?? _ts.activeThread?.id;
    if (id == null || id.isEmpty) return null;
    return _folio.guardNullable<T>(() async {
      final result = await fn(id);
      await reloadSteering(id, toast: toast);
      return result;
    }, id);
  }

  Future<bool> enqueueSteeringMessage(
    String rawText, {
    String lane = 'steer',
    List<EngineAttachmentInput> attachments = const <EngineAttachmentInput>[],
    List<EngineResolvedContextItem> contextItems =
        const <EngineResolvedContextItem>[],
  }) async {
    final clean = rawText.trim();
    if (clean.isEmpty && attachments.isEmpty) return false;
    Future<bool> send(String tid) async {
      await _gw.enqueueSteering(
        threadId: tid,
        content: clean,
        lane: lane,
        attachments: attachments,
        contextItems: contextItems,
      );
      return true;
    }

    return await _steeringOp(send, toast: L10nKey.toastSteeringQueued) ?? false;
  }

  Future<void> removeSteeringMessage(String steeringId) =>
      _steeringOp((_) => _gw.deleteSteering(steeringId));

  Future<void> promoteQueuedSteering(EngineSteeringMessage item) =>
      _steeringOp((_) => _gw.promoteSteering(item.id), threadId: item.threadId);

  Future<EngineSteeringMessage?> pullSteeringMessageToComposer({
    String? steeringId,
  }) => _steeringOp(
    (tid) => _gw.takeSteeringMessage(tid, steeringId: steeringId),
  );

  Future<int> refreshBackgroundTasks({
    bool notifyOnComplete = true,
    int? generation,
  }) {
    final threadId = _ts.activeThread?.id;
    return _folio.runNonFatal('background_tasks', () async {
      final tasks = await _gw.listBackgroundTasks(threadId: threadId);
      if (threadId != null
          ? !_folio.isCurrentThread(threadId, generation)
          : (_ses.disposed || _ts.activeThread != null)) {
        return 0;
      }
      _ses.chatState.backgroundTasks = tasks;
      if (notifyOnComplete) _folio.notify(StoreMask.session);
      return StoreMask.session;
    }, 0);
  }

  Future<void> killBackgroundTask(String taskId) => _folio.guardVoid(() async {
    await _gw.killBackgroundTask(taskId);
    await refreshBackgroundTasks();
  });

  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String taskId) =>
      _folio.runNonFatal(
        'background_task_output',
        () => _gw.getBackgroundTaskOutput(taskId),
        null,
      );

  Future<int> refreshChatActionState({
    bool notifyOnComplete = true,
    int? generation,
  }) async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null) return 0;
    return _folio.runNonFatal('chat_action_state', () async {
      final (excluded, goal, persistentRaw) = await (
        _gw.listExcludedNodes(threadId),
        _gw.getThreadGoal(threadId),
        _gw.getKvMeta('thread_persistent:$threadId'),
      ).wait;
      if (!_folio.isCurrentThread(threadId, generation)) return 0;
      final persistentOverride = switch (persistentRaw?.trim()) {
        '1' || 'true' => true,
        '0' || 'false' => false,
        _ => null,
      };
      _ses.chatState
        ..excluded = excluded.toSet()
        ..goal = goal
        ..threadPersistentOverride = persistentOverride;
      const mask = StoreMask.sessionComposer | StoreMask.feed;
      if (notifyOnComplete) _folio.notify(mask);
      return mask;
    }, 0);
  }

  void recordUiLog(String level, String category, String message) {
    final clean = CrashRecorder.redactSecrets(message)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (clean.isEmpty) return;
    final now = _folio.clock().toUtc();
    String pad(int n, [int w = 2]) => '$n'.padLeft(w, '0');
    final capped = clean.length > 512 ? '${clean.substring(0, 512)}...' : clean;
    final entries = _ses.chatState.uiLogEntries;
    if (entries.length >= FolioChatActionState.maxUiLogEntries) {
      entries.removeAt(0);
    }
    entries.add(
      '${pad(now.hour)}:${pad(now.minute)}:${pad(now.second)}.${pad(now.millisecond, 3)} [ui] [$level] $category: $capped',
    );
  }

  Future<String> buildDebugLogReport() async {
    String coreLog = '';
    try {
      coreLog = await _gw.getDiagnosticLog();
    } catch (e) {
      coreLog =
          '[core log unavailable: ${FolioControllerBase.extractDiagKey(e)}]';
    }
    final prov = _folio.activeProvider;
    final modelId = _folio.activeModelId;
    final buf = StringBuffer()
      ..writeln('Bistre app log (secrets and chat messages omitted)')
      ..writeln(
        'version=${_ses.health?.coreVersion ?? 'unknown'} '
        'os=${Platform.operatingSystem} '
        'schema=${_cat.storageStats?.schemaVersion ?? 0} '
        'wal=${_cat.storageStats?.walModeActive ?? false} '
        'daemon=${_ses.powerStatus.daemonConnected}',
      )
      ..writeln(
        'provider_dialect=${prov?.dialect ?? 'none'} '
        'model=${modelId.isEmpty ? 'none' : modelId} '
        'trust=${_prefs.settings.trustPreset} '
        'mode=${_ts.activeThread?.mode ?? 'none'}',
      );
    if (coreLog.trim().isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- core ---')
        ..writeln(coreLog.trim());
    }
    if (_ses.chatState.uiLogEntries.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('--- ui ---')
        ..writeln(_ses.chatState.uiLogEntries.join('\n'));
    }
    return CrashRecorder.redactSecrets(buf.toString().trim());
  }

  Future<void> copyDebugLog() async {
    final report = await buildDebugLogReport();
    await _folio.copyText(report);
  }

  Future<void> clearDebugLog() async {
    _ses.chatState.uiLogEntries.clear();
    await _folio.nonFatalVoid('clear_debug_log', _gw.clearDiagnosticLog);
    _folio.notify(StoreMask.session);
  }
}
