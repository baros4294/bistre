import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../platform/host_memory.dart';
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Manages diagnostics, crash reports, low-memory mode, code-wrap preferences,
/// context-limit/model-info sync, agent runs refresh, and folder/context sync.
class FolioDiagnosticsController {
  FolioDiagnosticsController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

  void setPendingCrashReport(String? report) {
    final clean = report?.trim();
    _ses.pendingCrashReport = clean == null || clean.isEmpty ? null : clean;
    _folio.shellState.setCrashReport(_ses.pendingCrashReport);
    _folio.notify(StoreMask.session);
  }

  void dismissCrashReport() {
    if (_ses.pendingCrashReport != null) setPendingCrashReport(null);
  }

  Future<void> copyCrashReport() async {
    final report = _ses.pendingCrashReport;
    if (report == null) return;
    await _folio.copyText(report);
    setPendingCrashReport(null);
  }

  void setLowMemoryMode(bool enabled) {
    _ses.lowMemoryMode = enabled;
    _folio.liveTurn.minInterval = enabled
        ? kLowMemoryFrameInterval
        : Duration.zero;
    _folio.notify(StoreMask.session | StoreMask.appearance);
  }

  bool codeWrapFor(double width, {double textScale = 1.0}) =>
      switch (_prefs.settings.codeWrapMode) {
        'on' => true,
        'off' => false,
        _ => width / textScale.clamp(0.1, 10.0) < BistreBreakpoints.compactPane,
      };

  Future<void> setCodeWrapMode(String mode) => _folio.applySettingMutation(
    EngineSettingMutation.textValue('code_wrap_mode', mode),
  );

  Future<void> retryNow() async {
    final threadId = _ts.activeThread?.id;
    if (threadId == null || !_ses.hasActiveRunForThread(threadId)) return;
    _ses.clearBackoffFor(threadId);
    _folio.notify(StoreMask.sessionComposer);
    await _folio.guardVoid(() => _gw.retryRunNow(threadId));
  }

  void clearDiagnostic() {
    if (_ses.lastDiagnosticKey == null) return;
    _ses.clearDiagnosticFor(_ts.activeThread?.id);
    _folio.notify(StoreMask.sessionComposer);
  }

  void dismissToast({bool triggerExpire = false}) {
    if (_ses.disposed) return;
    _folio.toast.dismiss(triggerExpire: triggerExpire);
  }

  String get _contextLimitKey =>
      '${_folio.activeProvider?.id ?? ''}\n${_folio.activeModelId}';

  int? get activeContextLimitOrFetch {
    _ensureContextLimit();
    return activeContextLimit;
  }

  int? get activeContextLimit =>
      _cat.contextLimitModel == _contextLimitKey ? _cat.contextLimit : null;

  EngineModelCatalogInfo? get activeModelInfo {
    _ensureContextLimit();
    return _cat.contextLimitModel == _contextLimitKey ? _cat.modelInfo : null;
  }

  void _ensureContextLimit() {
    final pid = _folio.activeProvider?.id ?? '';
    final model = _folio.activeModelId;
    final key = _contextLimitKey;
    if (pid.isEmpty || model.isEmpty || key == _cat.contextLimitModel) {
      return;
    }
    _cat
      ..contextLimitModel = key
      ..contextLimit = null
      ..modelInfo = null;
    void fetch<T>(String tag, Future<T> future, void Function(T) assign) =>
        unawaited(
          future
              .then((v) {
                if (_cat.contextLimitModel != key) return;
                assign(v);
                _folio.notify(StoreMask.provider);
              })
              .catchError((Object e) => _folio.noteNonFatal(tag, e)),
        );
    fetch('model_info', _gw.lookupModelCatalogInfo(pid, model), (v) {
      _cat.modelInfo = v;
      _folio.shellState.setModelCapabilities(
        providerId: pid,
        modelId: model,
        contextLimit: _cat.contextLimit,
        supportsVision: v?.readsImages ?? false,
        supportsTools: v?.writesText ?? true,
        supportsThinking: v?.reasoning ?? false,
      );
    });
    fetch('context_limit', _gw.modelContextTokens(pid, model), (v) {
      _cat.contextLimit = v;
      final info = _cat.modelInfo;
      _folio.shellState.setModelCapabilities(
        providerId: pid,
        modelId: model,
        contextLimit: v,
        supportsVision: info?.readsImages ?? false,
        supportsTools: info?.writesText ?? true,
        supportsThinking: info?.reasoning ?? false,
      );
    });
  }

  Future<bool> refreshAgentRuns() =>
      _folio.runNonFatal('list_agent_runs', () async {
        final snapshotSeq = _ses.nextRunSnapshotSeq();
        final (active, recent) = await (
          _gw.listAgentRuns(onlyActive: true),
          _gw.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
        ).wait;
        if (_ses.disposed) return false;
        final activeChanged = _folio.agentRunController.applyRunsSnapshot(
          active,
          recent,
          snapshotSeq: snapshotSeq,
        );
        _folio.notify(activeChanged ? StoreMask.run : StoreMask.session);
        return true;
      }, false);

  void syncChatFolder() {
    if (_folio.workspaceRootPath.trim() != _ts.branchRoot) {
      unawaited(_folio.threadWorkspaceController.refreshGitBranch());
    }
  }

  Future<EngineResolveContextResponse> resolveContextMentions(
    List<EngineContextMentionRequest> mentions,
  ) {
    final threadId = _ts.activeThread?.id;
    if (threadId == null || mentions.isEmpty) {
      return Future<EngineResolveContextResponse>.value(
        const EngineResolveContextResponse(),
      );
    }
    return _gw.resolveContextMentions(threadId, mentions);
  }
}

/// Forwarding facade on [FolioController] delegating to [FolioDiagnosticsController].
mixin FolioDiagnosticsFacade on FolioControllerBase {
  FolioDiagnosticsController get diagnosticsController;

  @override
  bool isThreadStreaming(String threadId) =>
      session.isThreadActiveOrPending(threadId, now());
  @override
  String get workspaceRootPath => threadStore.workspaceRootPath;
  @override
  String? get lastDiagnosticDetail =>
      session.diagnosticFor(threadStore.activeThread?.id)?.detail;

  String? get pendingCrashReport => session.pendingCrashReport;
  bool get safeMode => session.safeMode;
  EngineHealth? get health => session.health;
  BootState get bootState => session.bootState;
  DateTime? get backoffRetryAt => session.backoffRetryAt;
  String? get lastDiagnosticKey => session.lastDiagnosticKey;
  String? get lastDiagnosticReason => session.lastDiagnosticReason;
  ThreadDiagnosticState? get settingsDiagnostic => session.settingsDiagnostic;
  List<EngineAgentRun> get agentRuns => session.agentRuns;
  List<EngineSteeringMessage> get pendingSteering =>
      session.pendingSteeringFor(activeThread?.id);
  EnginePowerGuardStatus get powerStatus => session.powerStatus;
  List<EngineBackgroundTask> get backgroundTasks =>
      session.chatState.backgroundTasks;
  String get sideQuestion => session.chatState.sideQuestion;
  String? get sideAnswer => session.chatState.sideAnswer;
  List<EngineProject> get projects => catalog.projects;

  int get backgroundStreamingCount {
    if (isNativeShellHydrated) {
      ensureShellStateSynced();
      return shellState.current.banner.backgroundStreamingCount;
    }
    final activeId = activeThread?.id;
    final ids = <String>{
      for (final r in session.agentRuns)
        if (r.isActive &&
            (r.parentRunId == null || r.parentRunId!.isEmpty) &&
            r.threadId != activeId)
          r.threadId,
      for (final id in session.pendingStartThreadIds(now()))
        if (id != activeId) id,
    };
    return ids.length;
  }

  bool get hasAnyActiveRun {
    if (isNativeShellHydrated) {
      ensureShellStateSynced();
      return shellState.current.banner.hasAnyActiveRun;
    }
    return activeRunCount > 0;
  }

  int get activeRunCount {
    if (isNativeShellHydrated) {
      ensureShellStateSynced();
      return shellState.current.banner.activeRunCount;
    }
    var count = 0;
    for (final r in session.agentRuns) {
      if (r.isActive) count++;
    }
    return count + session.pendingStartThreadIds(now()).length;
  }

  void setPendingCrashReport(String? report) =>
      diagnosticsController.setPendingCrashReport(report);
  void dismissCrashReport() => diagnosticsController.dismissCrashReport();
  Future<void> copyCrashReport() => diagnosticsController.copyCrashReport();
  void setLowMemoryMode(bool enabled) =>
      diagnosticsController.setLowMemoryMode(enabled);
  bool codeWrapFor(double width, {double textScale = 1.0}) =>
      diagnosticsController.codeWrapFor(width, textScale: textScale);
  Future<void> setCodeWrapMode(String mode) =>
      diagnosticsController.setCodeWrapMode(mode);
  Future<void> retryNow() => diagnosticsController.retryNow();
  void clearDiagnostic() => diagnosticsController.clearDiagnostic();
  void dismissToast({bool triggerExpire = false}) =>
      diagnosticsController.dismissToast(triggerExpire: triggerExpire);
  int? get activeContextLimitOrFetch =>
      diagnosticsController.activeContextLimitOrFetch;
  int? get activeContextLimit => diagnosticsController.activeContextLimit;
  EngineModelCatalogInfo? get activeModelInfo =>
      diagnosticsController.activeModelInfo;
  Future<bool> refreshAgentRuns() => diagnosticsController.refreshAgentRuns();
  void syncChatFolder() => diagnosticsController.syncChatFolder();
  Future<EngineResolveContextResponse> resolveContextMentions(
    List<EngineContextMentionRequest> mentions,
  ) => diagnosticsController.resolveContextMentions(mentions);
}
