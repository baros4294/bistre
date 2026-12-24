import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/android_host_contract.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/power_guard_host.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'session_store.dart';
import 'thread_store.dart';

/// First load, engine-event subscription, and font hydration of [FolioController].
mixin FolioBootMixin on FolioControllerBase {
  /// Whether the first load finished; the shell shows a plain page until [BootState.ready]
  /// so defaults never flash, and a retry screen on [BootState.failed].
  BootState get bootState => session.bootState;

  /// Retries a failed first load (the boot screen's "Try again").
  Future<void> retryBootstrap({
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
  }) async {
    final dir = session.bootDataDir;
    if (dir == null) return;
    session.bootState = BootState.loading;
    notify(StoreMask.session);
    await bootstrap(
      dir,
      deferPostBoot: deferPostBoot,
      restoreMainWindowBounds: restoreMainWindowBounds,
    );
  }

  /// Subscribes to engine events first, so nothing that happens during startup is missed, and
  /// re-subscribes (bounded) if the stream errors or closes.
  void _subscribeEvents() {
    session.eventReconnectTimer?.cancel();
    unawaited(session.eventSub?.cancel());
    session.eventSub = gateway.subscribeEvents().listen(
      (event) {
        final wasDisconnected = session.eventStreamDisconnected;
        session.eventResubscribesLeft = SessionStore.kMaxEventResubscribes;
        if (wasDisconnected &&
            event is! DiagnosticRaisedEvent &&
            event is! EventStreamRestoredEvent) {
          session.markEventStreamRestored();
          unawaited(reconcileAfterReconnect());
        }
        handleEngineEvent(event);
      },
      onError: _onEventStreamLost,
      onDone: () => _onEventStreamLost(null),
      cancelOnError: true,
    );
  }

  bool get _inactive => session.disposed || session.engineShutDown;

  Future<void> reconnectEventStream() async {
    if (_inactive) return;
    try {
      await gateway.reconnectEventStream();
    } catch (e) {
      if (_inactive) return;
      session.markEventStreamDisconnected(
        'diag.daemon.disconnected',
        detail: FolioControllerBase.extractDiagDetail(e),
      );
      notifyListeners();
      return;
    }
    if (_inactive) return;
    session.markEventStreamRestored();
    _subscribeEvents();
    notifyListeners();
    await reconcileAfterReconnect();
  }

  void _onEventStreamLost(Object? error) {
    // A stream closed by our own shutdown is not a lost connection: never resubscribe.
    if (_inactive || (session.eventReconnectTimer?.isActive ?? false)) return;
    unawaited(session.eventSub?.cancel());
    session.eventSub = null;
    if (session.eventResubscribesLeft <= 0) {
      session.markEventStreamDisconnected(
        error == null
            ? 'diag.daemon.disconnected'
            : FolioControllerBase.extractDiagKey(error),
        detail: error == null
            ? 'event_stream_closed'
            : FolioControllerBase.extractDiagDetail(error),
      );
      notify(StoreMask.sessionComposer);
      return;
    }
    final attempt =
        SessionStore.kMaxEventResubscribes - session.eventResubscribesLeft;
    session.eventResubscribesLeft--;
    session.eventReconnectTimer = Timer(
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
    if (!low || session.disposed) return;
    setLowMemoryMode(true);
    PaintingBinding.instance.imageCache
      ..maximumSize = 16
      ..maximumSizeBytes = 4 << 20;
    unawaited(configureGpuResourceCacheCap(lowMemory: true));
  }

  /// Exits crash-loop safe mode and clears persisted startup crash timestamps.
  void exitSafeMode() {
    final dir = session.bootDataDir;
    if (dir != null) CrashRecorder.clearStartupCrashes(dir);
    if (!session.safeMode) return;
    session.safeMode = false;
    unawaited(prefs.hydrateCustomFonts());
    notify(StoreMask.session | StoreMask.prefsAppearance);
  }

  Future<void> bootstrap(
    String dataDir, {
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
  }) async {
    session.bootDataDir = dataDir;
    session.workspaceConfigHydrated = false;
    session.safeMode = CrashRecorder.isSafeModeActive(dataDir);
    try {
      final sw = Stopwatch()..start();
      session.health = await gateway.init(dataDir);
      session.engineInitMs = sw.elapsedMilliseconds;
      _subscribeEvents();
      sw.reset();
      final snap = await SessionStore.loadBootPayload(
        gateway: gateway,
        initialHealth: session.health!,
        nodeWindowLimit: ThreadStore.kInitialNodesPageSize,
        onSnapshotFallback: (e) => noteNonFatal('boot_snapshot_fallback', e),
      );
      session.bootSnapshotMs = sw.elapsedMilliseconds;
      if (session.disposed) return;
      session.health = snap.health;
      session.bootEventCursor = snap.eventCursor;
      prefs.applyUiPrefsJson(
        snap.uiPrefsJson,
        (e) => noteNonFatal('ui_prefs_at_launch', e),
      );
      catalog.applyDefaultModelsJson(
        snap.defaultModelsJson,
        (e) => noteNonFatal('default_models_at_launch', e),
      );
      prefs.settings = snap.settings;
      prefs.sidebarOpen = prefs.settings.sidebarOpen;
      sidebarOpenNotifier.value = prefs.sidebarOpen;
      await onLocaleSynced?.call(prefs.settings.locale);
      catalog.providers = snap.providers;
      catalog.assistants = snap.assistants;
      threadStore.threads = withoutPendingDeletes(snap.threads);
      final freshAtLaunch =
          prefs.uiPrefs.newChatOnLaunch &&
          threadStore.threads.firstOrNull?.activeHeadNodeId != null;
      if (threadStore.threads.isEmpty || freshAtLaunch) {
        final created = await gateway.createThread(
          threadStore.defaultThreadTitle,
          'act',
          topic: 'general',
          assistantId:
              catalog.assistants.firstOrNull?.id ?? 'default_assistant',
        );
        threadStore.threads = <EngineThread>[created, ...threadStore.threads];
      }
      session.postBootDeferred = deferPostBoot;
      session.contextUsageDeferred = deferPostBoot;
      sw.reset();
      final firstThread = threadStore.threads.first;
      await activateThread(
        firstThread,
        deferExtras: deferPostBoot,
        snapshot: snap.activeThreadId == firstThread.id ? snap : null,
      );
      session.threadActivateMs = sw.elapsedMilliseconds;
      session.lastDiagnosticKey = null;
      session.lastDiagnosticReason = null;
      session.bootState = BootState.ready;
      if (!session.safeMode) CrashRecorder.clearStartupCrashes(dataDir);
      notify(
        StoreMask.threadSwitch | StoreMask.provider | StoreMask.prefsAppearance,
      );
      _schedulePostFirstPaint(
        firstThread.id,
        threadStore.threadGeneration,
        deferPostBoot,
        restoreMainWindowBounds: restoreMainWindowBounds,
      );
    } catch (e, stack) {
      debugPrint('[bistre] bootstrap failed: $e\n$stack');
      if (dataDir.isNotEmpty && dataDir != 'memory') {
        CrashRecorder.recordSync(dataDir, e, stack);
        CrashRecorder.recordStartupCrashSync(dataDir);
      }
      session.postBootDeferred = false;
      session.setDiagnosticFor(
        null,
        FolioControllerBase.extractDiagKey(e),
        detail: FolioControllerBase.extractDiagDetail(e),
      );
      session.bootState = BootState.failed;
      notify(StoreMask.sessionComposer);
    }
  }

  void _schedulePostFirstPaint(
    String threadId,
    int generation,
    bool defer, {
    bool restoreMainWindowBounds = true,
  }) {
    void run() {
      if (session.disposed) return;
      session.postBootDeferred = false;
      _drainHostHandoffs(includeWorkspaceFolders: false);
      syncContextUsage();
      if (defer) flushDeferredThreadExtras(threadId, generation);
      unawaited(_probeLowMemoryHost());
      if (restoreMainWindowBounds && (Platform.isWindows || Platform.isLinux)) {
        final bounds = DesktopWindowBounds.tryParseJson(
          prefs.settings.windowBoundsJson,
        );
        if (bounds != null)
          unawaited(BistreDesktopHost.restoreWindowBounds(bounds));
      }
      unawaited(_hydratePostBootMetadata());
    }

    if (!defer) {
      run();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!session.disposed) Timer(Duration.zero, run);
    });
  }

  /// Hydrates minimal post-boot metadata (wallet totals, storage stats, active runs, power
  /// status, KV prefs, custom fonts) after first paint. Full historical `agent_runs`, cached
  /// model catalogs, and library contents load lazily when their panels open.
  Future<void> _hydratePostBootMetadata() async {
    try {
      final activeTid = threadStore.activeThread?.id;
      final (spend, stats, active, threadRun, power, bg) = await (
        gateway.getWalletDailySpendMicros(),
        gateway.getStorageStats(),
        gateway.listAgentRuns(onlyActive: true, limit: 8),
        activeTid == null
            ? Future<List<EngineAgentRun>>.value(const <EngineAgentRun>[])
            : gateway.listAgentRuns(threadId: activeTid, limit: 1),
        gateway.powerGuardStatus(),
        gateway.listBackgroundTasks(threadId: activeTid),
      ).wait;
      if (session.disposed) return;
      final runs = SessionStore.mergeActiveAndRecentRuns(active, threadRun);
      final changed =
          spend != catalog.walletDailySpendMicros ||
          runs.isNotEmpty ||
          bg.isNotEmpty;
      catalog.walletDailySpendMicros = spend;
      catalog.storageStats = stats;
      session.agentRuns = runs;
      session.fullAgentRunsLoaded = false;
      session.powerStatus = power;
      session.chatState.backgroundTasks = bg;
      maybeEnsureSubagentRunsLoaded();
      // Run independent post-boot KV/workspace/font hydrations concurrently instead of
      // paying serial FFI roundtrips after first paint; defer cached models & library.
      await Future.wait([
        restoreUnreadDone(),
        loadAgentWorkspaceConfig(),
        loadExtendedKvPrefs(),
        loadAllAssistantTools(),
        if (!session.safeMode) prefs.hydrateCustomFonts(),
      ]);
      if (session.disposed) return;
      session.workspaceConfigHydrated = true;
      _drainHostHandoffs(includeWorkspaceFolders: true);
      unawaited(loadPendingUpdate());
      unawaited(restorePendingApprovals());
      if (prefs.settings.otaAutoCheck && !session.safeMode)
        unawaited(checkForUpdates(background: true));
      if (BistrePowerGuardHost.isAndroid) {
        session.chatState.androidKeepReadyInBackground =
            prefs.settings.androidKeepReady;
        await refreshAndroidHostStates();
        if (session.chatState.androidKeepReadyInBackground)
          await syncAndroidService();
        BistrePowerGuardHost.attachPowerEventListener(
          (k) => unawaited(gateway.notifyPowerEvent(k)),
        );
      }
      if (!session.disposed && changed) {
        notify(
          StoreMask.catalog |
              (runs.isNotEmpty || bg.isNotEmpty ? StoreMask.session : 0),
        );
      }
    } catch (e) {
      debugPrint('Bistre: post-boot metadata hydration skipped: $e');
    }
  }

  /// Flushes pending work (deleted chats, window bounds, quiet settings) and shuts the engine
  /// down, which checkpoints the WAL and lets cancelled runs record their final state.
  /// Called once on app exit; later calls do nothing.
  @override
  Future<void> shutdownEngine() => session.engineShutdownFuture ??= () async {
    if (session.engineShutDown) return;
    session.engineShutDown = true;
    session.eventReconnectTimer?.cancel();
    prefs.settingsSaveTimer?.cancel();
    await nonFatalVoid('shutdown_flush', () async {
      await flushPendingDraft();
      await flushPendingDeletes();
      await persistCurrentWindowBounds();
      final unsaved = prefs.pendingQuietSettings;
      prefs.pendingQuietSettings = null;
      await prefs.settingsSaveChain;
      if (unsaved != null) await gateway.saveSettings(unsaved);
    });
    await nonFatalVoid('engine_shutdown', gateway.shutdown);
  }();

  AndroidPendingPickerResult? get lastRecoveredPickerResult =>
      session.lastRecoveredPickerResult;

  String _nextLocalHandoffId() => 'local_${++session.localHostHandoffSeq}';

  /// Enqueues a typed native-to-Flutter [HostHandoff], deduplicating by [HostHandoff.id]
  /// and draining immediately when boot and workspace prerequisites are satisfied.
  void enqueueHostHandoff(HostHandoff handoff) {
    if (session.disposed) return;
    final id = handoff.id.trim();
    if (id.isNotEmpty) {
      if (!session.seenHostHandoffIds.add(id)) return;
      if (session.seenHostHandoffIds.length > 64) {
        session.seenHostHandoffIds.remove(session.seenHostHandoffIds.first);
      }
    }
    final q = session.pendingHostHandoffs;
    while (q.length >= AndroidHostContract.maxPendingHandoffs) {
      q.removeAt(0);
    }
    q.add(handoff);
    if (session.bootState == BootState.ready) {
      _drainHostHandoffs(
        includeWorkspaceFolders: session.workspaceConfigHydrated,
      );
    }
  }

  void _drainHostHandoffs({required bool includeWorkspaceFolders}) {
    if (session.disposed ||
        session.bootState != BootState.ready ||
        session.pendingHostHandoffs.isEmpty) {
      return;
    }
    bool deferFolder(HostHandoff h) =>
        !includeWorkspaceFolders &&
        h.kind == HostHandoffKind.pickerResult &&
        h.pickerKind == AndroidHostContract.pickerKindFolder;
    final toApply = [
      for (final h in session.pendingHostHandoffs)
        if (!deferFolder(h)) h,
    ];
    session.pendingHostHandoffs.retainWhere(deferFolder);
    final sharedTexts = <String>[];
    for (final h in toApply) {
      if (session.disposed) return;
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
    if (sharedTexts.isNotEmpty && !session.disposed) {
      insertDraftText(sharedTexts.join('\n\n'));
    }
  }

  void _applyPickerHandoff(AndroidPendingPickerResult result) {
    session.lastRecoveredPickerResult = result;
    switch (result.kind) {
      case AndroidHostContract.pickerKindFile:
        attachLocalFile(result.path);
      case AndroidHostContract.pickerKindFolder:
        unawaited(setWorkspaceRootPath(result.path));
      default:
        notify(StoreMask.session);
    }
  }

  Future<void> _applyOpenThreadHandoff(String threadId) async {
    if (session.disposed || session.bootState != BootState.ready) return;
    closeSettings();
    if (threadId.isNotEmpty) {
      await nonFatalVoid('open_thread_handoff', () async {
        final threads = await gateway.listThreads();
        if (session.disposed) return;
        threadStore.threads = withoutPendingDeletes(threads);
        final target = threadStore.threads
            .where((t) => t.id == threadId)
            .firstOrNull;
        if (target != null) await activateThread(target);
      });
    }
    if (!session.disposed) session.onFocusComposerRequested?.call();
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

  void handleOpenThreadFromQuickAsk(String threadId, {String? handoffId}) =>
      enqueueHostHandoff(
        HostHandoff.openThread(
          threadId,
          id: handoffId ?? _nextLocalHandoffId(),
        ),
      );

  void handleWorkspaceSyncResult(List<AndroidWorkspaceSyncReport> reports) {
    final issues = reports.where((r) => r.hasIssue).toList(growable: false);
    if (session.disposed || issues.isEmpty) return;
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
    session.setDiagnosticFor(
      null,
      conflict ? 'diag.sync.conflict' : 'diag.sync.failed',
      detail: detail,
    );
    notify(StoreMask.sessionComposer);
  }

  Future<void> _upsertMem(
    String scope,
    String scopeId,
    String key,
    String content, {
    String? id,
    bool pinned = false,
    L10nKey? toast,
  }) => guardVoid(() async {
    await gateway.upsertMemoryEntry(
      id: id,
      scope: scope,
      scopeId: scopeId,
      key: key,
      content: content,
      pinned: pinned,
    );
    catalog.memoryEntries = catalog.pendingDeletes.filterMemory(
      await gateway.listMemoryEntries(),
    );
    if (toast != null) showToast(toast);
    invalidateContextUsage();
    notify(StoreMask.catalog);
  });

  Future<void> addMemoryEntry({
    required String content,
    String scope = 'global',
    String scopeId = 'default',
  }) async {
    final c = content.trim();
    if (c.isEmpty) return;
    await _upsertMem(
      scope,
      scopeId,
      'note_${DateTime.now().millisecondsSinceEpoch}',
      c,
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> updateMemoryEntry(EngineMemoryEntry e, String content) async {
    final c = content.trim();
    if (c.isEmpty || c == e.content) return;
    await _upsertMem(
      e.scope,
      e.scopeId,
      e.key,
      c,
      id: e.id,
      pinned: e.pinned,
      toast: L10nKey.toastSettingsSaved,
    );
  }

  Future<void> toggleMemoryPinned(EngineMemoryEntry e) => _upsertMem(
    e.scope,
    e.scopeId,
    e.key,
    e.content,
    id: e.id,
    pinned: !e.pinned,
  );

  Future<void> deleteMemoryEntry(String id) async =>
      catalog.pendingDeletes.deleteMemoryEntry(this, id);
}

/// Refreshes the Android foreground service when microphone or media-playback
/// requirements change.
void syncAndroidVoiceService(FolioControllerBase ctrl) {
  final m = ctrl.media;
  final live = m.liveVoiceSessionId != null || m.liveVoiceConnecting;
  final flags =
      ((m.dictatingActive || live) ? 1 : 0) |
      ((m.speakingNodeId != null || live) ? 2 : 0);
  if (flags == ctrl.session.lastAndroidVoiceFlags) return;
  ctrl.session.lastAndroidVoiceFlags = flags;
  if (BistrePowerGuardHost.isAndroid) unawaited(ctrl.syncAndroidService());
}
