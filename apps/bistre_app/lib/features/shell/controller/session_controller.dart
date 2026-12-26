import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/api.dart' show reclaimIdleMemoryIfAvailable;
import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/android_host_contract.dart';
import '../../../platform/calm_chime.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/pasted_file_staging.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/plain_preview.dart';
import '../../chat/markdown/markdown_folio_view.dart';
import '../../chat/timeline/tool_args_cache.dart';
import '../../chat/timeline/tool_timeline_view.dart';
import '../../subagents/subagent_models.dart'
    show hasActiveThreadSubagentActivity, isSubagentToolRef;
import 'folio_controller.dart';
import 'folio_controller_base.dart';
import 'kv_persistence_helper.dart';
import 'stores/render_projection_sync.dart'
    show renderProjectionKeyFor, seedThreadRenderProjection;
import 'stores/thread_workspace_helpers.dart';

/// Direct boot, shutdown, event-stream, agent-run, steering, host-handoff,
/// attachments, and voice/media session controller.
class SessionController {
  SessionController(this._folio);

  final FolioController _folio;

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  MediaVoiceStore get _med => _folio.media;
  UiPrefsStore get _prefs => _folio.prefs;

  int _ttsEpoch = 0;
  ({String threadId, int rev})? _pendingViewedRev;

  // --- Boot, Reconnect, Safe Mode & Shutdown ---

  BootState get bootState => _ses.bootState;
  bool get _inactive => _ses.disposed || _ses.engineShutDown;

  Future<void> retryBootstrap({
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
  }) async {
    final dir = _ses.bootDataDir;
    if (dir == null) return;
    _ses.bootState = BootState.loading;
    _folio.notify(StoreMask.session);
    await bootstrap(
      dir,
      deferPostBoot: deferPostBoot,
      restoreMainWindowBounds: restoreMainWindowBounds,
    );
  }

  void _subscribeEvents() {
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
    try {
      await _gw.reconnectEventStream();
    } catch (e) {
      if (_inactive) return;
      _ses.markEventStreamDisconnected(
        'diag.daemon.disconnected',
        detail: FolioControllerBase.extractDiagDetail(e),
      );
      _folio.notify();
      return;
    }
    if (_inactive) return;
    _ses.markEventStreamRestored();
    _subscribeEvents();
    _folio.notify();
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
    _ses.eventReconnectTimer = Timer(
      Duration(milliseconds: 250 << attempt),
      () {
        if (_inactive) return;
        _subscribeEvents();
        unawaited(reconcileAfterReconnect());
      },
    );
  }

  Future<void> _probeLowMemoryHost() async {
    final low = await detectLowMemoryHost();
    if (!low || _ses.disposed) return;
    _folio.setLowMemoryMode(true);
    configureImageCacheCap(lowMemory: true);
    unawaited(configureGpuResourceCacheCap(lowMemory: true));
  }

  void exitSafeMode() {
    final dir = _ses.bootDataDir;
    if (dir != null) CrashRecorder.clearStartupCrashes(dir);
    if (!_ses.safeMode) return;
    _ses.safeMode = false;
    unawaited(_prefs.hydrateCustomFonts());
    _folio.notify(StoreMask.session | StoreMask.prefsAppearance);
  }

  Future<void> bootstrap(
    String dataDir, {
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
    Future<void>? l10nReady,
    VoidCallback? onReadyPainted,
  }) async {
    _ses.bootDataDir = dataDir;
    _ses.workspaceConfigHydrated = false;
    _ses.safeMode = CrashRecorder.isSafeModeActive(dataDir);
    try {
      final sw = Stopwatch()..start();
      _ses.health = await _gw.init(dataDir);
      _ses.engineInitMs = sw.elapsedMilliseconds;
      _subscribeEvents();
      sw.reset();
      final snap = await SessionStore.loadBootPayload(
        gateway: _gw,
        initialHealth: _ses.health!,
        nodeWindowLimit: ThreadStore.kInitialNodesPageSize,
        onSnapshotFallback: (e) =>
            _folio.noteNonFatal('boot_snapshot_fallback', e),
      );
      _ses.bootSnapshotMs = sw.elapsedMilliseconds;
      if (_ses.disposed) return;
      _ses.health = snap.health;
      _ses.bootEventCursor = snap.eventCursor;
      applyUiPrefsKvBootstrap(
        _prefs,
        snap.uiPrefsJson,
        (e) => _folio.noteNonFatal('ui_prefs_at_launch', e),
      );
      _cat.applyDefaultModelsJson(
        snap.defaultModelsJson,
        (e) => _folio.noteNonFatal('default_models_at_launch', e),
      );
      _prefs.settings = snap.settings;
      _prefs.disabledThinkingLevels = _prefs.settings.disabledThinkingLevels
          .toSet();
      _prefs.sidebarOpen = _prefs.settings.sidebarOpen;
      _folio.sidebarOpenNotifier.value = _prefs.sidebarOpen;
      if (l10nReady != null) await l10nReady;
      await _folio.onLocaleSynced?.call(_prefs.settings.locale);
      _cat.providers = snap.providers;
      _cat.assistants = snap.assistants;
      _ts.threads = snap.threads;
      final freshAtLaunch =
          _prefs.uiPrefs.newChatOnLaunch &&
          _ts.threads.firstOrNull?.activeHeadNodeId != null;
      if (_ts.threads.isEmpty || freshAtLaunch) {
        final created = await _gw.createThread(
          _ts.defaultThreadTitle,
          'act',
          topic: 'general',
          assistantId: _cat.assistants.firstOrNull?.id ?? 'default_assistant',
        );
        _ts.threads = <EngineThread>[created, ..._ts.threads];
      }
      _ses.postBootDeferred = deferPostBoot;
      _ses.contextUsageDeferred = deferPostBoot;
      sw.reset();
      final firstThread = _ts.threads.first;
      await activateThread(
        firstThread,
        deferExtras: deferPostBoot,
        snapshot: snap.activeThreadId == firstThread.id ? snap : null,
      );
      _ses.threadActivateMs = sw.elapsedMilliseconds;
      _ses.lastDiagnosticKey = null;
      _ses.lastDiagnosticReason = null;
      _ses.bootState = BootState.ready;
      if (!_ses.safeMode) CrashRecorder.clearStartupCrashes(dataDir);
      _folio.notify(
        StoreMask.threadSwitch | StoreMask.provider | StoreMask.prefsAppearance,
      );
      _schedulePostFirstPaint(
        firstThread.id,
        _folio.threadEpoch,
        deferPostBoot,
        restoreMainWindowBounds: restoreMainWindowBounds,
        onReadyPainted: onReadyPainted,
      );
    } catch (e, stack) {
      debugPrint('[bistre] bootstrap failed: $e\n$stack');
      if (dataDir.isNotEmpty && dataDir != 'memory') {
        CrashRecorder.recordSync(dataDir, e, stack);
        CrashRecorder.recordStartupCrashSync(dataDir);
      }
      _ses.postBootDeferred = false;
      _ses.setDiagnosticFor(
        null,
        FolioControllerBase.extractDiagKey(e),
        detail: FolioControllerBase.extractDiagDetail(e),
      );
      _ses.bootState = BootState.failed;
      _folio.notify(StoreMask.sessionComposer);
    }
  }

  void _schedulePostFirstPaint(
    String threadId,
    int generation,
    bool defer, {
    bool restoreMainWindowBounds = true,
    VoidCallback? onReadyPainted,
  }) {
    void run() {
      if (_ses.disposed) return;
      _ses.postBootDeferred = false;
      _drainHostHandoffs(includeWorkspaceFolders: false);
      _folio.syncContextUsage();
      if (defer && isStillOn(threadId, generation)) {
        final pending = _pendingViewedRev;
        _pendingViewedRev = null;
        unawaited(
          markThreadViewed(
            threadId,
            historyRev: pending?.threadId == threadId ? pending!.rev : null,
          ),
        );
        maybeEnsureSubagentRunsLoaded();
      }
      unawaited(_probeLowMemoryHost());
      if (restoreMainWindowBounds && (Platform.isWindows || Platform.isLinux)) {
        final bounds = DesktopWindowBounds.tryParseJson(
          _prefs.settings.windowBoundsJson,
        );
        if (bounds != null) {
          unawaited(BistreDesktopHost.restoreWindowBounds(bounds));
        }
      }
      unawaited(_hydratePostBootMetadata(deferSecondary: defer));
    }

    if (!defer) {
      onReadyPainted?.call();
      run();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ses.disposed) {
        onReadyPainted?.call();
        Timer(Duration.zero, run);
      }
    });
  }

  /// Hydrates non-visible secondary metadata (power status, background tasks,
  /// workspace config, settings projection, assistant tools, pending update,
  /// wallet spend, storage stats, extended KV prefs, custom fonts) once,
  /// either after idle settle or on demand.
  Future<void> ensureSecondaryPostBootMetadataLoaded() {
    if (_inactive || _ses.secondaryMetadataLoaded) {
      return Future<void>.value();
    }
    return _ses.secondaryMetadataFuture ??= () async {
      _ses.secondaryMetadataTimer?.cancel();
      _ses.secondaryMetadataTimer = null;
      try {
        final activeTid = _ts.activeThread?.id;
        final prevProse = _prefs.loadedProseFontFamily;
        final prevMono = _prefs.loadedMonoFontFamily;
        final (power, bg, spend, stats) = await (
          _gw.powerGuardStatus(),
          _gw.listBackgroundTasks(threadId: activeTid),
          _gw.getWalletDailySpendMicros(),
          _gw.getStorageStats(),
        ).wait;
        if (_ses.disposed) return;
        final bgChanged = bg.isNotEmpty;
        final spendChanged = spend != _cat.walletDailySpendMicros;
        _ses.powerStatus = power;
        _ses.chatState.backgroundTasks = bg;
        _cat.walletDailySpendMicros = spend;
        _cat.storageStats = stats;
        await Future.wait([
          if (!_ses.workspaceConfigHydrated)
            _folio.threadController.loadAgentWorkspaceConfig(),
          _folio.settingsController.refreshSettingsProjection(notify: false),
          _folio.catalogController.loadAllAssistantTools(),
          _folio.catalogController.loadPendingUpdate(),
          _folio.settingsController.loadExtendedKvPrefs(),
          if (!_ses.safeMode) _prefs.hydrateCustomFonts(),
        ]);
        if (_ses.disposed) return;
        if (!_ses.workspaceConfigHydrated) {
          _ses.workspaceConfigHydrated = true;
          _drainHostHandoffs(includeWorkspaceFolders: true);
        }
        _ses.secondaryMetadataLoaded = true;
        final fontsChanged =
            prevProse != _prefs.loadedProseFontFamily ||
            prevMono != _prefs.loadedMonoFontFamily;
        if (bgChanged || spendChanged || fontsChanged || _prefs.settingsOpen) {
          _folio.notify(
            StoreMask.catalog |
                (bgChanged ? StoreMask.session : 0) |
                (fontsChanged ? StoreMask.prefsAppearance : 0),
          );
        }
        if (!_ses.disposed && BistrePowerGuardHost.isAndroid) {
          MarkdownFolioView.evictForIdle();
          unawaited(reclaimIdleMemoryIfAvailable());
        }
      } catch (e) {
        debugPrint('Bistre: deferred secondary metadata hydration skipped: $e');
      } finally {
        _ses.secondaryMetadataFuture = null;
      }
    }();
  }

  Future<void> _hydratePostBootMetadata({bool deferSecondary = false}) async {
    try {
      final activeTid = _ts.activeThread?.id;
      final snapshotSeq = _ses.nextRunSnapshotSeq();
      final (active, threadRun) = await (
        _gw.listAgentRuns(onlyActive: true, limit: 8),
        activeTid == null
            ? Future<List<EngineAgentRun>>.value(const <EngineAgentRun>[])
            : _gw.listAgentRuns(threadId: activeTid, limit: 1),
      ).wait;
      if (_ses.disposed) return;
      final activeChanged = applyRunsSnapshot(
        active,
        threadRun,
        snapshotSeq: snapshotSeq,
      );
      final changed = _ses.agentRuns.isNotEmpty;
      _ses.fullAgentRunsLoaded = false;
      if (activeChanged) _folio.notify(StoreMask.run);
      maybeEnsureSubagentRunsLoaded();
      final hydrateWorkspaceNow =
          !deferSecondary || _ses.pendingHostHandoffs.isNotEmpty;
      await Future.wait([
        restoreUnreadDone(),
        restorePendingApprovals(),
        if (hydrateWorkspaceNow)
          _folio.threadController.loadAgentWorkspaceConfig(),
      ]);
      if (_ses.disposed) return;
      if (hydrateWorkspaceNow) {
        _ses.workspaceConfigHydrated = true;
        _drainHostHandoffs(includeWorkspaceFolders: true);
      }
      if (!deferSecondary) {
        await ensureSecondaryPostBootMetadataLoaded();
      } else if (!_ses.secondaryMetadataLoaded &&
          _ses.secondaryMetadataFuture == null) {
        _ses.secondaryMetadataTimer?.cancel();
        _ses.secondaryMetadataTimer = Timer(
          SessionStore.kDeferredSecondaryMetadataDelay,
          () {
            _ses.secondaryMetadataTimer = null;
            if (!_inactive) unawaited(ensureSecondaryPostBootMetadataLoaded());
          },
        );
      }
      if (_ses.disposed) return;
      if (_prefs.settings.otaAutoCheck && !_ses.safeMode) {
        _ses.otaAutoCheckTimer?.cancel();
        _ses.otaAutoCheckTimer = Timer(SessionStore.kDeferredOtaCheckDelay, () {
          _ses.otaAutoCheckTimer = null;
          if (!_inactive && _prefs.settings.otaAutoCheck && !_ses.safeMode) {
            unawaited(
              _folio.catalogController.checkForUpdates(background: true),
            );
          }
        });
      }
      if (BistrePowerGuardHost.isAndroid) {
        _ses.chatState.androidKeepReadyInBackground =
            _prefs.settings.androidKeepReady;
        await refreshAndroidHostStates();
        if (_ses.chatState.androidKeepReadyInBackground ||
            _folio.hasAnyActiveRun) {
          await syncAndroidService();
        }
        BistrePowerGuardHost.attachPowerEventListener(
          (k) => unawaited(_gw.notifyPowerEvent(k)),
        );
        MarkdownFolioView.evictForIdle();
        unawaited(reclaimIdleMemoryIfAvailable());
      }
      if (!_ses.disposed && (changed || activeChanged)) {
        _folio.notify(
          StoreMask.catalog |
              (activeChanged
                  ? StoreMask.run
                  : (changed ? StoreMask.session : 0)),
        );
      }
    } catch (e) {
      debugPrint('Bistre: post-boot metadata hydration skipped: $e');
    }
  }

  Future<void> shutdownEngine() => _ses.engineShutdownFuture ??= () async {
    if (_ses.engineShutDown) return;
    _ses.engineShutDown = true;
    _ses.eventReconnectTimer?.cancel();
    _ses.otaAutoCheckTimer?.cancel();
    _ses.otaAutoCheckTimer = null;
    _ses.secondaryMetadataTimer?.cancel();
    _ses.secondaryMetadataTimer = null;
    await _folio.nonFatalVoid('shutdown_flush', () async {
      await _folio.threadController.flushPendingDraft();
      await _ts.transitions.awaitAllDraftSaves();
      await _folio.settingsController.persistCurrentWindowBounds();
      await _prefs.settingsSaveChain;
    });
    await _folio.nonFatalVoid('engine_shutdown', _gw.shutdown);
  }();

  // --- Host Handoffs & Android Power/Host ---

  AndroidPendingPickerResult? get lastRecoveredPickerResult =>
      _ses.lastRecoveredPickerResult;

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
    while (q.length >= AndroidHostContract.maxPendingHandoffs) {
      q.removeAt(0);
    }
    q.add(handoff);
    if (_ses.bootState == BootState.ready) {
      _drainHostHandoffs(includeWorkspaceFolders: _ses.workspaceConfigHydrated);
    }
  }

  void _drainHostHandoffs({required bool includeWorkspaceFolders}) {
    if (_ses.disposed ||
        _ses.bootState != BootState.ready ||
        _ses.pendingHostHandoffs.isEmpty) {
      return;
    }
    bool deferFolder(HostHandoff h) =>
        !includeWorkspaceFolders &&
        h.kind == HostHandoffKind.pickerResult &&
        h.pickerKind == AndroidHostContract.pickerKindFolder;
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
      _folio.threadController.insertDraftText(sharedTexts.join('\n\n'));
    }
  }

  void _applyPickerHandoff(AndroidPendingPickerResult result) {
    _ses.lastRecoveredPickerResult = result;
    switch (result.kind) {
      case AndroidHostContract.pickerKindFile:
        attachLocalFile(result.path);
      case AndroidHostContract.pickerKindFolder:
        unawaited(
          _folio.threadController.addAndActivateWorkspaceFolder(result.path),
        );
      default:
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
        if (target != null) await activateThread(target);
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
    final res = await BistreDesktopHost.runComputerUseAction(
      parsed,
      translateKey: _folio.tKey,
    );
    await reply(
      res['ok'] as bool? ?? false,
      res['outputText'] as String? ?? '',
      image: res['imageBase64'] as String?,
    );
  }

  bool get androidKeepReadyInBackground =>
      _ses.chatState.androidKeepReadyInBackground;
  AndroidPowerState get androidPowerState => _ses.chatState.androidPowerState;
  AndroidTermuxStatus get androidTermuxStatus =>
      _ses.chatState.androidTermuxStatus;
  AndroidAccessibilityStatus get androidAccessibilityStatus =>
      _ses.chatState.androidAccessibilityStatus;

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
        .where((t) => threadRunState(t) == ThreadRunState.awaitingApproval)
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

  void _syncAndroidVoiceService() {
    final live = _med.liveVoiceSessionId != null || _med.liveVoiceConnecting;
    final flags =
        ((_med.dictatingActive || live) ? 1 : 0) |
        ((_med.speakingNodeId != null || live) ? 2 : 0);
    if (flags == _ses.lastAndroidVoiceFlags) return;
    _ses.lastAndroidVoiceFlags = flags;
    if (BistrePowerGuardHost.isAndroid) unawaited(syncAndroidService());
  }

  // --- Active Provider/Model, Event Bus & Thread Activation ---

  EngineProvider? get activeProvider => _cat.resolveActiveProvider(
    activeThread: _ts.activeThread,
    activeAssistant: _folio.activeAssistant,
    settings: _prefs.settings,
  );

  String get activeModelId => _cat.resolveActiveModelId(
    activeThread: _ts.activeThread,
    activeAssistant: _folio.activeAssistant,
    selectedProvider: activeProvider,
    settings: _prefs.settings,
  );

  String get activeProviderModelDisplay {
    final p = activeProvider;
    if (p == null || !p.isReady) return '';
    final m = activeModelId;
    return m.isEmpty ? p.name : m;
  }

  void handleEngineEvent(BistreEvent event) {
    if (_ses.disposed || !_ses.acceptEventWatermark(event)) return;
    switch (event) {
      case RunStartedEvent():
        _ses.clearBackoffFor(event.threadId);
        BistreDesktopHost.clearFailureAlertForThread(event.threadId);
        onRunStarted(event.threadId, event.nodeId);
        if (!_ts.threads.any((t) => t.id == event.threadId)) {
          unawaited(_refreshAfterRun(event.threadId));
        }
        unawaited(syncAndroidService());
        unawaited(refreshRunsAndPower(preserveStarted: true));
        _folio.notify(StoreMask.run);
      case DeltaBatchEvent():
        if (_ses.backoffFor(event.threadId) != null) {
          _ses.clearBackoffFor(event.threadId);
          if (event.threadId == _ts.activeThread?.id) {
            _folio.notify(StoreMask.sessionComposer);
          }
        }
        for (final chunk in event.effectiveChunks) {
          onTextDelta(event.threadId, chunk.textDelta, chunk.nodeId);
        }
      case ThinkingDeltaEvent():
        onThinkingDelta(event.threadId, event.delta, event.nodeId);
      case RunStateChangedEvent() || PowerStatusChangedEvent():
        unawaited(refreshRunsAndPower());
      case SteeringQueueChangedEvent():
        unawaited(
          _folio.nonFatalVoid(
            'steering_refresh',
            () => reloadSteering(event.threadId),
          ),
        );
      case NodeCommittedEvent():
        onStepCommitted(event.node);
        _ts.bumpThreadRevision(event.node.threadId);
        if (!_ts.threads.any((t) => t.id == event.node.threadId)) {
          unawaited(_refreshAfterRun(event.node.threadId));
        }
        if (_ts.activeThread?.id == event.node.threadId) {
          final parentKey = event.node.parentId ?? '__root__';
          _ts.selectedChildIndex.remove(parentKey);
          _ts.branchSelectionVersion++;
          if (!_ts.hasNodeId(event.node.id) &&
              _ts.activeWindowLimit > ThreadStore.kFeedPage) {
            _ts.activeWindowLimit += 1;
          }
          _ts.renderProjectionKey = null;
          _ts.transitions.invalidateBranch();
          if (_folio.threadController.hasInFlightTodoRefresh) {
            unawaited(_folio.threadController.refreshTodos());
          }
          _folio.notify(StoreMask.threadCtx);
        }
      case RunFinishedEvent():
        onRunFinished(event.threadId, event.nodeId, cancelled: event.cancelled);
        _ts.bumpThreadRevision(event.threadId);
        unawaited(syncAndroidService());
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
        unawaited(_refreshAfterRun(event.threadId));
        _folio.notify(StoreMask.run);
      case DraftSavedEvent():
        break;
      case DiagnosticRaisedEvent():
        _ses.applyDiagnosticEvent(
          event,
          _ts.activeThread?.id,
          FolioControllerBase.extractDiagReason,
        );
        recordUiLog(
          'warn',
          'event_diag',
          '${event.key} ${event.detailCode ?? ''}'.trim(),
        );
        _folio.notify(StoreMask.sessionComposer);
      case LiveVoiceStateEvent():
        handleLiveVoiceStateEvent(event);
      case LiveVoiceTranscriptEvent():
        handleLiveVoiceTranscriptEvent(event);
      case LiveVoiceAudioEvent():
        handleLiveVoiceAudioEvent(event);
      case HostActionRequestedEvent():
        unawaited(handleHostActionRequested(event));
      case ToolApprovalRequestedEvent() || ToolExecutionUpdatedEvent():
        onToolActivityEvent(event);
      case UpdateDownloadProgressEvent():
        _folio.updateDownloadProgress.value = event.progress;
      case BackgroundTaskUpdatedEvent():
        if (_ts.activeThread == null ||
            event.task.threadId == _ts.activeThread!.id) {
          _ses.upsertBackgroundTask(event.task);
          unawaited(syncAndroidService());
          _folio.notify(StoreMask.session);
        }
      case GoalUpdatedEvent():
        if (_ts.activeThread?.id == event.threadId) {
          _ses.applyGoalUpdate(event);
          _folio.notify(StoreMask.session);
        }
      case EventsLaggedEvent():
        recordUiLog('warn', 'event_bus', 'events_lagged');
        unawaited(_reconcileEventsLagged());
      case WindowActionRequestedEvent():
        unawaited(() async {
          if (event.action == 'quit') {
            await shutdownEngine();
            await BistreDesktopHost.quitWindow();
          }
        }());
      case EventStreamRestoredEvent():
        _ses.markEventStreamRestored();
        unawaited(reconcileAfterReconnect());
        _folio.notify(StoreMask.sessionComposer);
      case SubagentTranscriptUpdatedEvent(:final subRunId) ||
          SubagentMailboxUpdatedEvent(:final subRunId):
        _ses.bumpSubagentTranscriptRevision(subRunId);
        if (!_ses.agentRuns.any(
          (r) => r.id == subRunId || r.subRunId == subRunId,
        )) {
          maybeEnsureSubagentRunsLoaded(forceRefresh: true);
        }
      case ContextStateInvalidatedEvent():
        if (event.threadId == null || event.threadId == _ts.activeThread?.id) {
          _folio.invalidateContextUsage();
          if (event.domain == 'skills') runRefreshSkillsState(_folio);
          _folio.notify(StoreMask.threadCtx);
        }
      case UnknownEngineEvent():
        debugPrint('Ignoring unknown engine event kind: ${event.kind}');
    }
  }

  Future<void> _reconcileEventsLagged() async {
    final tid = _ts.activeThread?.id;
    await Future.wait<void>(<Future<void>>[
      if (tid != null)
        _refreshAfterRun(tid)
      else
        _gw.listThreads().then((list) {
          if (!_ses.disposed) _ts.threads = list;
        }),
      reconcileLiveRuns(),
      restorePendingApprovals(),
      refreshBackgroundTasks(notifyOnComplete: false),
      if (tid != null) ...<Future<void>>[
        refreshChatActionState(notifyOnComplete: false),
        _folio.threadController.refreshThreadGrounding(notifyOnComplete: false),
        _folio.threadController.refreshTodos(notifyOnComplete: false),
        _folio.catalogController.refreshCheckpoints(),
        _folio.catalogController.refreshChatFiles(notifyOnComplete: false),
      ],
    ]);
    _ses.bumpSubagentTranscriptRevision();
    _folio.notify(StoreMask.threadSwitch | StoreMask.catalog);
  }

  Future<void> _refreshAfterRun(String threadId) => _folio.guardVoid(() async {
    final active = _ts.activeThread?.id == threadId;
    final generation = _folio.threadEpoch;
    final snapshotSeq = _ses.nextRunSnapshotSeq();
    final (
      threads,
      spend,
      health,
      stats,
      activeRuns,
      recentRuns,
      power,
      snap,
    ) = await (
      _gw.listThreads(),
      _gw.getWalletDailySpendMicros(),
      _gw.getHealth(),
      _gw.getStorageStats(),
      _gw.listAgentRuns(onlyActive: true),
      _gw.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
      _gw.powerGuardStatus(),
      active
          ? _gw.loadThreadSnapshot(
              EngineThreadSnapshotRequest(
                threadId: threadId,
                nodeWindowLimit: _ts.activeWindowLimit < ThreadStore.kFeedPage
                    ? ThreadStore.kFeedPage
                    : _ts.activeWindowLimit,
                selectedChildren: Map<String, int>.of(_ts.selectedChildIndex),
                showThinkingCards: _prefs.uiPrefs.showThinkingCards,
                showToolCards: _prefs.uiPrefs.showToolCards,
                isStreaming: _folio.isThreadStreaming(threadId),
                includeThreadSummary: _prefs.workbenchOpen,
              ),
            )
          : Future<EngineThreadSnapshot?>.value(),
    ).wait;
    _ts
      ..threads = threads
      ..syncActiveThreadFromList();
    _cat.walletDailySpendMicros = spend;
    _ses.health = health;
    _cat.storageStats = stats;
    final activeChanged = applyRunsSnapshot(
      activeRuns,
      recentRuns,
      snapshotSeq: snapshotSeq,
      preserveStarted: true,
    );
    _ses.powerStatus = power;
    if (snap != null && isStillOn(threadId, generation)) {
      final activeThread = _ts.activeThread;
      if (activeThread != null) {
        _ts.commitThreadSnapshot(
          activeThread,
          snap,
          preserveBranchSelection: true,
        );
        _cat.library.checkpointsSlot.succeed(threadId);
        _cat.library.chatFiles = snap.chatFiles;
        _cat.library.chatFilesSlot.succeed(threadId);
        _ses.setPendingSteeringFor(threadId, snap.pendingSteering);
        _ses.chatState
          ..excluded = snap.excludedNodeIds.toSet()
          ..goal = snap.goal
          ..threadPersistentOverride = snap.persistentOverride
          ..backgroundTasks = snap.backgroundTasks;
        seedThreadRenderProjection(_folio, threadId, snap.renderProjection);
      }
    }
    _folio.notify(
      StoreMask.thread |
          StoreMask.catalog |
          (activeChanged
              ? StoreMask.run
              : (snap != null ? StoreMask.sessionComposer : StoreMask.session)),
    );
  }, threadId: threadId);

  bool isStillOn(String threadId, int generation) =>
      _folio.isCurrentEpoch(generation) && _ts.activeThread?.id == threadId;

  Future<void> activateThread(
    EngineThread thread, {
    bool deferExtras = false,
    EngineBootSnapshot? snapshot,
  }) async {
    final token = _ts.transitions.beginSwitch(thread.id);
    _ts.ensureOpenTab(thread.id);
    if (snapshot == null) {
      if (!deferExtras) _ses.contextUsageDeferred = false;
      unawaited(_folio.threadController.flushPendingDraft());
    }
    try {
      if (snapshot != null) {
        var proj = snapshot.activeRenderProjection;
        if (proj == null || proj.threadId != thread.id) {
          final fetched = await _loadInitialProjection(
            thread.id,
            limit: snapshot.activeNodes.length > ThreadStore.kFeedPage
                ? snapshot.activeNodes.length
                : ThreadStore.kFeedPage,
          );
          if (!_ts.transitions.isCurrentToken(token) || _ses.disposed) return;
          proj =
              (fetched == null ||
                  (fetched.rows.isEmpty && snapshot.activeNodes.isNotEmpty))
              ? null
              : fetched;
        }
        _finalizeThreadCommit(
          thread,
          token.epoch,
          steering: snapshot.activePendingSteering,
          excluded: snapshot.activeExcludedNodeIds,
          goal: snapshot.activeGoal,
          persistentOverride: snapshot.activePersistentOverride,
          backgroundTasks: snapshot.activeBackgroundTasks,
          renderProjection: proj,
          historyRev: snapshot.activeHistoryRev,
          deferExtras: deferExtras,
          commitStore: () {
            _ts.commitSnapshot(thread, snapshot, renderProjection: proj);
            if (proj != null && proj.threadId == thread.id) {
              _ts.renderProjectionKey = renderProjectionKeyFor(
                _folio,
                thread.id,
              );
            }
          },
        );
      } else {
        await _ts.transitions.awaitDraftSave(thread.id);
        if (!_ts.transitions.isCurrentToken(token) || _ses.disposed) return;
        final query = _folio.search.query;
        final snap = await _gw.loadThreadSnapshot(
          EngineThreadSnapshotRequest(
            threadId: thread.id,
            nodeWindowLimit: ThreadStore.kFeedPage,
            showThinkingCards: _prefs.uiPrefs.showThinkingCards,
            showToolCards: _prefs.uiPrefs.showToolCards,
            isStreaming: _folio.isThreadStreaming(thread.id),
            includeThreadSummary: _prefs.workbenchOpen,
            searchQuery: query.isNotEmpty ? query : null,
          ),
        );
        if (!_ts.transitions.isCurrentToken(token) || _ses.disposed) return;
        _finalizeThreadCommit(
          thread,
          token.epoch,
          steering: snap.pendingSteering,
          excluded: snap.excludedNodeIds,
          goal: snap.goal,
          persistentOverride: snap.persistentOverride,
          backgroundTasks: snap.backgroundTasks,
          chatFiles: snap.chatFiles,
          renderProjection: snap.renderProjection,
          historyRev: snap.historyRev,
          deferExtras: deferExtras,
          commitStore: () => _ts.commitThreadSnapshot(thread, snap),
        );
        if (snap.searchHits != null && _folio.search.query == query) {
          _folio.threadController.refreshInlineFindMatches(
            hits: snap.searchHits,
          );
        }
      }
      if (_ts.transitions.isCurrentToken(token)) _folio.syncChatFolder();
    } finally {
      _ts.transitions.finishSwitch(token);
    }
  }

  void _finalizeThreadCommit(
    EngineThread thread,
    int generation, {
    required List<EngineSteeringMessage> steering,
    required List<String> excluded,
    required EngineThreadGoal? goal,
    required bool? persistentOverride,
    required List<EngineBackgroundTask> backgroundTasks,
    List<EngineChatFile>? chatFiles,
    required EngineRenderProjection? renderProjection,
    required int historyRev,
    required bool deferExtras,
    required VoidCallback commitStore,
  }) {
    final prevThreadId = _ts.activeThread?.id;
    if (prevThreadId != null && prevThreadId != thread.id) {
      MarkdownFolioView.clearParseCache();
    }
    swapLiveTurnFor(prevThreadId, thread.id);
    _ses.unreadDone.remove(thread.id);
    _ses.activeThreadId = thread.id;
    _cat.activeAssistantId = thread.assistantId;
    commitStore();
    _cat.library.checkpointsSlot.succeed(thread.id);
    if (chatFiles != null) {
      _cat.library.chatFiles = chatFiles;
      _cat.library.chatFilesSlot.succeed(thread.id);
    }
    _ses.setPendingSteeringFor(thread.id, steering);
    _ses.chatState
      ..excluded = excluded.toSet()
      ..goal = goal
      ..threadPersistentOverride = persistentOverride
      ..backgroundTasks = backgroundTasks
      ..sideQuestion = ''
      ..sideAnswer = null;
    if (renderProjection != null) {
      seedThreadRenderProjection(_folio, thread.id, renderProjection);
    }
    _folio.syncContextUsage();
    if (deferExtras) {
      _pendingViewedRev = (threadId: thread.id, rev: historyRev);
    } else if (isStillOn(thread.id, generation)) {
      _pendingViewedRev = null;
      unawaited(markThreadViewed(thread.id, historyRev: historyRev));
      maybeEnsureSubagentRunsLoaded();
    }
  }

  Future<EngineRenderProjection?> _loadInitialProjection(
    String threadId, {
    int limit = ThreadStore.kFeedPage,
  }) async {
    try {
      return await _gw.getThreadRenderProjection(
        EngineRenderProjectionRequest(
          threadId: threadId,
          showThinkingCards: _prefs.uiPrefs.showThinkingCards,
          showToolCards: _prefs.uiPrefs.showToolCards,
          isStreaming: _folio.isThreadStreaming(threadId),
          limit: limit,
        ),
      );
    } on Object catch (e) {
      _folio.noteNonFatal('render_projection', e);
      return null;
    }
  }

  // --- Agent Runs, Steering, Approvals, Background Tasks & Diagnostics ---

  bool isExcluded(String nodeId) => _ses.chatState.excluded.contains(nodeId);
  EngineThreadGoal? get threadGoal => _ses.chatState.goal;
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
  List<ToolActivityEntry> get toolActivities =>
      _ses.toolActivitiesByThread[_ts.activeThread?.id] ??
      const <ToolActivityEntry>[];

  bool applyRunsSnapshot(
    List<EngineAgentRun> active,
    List<EngineAgentRun> recent, {
    required int snapshotSeq,
    bool preserveStarted = false,
  }) {
    final activeChanged = _ses.applyAgentRunsSnapshot(
      active,
      recent,
      snapshotSeq: snapshotSeq,
      now: _folio.now(),
      preserveStarted: preserveStarted,
    );
    final activeTid = _ts.activeThread?.id;
    for (final tid in _ses.activeRunThreadIds()) {
      final run = _ses.activeRunForThread(tid);
      if (run != null) {
        _seedTurnBufferForRun(run, isActiveThread: tid == activeTid);
      }
    }
    return activeChanged;
  }

  void _seedTurnBufferForRun(
    EngineAgentRun run, {
    required bool isActiveThread,
    String? nodeIdOverride,
  }) {
    final tid = run.threadId;
    final nodeId = (nodeIdOverride != null && nodeIdOverride.isNotEmpty)
        ? nodeIdOverride
        : (run.rootNodeId ?? '');
    final startedAtMs = run.createdAtMs > 0
        ? run.createdAtMs
        : _folio.now().millisecondsSinceEpoch;
    if (isActiveThread) {
      final current = _folio.liveTurn.value;
      if (current != null && current.threadId == tid) return;
      final stored = _ses.backgroundTurns.remove(tid);
      _folio.liveTurn
        ..start(
          tid,
          stored != null && stored.nodeId.isNotEmpty ? stored.nodeId : nodeId,
          runStartedAtMs: stored?.runStartedAtMs ?? startedAtMs,
        )
        ..seed(
          text: stored != null && stored.text.isNotEmpty
              ? stored.text
              : run.partialTextBuffer,
          thinking: stored != null && stored.thinking.isNotEmpty
              ? stored.thinking
              : run.partialThinkingBuffer,
          thinkingStartedAtMs: stored?.thinkingStartedAtMs,
        );
      return;
    }
    if (_ses.backgroundTurns.containsKey(tid)) return;
    _ses.backgroundTurns[tid] = BackgroundTurnBuffer(
      threadId: tid,
      nodeId: nodeId,
      runStartedAtMs: startedAtMs,
      initialText: run.partialTextBuffer,
      initialThinking: run.partialThinkingBuffer,
    );
  }

  Future<void> refreshRunsAndPower({bool preserveStarted = false}) =>
      _folio.nonFatalVoid('runs_power_refresh', () async {
        final snapshotSeq = _ses.nextRunSnapshotSeq();
        final (activeRuns, recentRuns, power) = await (
          _gw.listAgentRuns(onlyActive: true),
          _gw.listAgentRuns(limit: SessionStore.kAgentRunsPageLimit),
          _gw.powerGuardStatus(),
        ).wait;
        if (_ses.disposed) return;
        final activeChanged = applyRunsSnapshot(
          activeRuns,
          recentRuns,
          snapshotSeq: snapshotSeq,
          preserveStarted: preserveStarted,
        );
        _ses.fullAgentRunsLoaded = true;
        _ses.powerStatus = power;
        _folio.notify(activeChanged ? StoreMask.run : StoreMask.session);
      });

  Future<void> resolveIndeterminateRun(
    String runId, {
    required bool confirmCompleted,
  }) => _folio.guardVoid(() async {
    await _gw.resolveIndeterminateRun(
      runId: runId,
      confirmCompleted: confirmCompleted,
    );
    await refreshRunsAndPower();
  });

  ThreadRunState threadRunState(String threadId) {
    final activeRun = _ses.activeRunForThread(threadId);
    if (activeRun != null) {
      final waiting =
          (_ses.toolActivitiesByThread[threadId]?.any(
                (e) => e.status == 'awaiting_approval',
              ) ??
              false) ||
          activeRun.status == 'waiting_approval';
      return waiting ? ThreadRunState.awaitingApproval : ThreadRunState.running;
    }
    if (_ses.hasPendingRunStart(threadId, _folio.now())) {
      return ThreadRunState.running;
    }
    if (_ses.unreadDone.contains(threadId)) {
      return _latestRunOf(threadId)?.status == 'failed'
          ? ThreadRunState.failed
          : ThreadRunState.doneUnread;
    }
    return ThreadRunState.idle;
  }

  EngineAgentRun? _latestRunOf(String threadId) {
    EngineAgentRun? latest;
    for (final run in _ses.agentRuns) {
      if (run.threadId != threadId) continue;
      if (latest == null || run.updatedAtMs > latest.updatedAtMs) latest = run;
    }
    return latest;
  }

  EngineAgentRun? get interruptedRun {
    final tid = _ts.activeThread?.id;
    if (tid == null || _folio.isThreadStreaming(tid)) return null;
    final run = _latestRunOf(tid);
    if (run == null ||
        run.errorKey != 'diag.run.interrupted' ||
        _ses.dismissedInterruptions.contains(run.id)) {
      return null;
    }
    return run;
  }

  void dismissInterruptedRun() {
    final run = interruptedRun;
    if (run == null) return;
    _ses.dismissedInterruptions.add(run.id);
    _folio.notify(StoreMask.sessionComposer);
  }

  Future<void> retryInterruptedRun() async {
    final run = interruptedRun, lastUser = _folio.lastVisibleByRole('user');
    if (run == null || lastUser == null) return;
    dismissInterruptedRun();
    await _folio.guardVoid(
      () =>
          _gw.regenerateReply(threadId: run.threadId, userNodeId: lastUser.id),
    );
  }

  void onRunStarted(String threadId, String nodeId) {
    final nowMs = _folio.now().millisecondsSinceEpoch;
    final isNewRun = !_ses.hasActiveRunForThread(threadId);
    _ses.clearPendingRunStart(threadId);
    _ses.upsertStartedRun(threadId, nodeId, nowMs);
    _ses.unreadDone.remove(threadId);
    if (isNewRun) _ses.toolActivitiesByThread.remove(threadId);
    if (threadId == _ts.activeThread?.id) {
      _folio.liveTurn.start(threadId, nodeId);
    } else {
      _ses.backgroundTurns[threadId] = BackgroundTurnBuffer(
        threadId: threadId,
        nodeId: nodeId,
        runStartedAtMs: nowMs,
      );
    }
  }

  void onStepCommitted(EngineNode node) {
    if (node.role != 'assistant' ||
        !_ses.hasActiveRunForThread(node.threadId)) {
      return;
    }
    final live = _folio.liveTurn.value;
    if (live != null && live.threadId == node.threadId) {
      _folio.liveTurn.start(
        live.threadId,
        live.nodeId,
        runStartedAtMs: live.runStartedAtMs,
      );
    }
    _ses.backgroundTurns[node.threadId]?.clearBuffers();
  }

  void _appendTurnDelta(
    String threadId,
    String delta,
    String nodeId, {
    required bool thinking,
  }) {
    final isActive = _ts.activeThread?.id == threadId;
    if (_folio.liveTurn.value?.threadId != threadId &&
        !_ses.backgroundTurns.containsKey(threadId)) {
      final run = _ses.activeRunForThread(threadId);
      if (run == null) return;
      _seedTurnBufferForRun(
        run,
        isActiveThread: isActive,
        nodeIdOverride: nodeId,
      );
    }
    if (_folio.liveTurn.value?.threadId == threadId) {
      thinking
          ? _folio.liveTurn.appendThinking(threadId, delta, nodeId: nodeId)
          : _folio.liveTurn.appendText(threadId, delta, nodeId: nodeId);
      return;
    }
    final turn = _ses.backgroundTurns[threadId];
    if (turn == null ||
        (nodeId.isNotEmpty &&
            turn.nodeId.isNotEmpty &&
            turn.nodeId != nodeId)) {
      return;
    }
    thinking ? turn.appendThinking(delta) : turn.appendText(delta);
  }

  void onTextDelta(String threadId, String delta, String nodeId) =>
      _appendTurnDelta(threadId, delta, nodeId, thinking: false);

  void onThinkingDelta(String threadId, String delta, String nodeId) =>
      _appendTurnDelta(threadId, delta, nodeId, thinking: true);

  Future<void> markThreadViewed(String threadId, {int? historyRev}) =>
      _folio.nonFatalVoid('thread_viewed', () async {
        final rev = historyRev ?? await _gw.threadHistoryRev(threadId);
        await _gw.setKvMeta('thread.last_viewed_rev:$threadId', '$rev');
      });

  Future<void> restoreUnreadDone() async {
    final entries = await _folio.runNonFatal(
      'unread_restore',
      _gw.listUnreadDoneSummary,
      const <EngineUnreadDoneEntry>[],
    );
    if (_ses.disposed || entries.isEmpty) return;
    final activeId = _ts.activeThread?.id;
    var added = false;
    for (final entry in entries) {
      if (!entry.hasViewedRev || entry.threadId == activeId) continue;
      if (entry.latestRev > entry.lastViewedRev &&
          _ses.unreadDone.add(entry.threadId)) {
        added = true;
      }
    }
    if (added) _folio.notify(StoreMask.session | StoreMask.sidebarRun);
  }

  bool onRunFinished(
    String threadId,
    String nodeId, {
    required bool cancelled,
  }) {
    final now = _folio.now();
    final activeRun = _ses.activeRunForThread(threadId);
    final hadPending = _ses.hasPendingRunStart(threadId, now);
    final hadBuffer =
        _folio.liveTurn.value?.threadId == threadId ||
        _ses.backgroundTurns.containsKey(threadId);
    if (activeRun == null && !hadPending && !hadBuffer) return false;
    final expectedNodeId =
        activeRun?.rootNodeId ??
        (_folio.liveTurn.value?.threadId == threadId
            ? _folio.liveTurn.value?.nodeId
            : _ses.backgroundTurns[threadId]?.nodeId) ??
        '';
    if (nodeId.isNotEmpty &&
        expectedNodeId.isNotEmpty &&
        expectedNodeId != nodeId) {
      return false;
    }
    _ses.endLiveRun(threadId, now: now);
    if (threadId == _ts.activeThread?.id) {
      unawaited(markThreadViewed(threadId));
    } else if (!cancelled) {
      _ses.unreadDone.add(threadId);
    }
    return true;
  }

  Future<void> ensureAgentRunsLoaded() async {
    if (_ses.fullAgentRunsLoaded) return;
    _ses.fullAgentRunsLoaded = true;
    await refreshRunsAndPower();
  }

  bool activeThreadHasSubagentActivity() =>
      hasActiveThreadSubagentActivity(_folio);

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
          unawaited(_folio.catalogController.refreshCheckpoints());
        }
        if (event.threadId == _ts.activeThread?.id &&
            _isMutatingTodoToolEvent(event)) {
          unawaited(_folio.threadController.refreshTodos());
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
      maybeEnsureSubagentRunsLoaded(forceRefresh: force);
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

  void maybeEnsureSubagentRunsLoaded({bool forceRefresh = false}) {
    if (_ses.disposed) return;
    if (forceRefresh) {
      _ses.fullAgentRunsLoaded = true;
      unawaited(refreshRunsAndPower());
      return;
    }
    if (!_ses.fullAgentRunsLoaded && activeThreadHasSubagentActivity()) {
      unawaited(ensureAgentRunsLoaded());
    }
  }

  Future<void> reconcileAfterReconnect() async {
    if (_ses.disposed || _ses.engineShutDown) return;
    final activeTid = _ts.activeThread?.id;
    await Future.wait<void>(<Future<void>>[
      restorePendingApprovals(),
      refreshRunsAndPower(),
      if (activeTid != null) _folio.reloadActiveNodes(activeTid),
      if (activeTid != null)
        _folio.nonFatalVoid(
          'reconnect_steering',
          () => reloadSteering(activeTid),
        ),
    ]);
    _folio.notify(StoreMask.run | (activeTid != null ? StoreMask.thread : 0));
  }

  Future<void> reconcileLiveRuns() async {
    await _folio.refreshAgentRuns();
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
      handleEngineEvent(ev);
    }
  }

  Future<void> onAppResumed() async {
    if (_ses.bootState != BootState.ready) return;
    final isAndroid = BistrePowerGuardHost.isAndroid;
    await Future.wait<void>(<Future<void>>[
      _folio.nonFatalVoid(
        'app_resumed',
        () => _gw.notifyPowerEvent('app_resumed'),
      ),
      reconcileLiveRuns(),
      restorePendingApprovals(),
      if (isAndroid) refreshAndroidHostStates(),
    ]);
    if (!_ses.disposed && isAndroid) await syncAndroidService();
  }

  void swapLiveTurnFor(String? previousThreadId, String nextThreadId) {
    _folio.liveTurn.flush();
    final current = _folio.liveTurn.value;
    if (previousThreadId != null &&
        current != null &&
        current.threadId == previousThreadId &&
        _ses.hasActiveRunForThread(previousThreadId)) {
      _ses.backgroundTurns[previousThreadId] = BackgroundTurnBuffer(
        threadId: current.threadId,
        nodeId: current.nodeId,
        runStartedAtMs: current.runStartedAtMs,
        thinkingStartedAtMs: current.thinkingStartedAtMs,
        initialText: current.text,
        initialThinking: current.thinking,
      );
    }
    final activeRun = _ses.activeRunForThread(nextThreadId);
    if (activeRun == null) {
      if (current != null && current.threadId != nextThreadId) {
        _folio.liveTurn.clear();
      }
      return;
    }
    _seedTurnBufferForRun(activeRun, isActiveThread: true);
  }

  static String _clipPayload(String text, int max) =>
      text.length > max ? text.substring(0, wholeUnits(text, max)) : text;

  void recordToolActivityFor(ToolActivityEntry entry) {
    final diff = entry.diffText;
    final needsCap =
        entry.outputText.length > kMaxToolActivityOutputChars ||
        entry.argumentsJson.length > kMaxToolActivityArgsChars ||
        (diff != null && diff.length > kMaxToolActivityDiffChars);
    final capped = needsCap
        ? entry.copyWithPayloads(
            argumentsJson: _clipPayload(
              entry.argumentsJson,
              kMaxToolActivityArgsChars,
            ),
            outputText: _clipPayload(
              entry.outputText,
              kMaxToolActivityOutputChars,
            ),
            diffText: diff == null
                ? null
                : _clipPayload(diff, kMaxToolActivityDiffChars),
          )
        : entry;
    final list = List<ToolActivityEntry>.of(
      _ses.toolActivitiesByThread.remove(entry.threadId) ??
          const <ToolActivityEntry>[],
    );
    final idx = list.indexWhere(
      (e) => e.id == capped.id && e.runId == capped.runId,
    );
    if (idx >= 0) {
      list[idx] = capped;
    } else {
      list.add(capped);
      if (list.length > kMaxToolActivitiesPerThread) list.removeAt(0);
    }
    _ses.toolActivitiesByThread[entry.threadId] = list;
    _folio.notify(StoreMask.session | StoreMask.feed | StoreMask.sidebarRun);
    if (entry.status == 'awaiting_approval' || idx >= 0) {
      unawaited(syncAndroidService());
    }
  }

  void recordToolActivity(ToolActivityEntry entry) =>
      recordToolActivityFor(entry);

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
    final prov = activeProvider;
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
        'model=${activeModelId.isEmpty ? 'none' : activeModelId} '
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

  // --- Composer Attachments ---

  List<ComposerAttachment> get attachments =>
      _med.attachmentsFor(_ts.activeThread?.id);
  List<EngineNode> get allThreadNodes => _ts.visibleBranchNodes;

  void addAttachment(ComposerAttachment item, {String? threadId}) {
    final tid = threadId ?? _ts.activeThread?.id;
    _med.addAttachmentFor(tid, item, maxAttachments: 12, maxImages: 4);
    PastedFileStaging.markAttachedFor(_folio, item.path);
    _folio.notify(StoreMask.media);
  }

  void removeAttachment(String id, {String? threadId}) {
    final tid = threadId ?? _ts.activeThread?.id;
    _med.removeAttachmentFor(tid, id);
    _folio.notify(StoreMask.media);
  }

  void reconcileStagedAttachments() {
    PastedFileStaging.reconcileOwner(
      _folio,
      () => _med.attachmentsByThread.values
          .expand((list) => list)
          .map((item) => item.path)
          .where((path) => path.isNotEmpty),
      wipeRequested: _cat.library.wipePending,
      dataDir: _ses.bootDataDir,
    );
  }

  void attachInlineFileComment(String p, String range) {
    final r = range.trim(), ref = r.isEmpty ? '@$p' : '@$p:$r';
    addAttachment(
      ComposerAttachment(
        id: 'ref_${DateTime.now().millisecondsSinceEpoch}',
        name: ref,
        mimeType: 'text/plain',
        path: p,
        inlineReference: ref,
      ),
    );
  }

  Future<void> pickComposerAttachment({
    required String title,
    required String filterLabel,
  }) async {
    final tid = _ts.activeThread?.id;
    final p = await BistreDesktopHost.pickLocalFile(
      title: title,
      filterLabel: filterLabel,
      filterSpec: kComposerAttachmentFilterSpec,
    );
    if (!_ses.disposed && p != null && p.trim().isNotEmpty) {
      attachLocalFile(p, threadId: tid);
    }
  }

  Future<String?> takeComposerPaste({
    required String textFileName,
    required String imageFileName,
  }) {
    final targetThreadId = _ts.activeThread?.id;
    return _folio.guardNullable<String>(() async {
      final copied = await _folio.runNonFatal(
        'clipboard_attachments',
        BistreDesktopHost.clipboardAttachments,
        null,
      );
      if (_ses.disposed) return null;
      if (copied != null && copied.files.isNotEmpty) {
        for (final f in copied.files) {
          attachLocalFile(f, threadId: targetThreadId);
        }
        return null;
      }
      final png = copied?.png;
      if (png != null) {
        await _stageAndAttachPasted('$imageFileName.png', png, targetThreadId);
        return null;
      }
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      if (_ses.disposed) return null;
      if (text.length <= kPasteAsFileChars) return text;
      await _stageAndAttachPasted(
        '$textFileName.txt',
        utf8.encode(text),
        targetThreadId,
      );
      return null;
    }, targetThreadId);
  }

  Future<bool> attachInsertedImage({
    required String mimeType,
    required Uint8List? bytes,
    required String imageFileName,
  }) async {
    final tid = _ts.activeThread?.id;
    final ext = validateInsertedImagePayload(
      _folio,
      mimeType: mimeType,
      bytes: bytes,
    );
    if (ext == null) return false;
    try {
      return await _stageAndAttachPasted('$imageFileName.$ext', bytes!, tid);
    } catch (e) {
      _folio.fail(e, threadId: tid);
      _folio.showToast(L10nKey.toastImageAttachFailed, tone: ToastTone.error);
      return false;
    }
  }

  Future<bool> _stageAndAttachPasted(
    String name,
    List<int> bytes,
    String? tid,
  ) async {
    final s = PastedFileStaging.forOwner(_folio, dataDir: _ses.bootDataDir);
    final w = await s.stageBytes(
      bytes,
      fileName: name,
      markPendingAttach: true,
    );
    if (_ses.disposed) {
      unawaited(s.unlink(w));
      return false;
    }
    attachLocalFile(w, threadId: tid, displayName: name);
    return true;
  }

  void attachLocalFile(String path, {String? threadId, String? displayName}) {
    final clean = path.trim();
    if (clean.isEmpty) return;
    final tid = threadId ?? _ts.activeThread?.id;
    final dn = displayName?.trim() ?? '';
    final name = dn.isNotEmpty ? dn : clean.split(RegExp(r'[/\\]')).last;
    final m = inferAttachmentFileMeta(name);
    final id =
        'att_${DateTime.now().millisecondsSinceEpoch}_${++_med.attachmentSeq}';
    addAttachment(
      ComposerAttachment(
        id: id,
        name: name,
        mimeType: m.mimeType,
        path: clean,
        isImage: m.isImage,
      ),
      threadId: tid,
    );
    unawaited(_populateAttachmentSize(id, clean, threadId: tid));
  }

  Future<void> _populateAttachmentSize(
    String id,
    String path, {
    String? threadId,
  }) => _folio.nonFatalVoid('attachment_size', () async {
    final size = await File(path).length();
    if (_ses.disposed) return;
    if (_med.updateAttachmentSizeFor(threadId, id, size)) {
      _folio.notify(StoreMask.media);
    }
  });

  // --- OS Dictation, Live TTS & Live Voice ---

  static const String _kDictateStatusPrefix = '__bistre_status:';
  static const int _kFallbackPcmMinBytes = 16000 * 2 ~/ 4;

  ValueNotifier<int> get liveVoiceTranscriptNotifier =>
      _med.liveVoiceTranscriptNotifier;
  String? get speakingNodeId => _med.speakingNodeId;
  bool get dictatingActive => _med.dictatingActive;
  bool get dictationPaused => _ses.chatState.dictationPaused;
  bool get liveVoiceHandsFree => _ses.chatState.liveVoiceHandsFree;
  bool get liveVoiceActive => _med.liveVoiceSessionId != null;
  bool get liveVoiceConnecting => _med.liveVoiceConnecting;
  String? get liveVoiceSessionId => _med.liveVoiceSessionId;
  String get liveVoiceState => _med.liveVoiceState;
  String? get liveVoiceError => _med.liveVoiceError;
  String get liveVoiceTranscript => _med.liveVoiceTranscript;
  bool get liveVoiceTranscriptIsUser => _med.liveVoiceTranscriptIsUser;

  void _notifyVoiceControls() {
    if (_ses.disposed) return;
    _folio.voiceControlsState.value++;
    _syncAndroidVoiceService();
  }

  void _setSpeakingNodeId(String? nodeId) {
    _med.speakingNodeId = nodeId;
    if (!_ses.disposed) _syncAndroidVoiceService();
  }

  void _setLiveVoiceTranscript(String text, {required bool isUser}) {
    if (_ses.disposed) return;
    _med
      ..liveVoiceTranscript = text
      ..liveVoiceTranscriptIsUser = isUser;
    liveVoiceTranscriptNotifier.value++;
  }

  Future<String?> _captureAndTranscribeFallback(int seq) async {
    if (!BistreDesktopHost.canCaptureMic) return null;
    final done = Completer<bool>();
    _ses.chatState.dictationFallbackCompleter = done;
    final rawPcm = await captureDictationMicPcm(
      done: done,
      isActive: () => _ses.chatState.dictationSeq == seq,
      onCleared: () {
        if (_ses.chatState.dictationFallbackCompleter == done) {
          _ses.chatState.dictationFallbackCompleter = null;
        }
      },
    );
    if (rawPcm == null) {
      _folio.showToast(
        L10nKey.voiceDictateMicUnavailable,
        tone: ToastTone.error,
      );
      return null;
    }
    if (rawPcm.isEmpty || _ses.disposed) return null;
    if (rawPcm.length < _kFallbackPcmMinBytes) {
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
      return null;
    }
    try {
      final text = (await _gw.transcribeDictationAudio(
        CalmChime.allocateMonoPcm16Wav(rawPcm.length, sampleRateHz: 16000)
          ..setRange(44, 44 + rawPcm.length, rawPcm),
      )).trim();
      if (text.isNotEmpty) return text;
      _folio.showToast(L10nKey.voiceDictateNoSpeech);
    } catch (e) {
      _folio.noteNonFatal('dictate_audio_fallback', e);
      _folio.showToast(
        L10nKey.byKey[FolioControllerBase.extractDiagKey(e)] ??
            L10nKey.voiceDictateMicUnavailable,
        tone: ToastTone.error,
      );
    }
    return null;
  }

  Future<String?> _readRawDictation() =>
      !BistreDesktopHost.canDictate && BistreDesktopHost.canCaptureMic
      ? Future<String?>.value('${_kDictateStatusPrefix}mic_unavailable')
      : BistreDesktopHost.dictateVoiceOnce();

  Future<String?> dictateVoiceOnce() async {
    if (_med.dictatingActive) {
      await stopDictation();
      return null;
    }
    if (liveVoiceActive) await stopLiveVoice();
    final seq = ++_ses.chatState.dictationSeq;
    _ses.chatState.dictationPaused = false;
    _med.dictatingActive = true;
    _folio.showToast(L10nKey.voicePillListeningToast);
    _notifyVoiceControls();
    try {
      final raw = await _readRawDictation();
      if (_ses.chatState.dictationSeq != seq) return null;
      final text = (raw ?? '').trim();
      if (text.startsWith(_kDictateStatusPrefix)) {
        switch (text.substring(_kDictateStatusPrefix.length)) {
          case 'mic_unavailable':
            if (!_med.dictatingActive) return null;
            if (BistreDesktopHost.canCaptureMic) {
              return await _captureAndTranscribeFallback(seq);
            }
            _folio.showToast(
              L10nKey.voiceDictateMicUnavailable,
              tone: ToastTone.error,
            );
          case 'cancelled':
            if (!_ses.chatState.dictationPaused) {
              _folio.showToast(L10nKey.voiceDictateCancelled);
            }
          default:
            _folio.showToast(L10nKey.voiceDictateNoSpeech);
        }
        return null;
      }
      if (text.isEmpty) {
        if (!_ses.chatState.dictationPaused) {
          _folio.showToast(L10nKey.voiceDictateNoSpeech);
        }
        return null;
      }
      return text;
    } finally {
      if (_ses.chatState.dictationSeq == seq) {
        _med.dictatingActive = false;
        _notifyVoiceControls();
      }
    }
  }

  Future<void> _endDictation({required bool pause}) async {
    if (pause) _ses.chatState.dictationSeq++;
    final pending = _ses.chatState.dictationFallbackCompleter;
    _ses.chatState
      ..dictationFallbackCompleter = null
      ..dictationPaused = pause;
    _med.dictatingActive = false;
    _notifyVoiceControls();
    if (pending != null && !pending.isCompleted) {
      pending.complete(!pause);
      if (!pause) return;
    }
    await BistreDesktopHost.stopVoiceDictation();
  }

  Future<void> pauseDictation() => _endDictation(pause: true);

  Future<void> resumeDictation() async {
    _ses.chatState.dictationPaused = false;
    _notifyVoiceControls();
    await continueDictationIntoComposer();
  }

  Future<void> stopDictation() => _endDictation(pause: false);

  Future<void> continueDictationIntoComposer() async {
    final targetThreadId = _ts.activeThread?.id;
    final targetEpoch = _ts.draftEpoch;
    final heard = await dictateVoiceOnce();
    if (heard == null ||
        heard.isEmpty ||
        _ses.disposed ||
        _ts.activeThread?.id != targetThreadId ||
        _ts.draftEpoch != targetEpoch) {
      return;
    }
    _folio.threadController.insertDraftText(heard);
  }

  Future<void> escalateDictationToLiveVoice() async {
    await stopDictation();
    await toggleLiveVoiceSession();
  }

  Future<void> _speakWithSystemVoice(
    String nodeId,
    String plain,
    int epoch,
  ) async {
    if (_ttsEpoch != epoch || _ses.disposed) return;
    final spoke = await BistreDesktopHost.speakTextAloud(plain);
    if (!spoke && _ttsEpoch == epoch && _med.speakingNodeId == nodeId) {
      _folio.showToast(L10nKey.toastReadAloudUnavailable);
    }
  }

  Future<void> speakAssistantMessage(String nodeId, String text) async {
    if (_med.speakingNodeId == nodeId) return stopSpeaking();
    await stopSpeaking();
    final plain = markdownToPlainText(text).trim();
    if (plain.isEmpty) return;
    final epoch = ++_ttsEpoch;
    _setSpeakingNodeId(nodeId);
    try {
      if (_folio.catalogController.readAloudModel case final speech?) {
        final wav = await _gw.synthesizeSpeech(
          providerId: speech.provider.id,
          modelId: speech.modelId,
          text: plain,
        );
        if (_ttsEpoch != epoch || _ses.disposed) return;
        if (wav.isNotEmpty &&
            await BistreDesktopHost.playWavBytes(
              wav,
              waitForCompletion: true,
            )) {
          return;
        }
      }
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } catch (e) {
      _folio.noteNonFatal('speak_assistant_message', e);
      await _speakWithSystemVoice(nodeId, plain, epoch);
    } finally {
      if (_ttsEpoch == epoch && _med.speakingNodeId == nodeId) {
        _setSpeakingNodeId(null);
      }
    }
  }

  Future<void> stopSpeaking() async {
    _ttsEpoch++;
    _setSpeakingNodeId(null);
    await BistreDesktopHost.stopAudioPlayback();
  }

  Future<void> toggleLiveVoiceSession() async {
    if (_med.liveVoiceConnecting) return;
    if (_med.liveVoiceSessionId != null) return stopLiveVoice();
    if (_med.dictatingActive || _ses.chatState.dictationPaused) {
      await stopDictation();
    }
    final provider = activeProvider;
    final model = activeModelId.trim();
    if (provider == null || model.isEmpty) {
      _ses.lastDiagnosticKey = 'diag.provider.not_configured';
      _folio.notify(StoreMask.sessionComposer);
      return;
    }
    final realtime =
        provider.dialect == 'openai' || provider.dialect == 'google_gemini';
    _ses.chatState.liveVoiceHandsFree = !realtime;
    _med.liveVoiceError = null;
    _setLiveVoiceTranscript('', isUser: false);
    if (!realtime) {
      _med.liveVoiceSessionId = 'hands_free';
      return runHandsFreeVoiceTurn();
    }
    _med
      ..liveVoiceConnecting = true
      ..liveVoiceState = 'connecting';
    _notifyVoiceControls();
    try {
      final sid = await _gw.startLiveVoiceSession(
        providerId: provider.id,
        modelId: model,
        voice: '',
        systemPrompt:
            _ts.activeThread?.systemPromptOverride ??
            _folio.activeAssistant?.systemPrompt ??
            '',
      );
      if (_ses.disposed) {
        unawaited(_gw.stopLiveVoiceSession(sid));
        return;
      }
      _med.liveVoiceSessionId = sid;
      BistreDesktopHost.attachMicPcmListener((pcm) {
        if (_med.liveVoiceSessionId case final id?) {
          unawaited(_gw.sendLiveVoicePcmChunk(sessionId: id, pcmBase64: pcm));
        }
      });
      final micStarted = await BistreDesktopHost.startMicCapture();
      if (_ses.disposed || _med.liveVoiceSessionId != sid) {
        BistreDesktopHost.detachMicPcmListener();
        if (micStarted) await BistreDesktopHost.stopMicCapture();
        return;
      }
      if (!micStarted) {
        await stopLiveVoice();
        _med
          ..liveVoiceState = 'error'
          ..liveVoiceError = 'diag.voice.mic_unavailable';
      }
    } catch (e) {
      _med
        ..liveVoiceSessionId = null
        ..liveVoiceState = 'error'
        ..liveVoiceError = FolioControllerBase.extractDiagKey(e);
    } finally {
      _med.liveVoiceConnecting = false;
      _notifyVoiceControls();
    }
  }

  Future<void> runHandsFreeVoiceTurn() async {
    if (_med.liveVoiceSessionId != 'hands_free') return;
    _med.liveVoiceState = 'listening';
    _notifyVoiceControls();
    var heard = (await _readRawDictation() ?? '').trim();
    if (_med.liveVoiceSessionId != 'hands_free') return;
    if (heard == '${_kDictateStatusPrefix}mic_unavailable' &&
        BistreDesktopHost.canCaptureMic) {
      final seq = ++_ses.chatState.dictationSeq;
      heard = (await _captureAndTranscribeFallback(seq) ?? '').trim();
      if (_med.liveVoiceSessionId != 'hands_free' || heard.isEmpty) return;
    } else if (heard.isEmpty || heard.startsWith(_kDictateStatusPrefix)) {
      final micErr = heard.endsWith('mic_unavailable');
      _folio.showToast(
        micErr
            ? L10nKey.voiceDictateMicUnavailable
            : L10nKey.voiceDictateNoSpeech,
        tone: micErr ? ToastTone.error : ToastTone.info,
      );
      return;
    }
    _setLiveVoiceTranscript(heard, isUser: true);
    await _folio.submitPassage(heard);
  }

  Future<void> stopLiveVoice() async {
    final sid = _med.liveVoiceSessionId;
    final wasHandsFree = _ses.chatState.liveVoiceHandsFree;
    final pendingFallback = _ses.chatState.dictationFallbackCompleter;
    _ses.chatState
      ..liveVoiceHandsFree = false
      ..dictationFallbackCompleter = null;
    _med
      ..liveVoiceSessionId = null
      ..liveVoiceState = 'idle'
      ..liveVoiceError = null;
    _setLiveVoiceTranscript('', isUser: false);
    if (pendingFallback != null && !pendingFallback.isCompleted) {
      pendingFallback.complete(false);
    }
    if (wasHandsFree) await BistreDesktopHost.stopVoiceDictation();
    BistreDesktopHost.detachMicPcmListener();
    await BistreDesktopHost.stopMicCapture();
    await BistreDesktopHost.stopAudioPlayback();
    if (sid != null && sid != 'hands_free') {
      await _folio.nonFatalVoid(
        'stop_live_voice',
        () => _gw.stopLiveVoiceSession(sid),
      );
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceStateEvent(LiveVoiceStateEvent event) {
    if ((_med.liveVoiceSessionId == null && !_med.liveVoiceConnecting) ||
        (_med.liveVoiceSessionId != null &&
            event.sessionId != _med.liveVoiceSessionId)) {
      return;
    }
    _med.liveVoiceState = event.state;
    if (event.state == 'interrupted') {
      unawaited(BistreDesktopHost.stopAudioPlayback());
      _med.liveVoiceState = 'listening';
    } else if (event.state == 'error' || event.state == 'closed') {
      if (event.state == 'error') {
        _med.liveVoiceError = FolioControllerBase.extractDiagKey(
          event.detail ?? '',
        );
      }
      _med.liveVoiceSessionId = null;
      BistreDesktopHost.detachMicPcmListener();
      unawaited(BistreDesktopHost.stopMicCapture());
    }
    _notifyVoiceControls();
  }

  void handleLiveVoiceTranscriptEvent(LiveVoiceTranscriptEvent event) {
    if (event.sessionId != _med.liveVoiceSessionId) return;
    final isUser = event.role == 'user';
    final reset =
        event.isFinal ||
        isUser != _med.liveVoiceTranscriptIsUser ||
        _med.liveVoiceTranscript.length > 600;
    _setLiveVoiceTranscript(
      reset ? event.text : '${_med.liveVoiceTranscript}${event.text}',
      isUser: isUser,
    );
  }

  void handleLiveVoiceAudioEvent(LiveVoiceAudioEvent event) {
    if (event.sessionId != _med.liveVoiceSessionId) return;
    try {
      final wav = base64Decode(event.wavBase64);
      if (wav.isNotEmpty) unawaited(BistreDesktopHost.playWavBytes(wav));
    } on FormatException catch (e) {
      _folio.noteNonFatal('live_voice_audio_decode', e);
    }
  }
}

/// Forwarding facade on [FolioController] delegating to [SessionController].
extension SessionControllerFacade on FolioController {
  BootState get bootState => sessionController.bootState;
  Future<void> retryBootstrap({
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
  }) => sessionController.retryBootstrap(
    deferPostBoot: deferPostBoot,
    restoreMainWindowBounds: restoreMainWindowBounds,
  );
  Future<void> reconnectEventStream() =>
      sessionController.reconnectEventStream();
  void exitSafeMode() => sessionController.exitSafeMode();
  Future<void> bootstrap(
    String dataDir, {
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
    Future<void>? l10nReady,
    VoidCallback? onReadyPainted,
  }) => sessionController.bootstrap(
    dataDir,
    deferPostBoot: deferPostBoot,
    restoreMainWindowBounds: restoreMainWindowBounds,
    l10nReady: l10nReady,
    onReadyPainted: onReadyPainted,
  );
  AndroidPendingPickerResult? get lastRecoveredPickerResult =>
      sessionController.lastRecoveredPickerResult;
  void enqueueHostHandoff(HostHandoff handoff) =>
      sessionController.enqueueHostHandoff(handoff);
  void handleSharedText(String text, {String? handoffId}) =>
      sessionController.handleSharedText(text, handoffId: handoffId);
  void handlePendingPickerResult(AndroidPendingPickerResult result) =>
      sessionController.handlePendingPickerResult(result);
  void handleWorkspaceSyncResult(List<AndroidWorkspaceSyncReport> reports) =>
      sessionController.handleWorkspaceSyncResult(reports);
  AndroidTermuxStatus get androidTermuxStatus =>
      sessionController.androidTermuxStatus;
  AndroidAccessibilityStatus get androidAccessibilityStatus =>
      sessionController.androidAccessibilityStatus;
  Future<void> requestAndroidBatteryUnrestricted() =>
      sessionController.requestAndroidBatteryUnrestricted();
  Future<void> setAndroidKeepReadyInBackground(bool enabled) =>
      sessionController.setAndroidKeepReadyInBackground(enabled);
  Future<void> requestAndroidNotificationPermission() =>
      sessionController.requestAndroidNotificationPermission();
  Future<AndroidTermuxPermissionResult> requestAndroidTermuxPermission() =>
      sessionController.requestAndroidTermuxPermission();
  String get activeProviderModelDisplay =>
      sessionController.activeProviderModelDisplay;
  bool isExcluded(String nodeId) => sessionController.isExcluded(nodeId);
  EngineThreadGoal? get threadGoal => sessionController.threadGoal;
  String? get retryReasonDetail => sessionController.retryReasonDetail;
  int? get backoffAttempt => sessionController.backoffAttempt;
  bool isGeneratingTitle(String threadId) =>
      sessionController.isGeneratingTitle(threadId);
  List<ToolActivityEntry> get toolActivities =>
      sessionController.toolActivities;
  Future<void> resolveIndeterminateRun(
    String runId, {
    required bool confirmCompleted,
  }) => sessionController.resolveIndeterminateRun(
    runId,
    confirmCompleted: confirmCompleted,
  );
  ThreadRunState threadRunState(String threadId) =>
      sessionController.threadRunState(threadId);
  EngineAgentRun? get interruptedRun => sessionController.interruptedRun;
  void dismissInterruptedRun() => sessionController.dismissInterruptedRun();
  Future<void> retryInterruptedRun() => sessionController.retryInterruptedRun();
  Future<void> ensureAgentRunsLoaded() =>
      sessionController.ensureAgentRunsLoaded();
  bool activeThreadHasSubagentActivity() =>
      sessionController.activeThreadHasSubagentActivity();
  Future<void> onAppResumed() => sessionController.onAppResumed();
  Future<void> respondToolApproval(
    String callId,
    String decision, {
    String? threadId,
    String? runId,
    bool scoped = false,
    String? feedback,
    bool saveAllowlist = false,
  }) => sessionController.respondToolApproval(
    callId,
    decision,
    threadId: threadId,
    runId: runId,
    scoped: scoped,
    feedback: feedback,
    saveAllowlist: saveAllowlist,
  );
  Future<void> removeSteeringMessage(String steeringId) =>
      sessionController.removeSteeringMessage(steeringId);
  Future<void> promoteQueuedSteering(EngineSteeringMessage item) =>
      sessionController.promoteQueuedSteering(item);
  Future<EngineSteeringMessage?> pullSteeringMessageToComposer({
    String? steeringId,
  }) => sessionController.pullSteeringMessageToComposer(steeringId: steeringId);
  Future<void> killBackgroundTask(String taskId) =>
      sessionController.killBackgroundTask(taskId);
  Future<EngineBackgroundTask?> getBackgroundTaskOutput(String taskId) =>
      sessionController.getBackgroundTaskOutput(taskId);
  Future<String> buildDebugLogReport() =>
      sessionController.buildDebugLogReport();
  Future<void> copyDebugLog() => sessionController.copyDebugLog();
  Future<void> clearDebugLog() => sessionController.clearDebugLog();
  List<EngineNode> get allThreadNodes => sessionController.allThreadNodes;
  void addAttachment(ComposerAttachment item, {String? threadId}) =>
      sessionController.addAttachment(item, threadId: threadId);
  void removeAttachment(String id, {String? threadId}) =>
      sessionController.removeAttachment(id, threadId: threadId);
  void attachInlineFileComment(String p, String range) =>
      sessionController.attachInlineFileComment(p, range);
  Future<void> pickComposerAttachment({
    required String title,
    required String filterLabel,
  }) => sessionController.pickComposerAttachment(
    title: title,
    filterLabel: filterLabel,
  );
  Future<String?> takeComposerPaste({
    required String textFileName,
    required String imageFileName,
  }) => sessionController.takeComposerPaste(
    textFileName: textFileName,
    imageFileName: imageFileName,
  );
  Future<bool> attachInsertedImage({
    required String mimeType,
    required Uint8List? bytes,
    required String imageFileName,
  }) => sessionController.attachInsertedImage(
    mimeType: mimeType,
    bytes: bytes,
    imageFileName: imageFileName,
  );
  ValueNotifier<int> get liveVoiceTranscriptNotifier =>
      sessionController.liveVoiceTranscriptNotifier;
  String? get speakingNodeId => sessionController.speakingNodeId;
  bool get dictatingActive => sessionController.dictatingActive;
  bool get liveVoiceActive => sessionController.liveVoiceActive;
  bool get liveVoiceConnecting => sessionController.liveVoiceConnecting;
  String? get liveVoiceSessionId => sessionController.liveVoiceSessionId;
  String get liveVoiceState => sessionController.liveVoiceState;
  String? get liveVoiceError => sessionController.liveVoiceError;
  String get liveVoiceTranscript => sessionController.liveVoiceTranscript;
  bool get liveVoiceTranscriptIsUser =>
      sessionController.liveVoiceTranscriptIsUser;
  Future<String?> dictateVoiceOnce() => sessionController.dictateVoiceOnce();
  Future<void> pauseDictation() => sessionController.pauseDictation();
  Future<void> resumeDictation() => sessionController.resumeDictation();
  Future<void> stopDictation() => sessionController.stopDictation();
  Future<void> continueDictationIntoComposer() =>
      sessionController.continueDictationIntoComposer();
  Future<void> escalateDictationToLiveVoice() =>
      sessionController.escalateDictationToLiveVoice();
  Future<void> speakAssistantMessage(String nodeId, String text) =>
      sessionController.speakAssistantMessage(nodeId, text);
  Future<void> stopSpeaking() => sessionController.stopSpeaking();
  Future<void> toggleLiveVoiceSession() =>
      sessionController.toggleLiveVoiceSession();
  Future<void> runHandsFreeVoiceTurn() =>
      sessionController.runHandsFreeVoiceTurn();
  Future<void> stopLiveVoice() => sessionController.stopLiveVoice();
}
