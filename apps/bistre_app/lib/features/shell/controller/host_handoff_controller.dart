import 'dart:async';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/host_bridge.dart';
import '../../../platform/host_handoff_models.dart';
import '../../../platform/power_guard_host.dart';
import 'folio_controller.dart';

/// Manages OS/Android host handoffs (shared text, pickers, open-thread,
/// workspace sync, host actions) and Android power/background service sync.
class HostHandoffController {
  HostHandoffController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  MediaVoiceStore get _med => _folio.media;
  UiPrefsStore get _prefs => _folio.prefs;

  AndroidPendingPickerResult? get lastRecoveredPickerResult =>
      _ses.lastRecoveredPickerResult;

  bool get androidKeepReadyInBackground =>
      _ses.chatState.androidKeepReadyInBackground;
  AndroidPowerState get androidPowerState => _ses.chatState.androidPowerState;
  AndroidTermuxStatus get androidTermuxStatus =>
      _ses.chatState.androidTermuxStatus;
  AndroidAccessibilityStatus get androidAccessibilityStatus =>
      _ses.chatState.androidAccessibilityStatus;

  String _nextLocalHandoffId() => 'local_${++_ses.localHostHandoffSeq}';

  void enqueueHostHandoff(HostHandoff handoff) {
    if (_ses.disposed) return;
    final id = handoff.id.trim();
    if (id.isNotEmpty) {
      if (!_ses.seenHostHandoffIds.add(id)) return;
      if (_ses.seenHostHandoffIds.length > 64) {
        _ses.seenHostHandoffIds.remove(_ses.seenHostHandoffIds.first);
      }
    }
    final q = _ses.pendingHostHandoffs;
    while (q.length >= kMaxPendingHostHandoffs) {
      q.removeAt(0);
    }
    q.add(handoff);
    if (_ses.bootState == BootState.ready) {
      drainHostHandoffs(includeWorkspaceFolders: _ses.workspaceConfigHydrated);
    }
  }

  void drainHostHandoffs({required bool includeWorkspaceFolders}) {
    if (_ses.disposed ||
        _ses.bootState != BootState.ready ||
        _ses.pendingHostHandoffs.isEmpty) {
      return;
    }
    bool deferFolder(HostHandoff h) =>
        !includeWorkspaceFolders &&
        h.kind == HostHandoffKind.pickerResult &&
        h.pickerKind == AndroidPickerKind.folder;
    final toApply = [
      for (final h in _ses.pendingHostHandoffs)
        if (!deferFolder(h)) h,
    ];
    _ses.pendingHostHandoffs.retainWhere(deferFolder);
    final sharedTexts = <String>[];
    for (final h in toApply) {
      if (_ses.disposed) return;
      switch (h.kind) {
        case HostHandoffKind.sharedText when h.sharedText.isNotEmpty:
          sharedTexts.add(h.sharedText);
        case HostHandoffKind.pickerResult:
          if (h.pickerResult case final r?) _applyPickerHandoff(r);
        case HostHandoffKind.openThread:
          unawaited(_applyOpenThreadHandoff(h.threadId));
        case HostHandoffKind.sharedText:
          break;
      }
    }
    if (sharedTexts.isNotEmpty && !_ses.disposed) {
      _folio.composerDraftController.insertDraftText(sharedTexts.join('\n\n'));
    }
  }

  void _applyPickerHandoff(AndroidPendingPickerResult result) {
    _ses.lastRecoveredPickerResult = result;
    switch (result.kind) {
      case AndroidPickerKind.file:
        _folio.attachmentController.attachLocalFile(result.path);
      case AndroidPickerKind.folder:
        unawaited(
          _folio.threadWorkspaceController.addAndActivateWorkspaceFolder(
            result.path,
          ),
        );
      case AndroidPickerKind.save:
        _folio.notify(StoreMask.session);
    }
  }

  Future<void> _applyOpenThreadHandoff(String threadId) async {
    if (_ses.disposed || _ses.bootState != BootState.ready) return;
    _folio.settingsController.closeSettings();
    if (threadId.isNotEmpty) {
      await _folio.nonFatalVoid('open_thread_handoff', () async {
        final threads = await _gw.listThreads();
        if (_ses.disposed) return;
        _ts.threads = threads;
        final target = _ts.threads.where((t) => t.id == threadId).firstOrNull;
        if (target != null) {
          await _folio.threadActivationController.activateThread(target);
        }
      });
    }
    if (!_ses.disposed) _ses.onFocusComposerRequested?.call();
  }

  void handleSharedText(String text, {String? handoffId}) {
    final clean = text.trim();
    if (clean.isNotEmpty) {
      enqueueHostHandoff(
        HostHandoff.sharedText(clean, id: handoffId ?? _nextLocalHandoffId()),
      );
    }
  }

  void handleOpenThread(String threadId, {String? handoffId}) {
    final clean = threadId.trim();
    if (clean.isNotEmpty) {
      enqueueHostHandoff(
        HostHandoff.openThread(clean, id: handoffId ?? _nextLocalHandoffId()),
      );
    }
  }

  void handlePendingPickerResult(AndroidPendingPickerResult result) =>
      enqueueHostHandoff(
        HostHandoff.pickerResult(
          kind: result.kind,
          path: result.path,
          id: result.id ?? _nextLocalHandoffId(),
        ),
      );

  void handleWorkspaceSyncResult(List<AndroidWorkspaceSyncReport> reports) {
    final issues = reports.where((r) => r.hasIssue).toList(growable: false);
    if (_ses.disposed || issues.isEmpty) return;
    final detail = issues
        .take(4)
        .map((r) {
          final msg = r.conflicts.isNotEmpty
              ? r.conflicts.map((c) => '${c.path} (${c.reason})').join(', ')
              : (r.error ?? '');
          return '${r.mirrorPath}: $msg';
        })
        .join(' | ');
    final conflict = issues.any((r) => r.conflicts.isNotEmpty);
    _ses.setDiagnosticFor(
      null,
      conflict ? 'diag.sync.conflict' : 'diag.sync.failed',
      detail: detail,
    );
    _folio.notify(StoreMask.sessionComposer);
  }

  Future<void> handleHostActionRequested(HostActionRequestedEvent event) async {
    if (event.requestId.isEmpty) return;
    Future<void> reply(bool ok, String text, {String? image}) =>
        _gw.respondHostAction(
          requestId: event.requestId,
          ok: ok,
          outputText: text,
          imageBase64: image,
        );
    final decoded = tryDecodeJson(event.actionJson);
    if (decoded == null) {
      await reply(false, _folio.tKey(L10nKey.hostActionMalformedPayload));
      return;
    }
    final parsed = decoded is Map<String, Object?>
        ? decoded
        : const <String, Object?>{};
    if (parsed['action'] == 'termux_shell') {
      final res = await BistrePowerGuardHost.runTermuxShell(
        command: parsed['command'] as String? ?? '',
        workDir: parsed['work_dir'] as String?,
        timeoutMs: (parsed['timeout_ms'] as num?)?.toInt() ?? 30000,
        translateKey: _folio.tKey,
      );
      await reply(res.ok, res.outputText);
      return;
    }
    final res = await BistreHostBridge.runComputerUseAction(
      parsed,
      translateKey: _folio.tKey,
    );
    await reply(
      res['ok'] as bool? ?? false,
      res['outputText'] as String? ?? '',
      image: res['imageBase64'] as String?,
    );
  }

  Future<void> _syncAndroidPower(AndroidPowerState state, String tag) async {
    await _folio.nonFatalVoid(tag, () async {
      _ses.powerStatus = await _gw.setAndroidPowerState(
        fgsActive: state.fgsActive,
        batteryUnrestricted: state.batteryUnrestricted,
      );
    });
    _folio.notify(StoreMask.session);
  }

  Future<void> _requestAndroidPowerPerm(
    Future<AndroidPowerState> Function() request,
    String tag,
  ) async {
    final state = await request();
    if (_ses.disposed) return;
    _ses.chatState.androidPowerState = state;
    await _syncAndroidPower(state, tag);
  }

  Future<void> requestAndroidBatteryUnrestricted() => _requestAndroidPowerPerm(
    BistrePowerGuardHost.requestIgnoreBatteryOptimizations,
    'android_battery_state',
  );

  Future<void> setAndroidKeepReadyInBackground(bool enabled) async {
    _ses.chatState.androidKeepReadyInBackground = enabled;
    await _folio.applySettingMutation(
      EngineSettingMutation.boolValue('android_keep_ready', enabled),
    );
    if (enabled &&
        BistrePowerGuardHost.isAndroid &&
        !_ses.chatState.androidPowerState.notificationsEnabled) {
      await requestAndroidNotificationPermission();
    }
    await syncAndroidService();
    _folio.notify(StoreMask.session);
  }

  Future<void> refreshAndroidHostStates() async {
    if (!BistrePowerGuardHost.isAndroid) return;
    final (power, termux, a11y) = await (
      BistrePowerGuardHost.getAndroidPowerState(),
      BistrePowerGuardHost.getTermuxStatus(),
      BistrePowerGuardHost.getAccessibilityStatus(),
    ).wait;
    if (_ses.disposed) return;
    _ses.chatState
      ..androidPowerState = power
      ..androidTermuxStatus = termux
      ..androidAccessibilityStatus = a11y;
    await _syncAndroidPower(power, 'android_power_sync');
  }

  Future<void> requestAndroidNotificationPermission() =>
      _requestAndroidPowerPerm(
        BistrePowerGuardHost.requestNotificationPermission,
        'android_notif_perm',
      );

  Future<AndroidTermuxPermissionResult> requestAndroidTermuxPermission() async {
    final res = await BistrePowerGuardHost.requestTermuxPermission();
    if (!_ses.disposed) {
      _ses.chatState.androidTermuxStatus = res.termuxStatus;
      _folio.notify(StoreMask.session);
    }
    return res;
  }

  Future<void> syncAndroidService() async {
    if (!BistrePowerGuardHost.isAndroid) return;
    final activeThreads = _ses.activeRunThreadIds();
    final pendingOnly = _ses
        .pendingStartThreadIds(_folio.now())
        .where((t) => !activeThreads.contains(t))
        .length;
    final waiting = activeThreads
        .where(
          (t) =>
              _folio.agentRunController.threadRunState(t) ==
              ThreadRunState.awaitingApproval,
        )
        .length;
    final activeBg = _ses.chatState.backgroundTasks
        .where((t) => t.status == 'running')
        .length;
    final plan = androidServicePlan(
      liveRuns: activeThreads.length,
      waitingForApproval: waiting,
      keepAwake: _prefs.settings.keepAwakeWhileRunning,
      startingRuns: pendingOnly,
      activeBackgroundTasks: activeBg,
      keepReadyInBackground: _ses.chatState.androidKeepReadyInBackground,
      dictatingActive: _med.dictatingActive,
      liveVoiceActive: _med.liveVoiceSessionId != null,
      liveVoiceConnecting: _med.liveVoiceConnecting,
      speakingActive: _med.speakingNodeId != null,
    );
    final state = plan.run
        ? await BistrePowerGuardHost.startAndroidAgentService(
            activeCount: plan.activeCount,
            holdLocks: plan.holdLocks,
            keepReady: plan.keepReady,
            needsMic: plan.needsMic,
            needsMediaPlayback: plan.needsMediaPlayback,
            summary: _prefs.settings.maskWindowTitleAndNotifications
                ? _folio.tKey(L10nKey.appTitle)
                : plan.keepReady
                ? _folio.tKey(L10nKey.agentNotifReadyBackground)
                : (_ts.activeThread?.title ?? _ts.defaultThreadTitle),
          )
        : await BistrePowerGuardHost.stopAndroidAgentService();
    if (_ses.disposed) return;
    _ses.chatState.androidPowerState = state;
    await _folio.nonFatalVoid('android_fgs_sync', () async {
      _ses.powerStatus = await _gw.setAndroidPowerState(
        fgsActive: state.fgsActive,
        batteryUnrestricted: state.batteryUnrestricted,
      );
      _folio.notify(StoreMask.session);
    });
  }

  void syncAndroidVoiceService() {
    final live = _med.liveVoiceSessionId != null || _med.liveVoiceConnecting;
    final flags =
        ((_med.dictatingActive || live) ? 1 : 0) |
        ((_med.speakingNodeId != null || live) ? 2 : 0);
    if (flags == _ses.lastAndroidVoiceFlags) return;
    _ses.lastAndroidVoiceFlags = flags;
    if (BistrePowerGuardHost.isAndroid) unawaited(syncAndroidService());
  }
}
