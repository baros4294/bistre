import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../platform/host_memory.dart';
import 'folio_controller.dart';

/// Manages diagnostics, crash reports, low-memory mode, context-limit/model-info
/// sync, agent runs refresh, and folder/context sync.
class FolioDiagnosticsController {
  FolioDiagnosticsController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;

  void setPendingCrashReport(String? report) {
    final clean = report?.trim();
    _ses.pendingCrashReport = clean == null || clean.isEmpty ? null : clean;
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
    final epoch = ++_cat.contextLimitEpoch;
    _cat
      ..contextLimitModel = key
      ..contextLimit = null
      ..modelInfo = _cat.catalogInfoFor(pid, model);
    void fetch<T>(String tag, Future<T> future, void Function(T) assign) =>
        unawaited(
          future
              .then((v) {
                if (_cat.contextLimitModel != key ||
                    _cat.contextLimitEpoch != epoch) {
                  return;
                }
                assign(v);
                _folio.notify(StoreMask.provider);
              })
              .catchError((Object e) => _folio.noteNonFatal(tag, e)),
        );
    fetch('model_info', _gw.lookupModelCatalogInfo(pid, model), (v) {
      if (v != null) _cat.modelInfo = v;
    });
    fetch('context_limit', _gw.modelContextTokens(pid, model), (v) {
      _cat.contextLimit = v;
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
