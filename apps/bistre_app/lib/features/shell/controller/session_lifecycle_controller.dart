import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/api.dart' show reclaimIdleMemoryIfAvailable;
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/engraved_icon.dart'
    show clearEngravedVectorPictureCache;
import '../../../design/theme/lazy_font_gate.dart' show CodeHighlightGate;
import '../../../platform/crash_recorder.dart';
import '../../../platform/host_bridge.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/feed/plain_preview.dart' show clearPlainPreviewCache;
import '../../chat/markdown/code_syntax_highlighter.dart'
    show clearSyntaxHighlightCaches;
import '../../chat/markdown/markdown_folio_view.dart';
import '../../chat/timeline/tool_timeline_view.dart'
    show clearTimelineMemoCaches;
import 'folio_controller.dart';
import 'folio_controller_base.dart';

/// Evicts transient Dart-side and raster caches on idle, background, or OS memory pressure.
void evictTransientCachesForIdle({
  bool clearImageCache = false,
  bool clearLiveImages = false,
}) {
  MarkdownFolioView.evictForIdle();
  clearSyntaxHighlightCaches();
  clearTimelineMemoCaches();
  clearPlainPreviewCache();
  if (clearImageCache) {
    PaintingBinding.instance.imageCache.clear();
    if (clearLiveImages) {
      clearEngravedVectorPictureCache();
      PaintingBinding.instance.imageCache.clearLiveImages();
    }
  }
}

/// Manages boot, event-stream reconnect, safe mode, post-boot metadata
/// hydration, app resume, and engine shutdown.
class SessionLifecycleController {
  SessionLifecycleController(this._folio);

  final FolioController _folio;

  @visibleForTesting
  Future<void> Function()? reclaimIdleMemoryOverride;

  Future<void> _reclaimIdleMemory() =>
      (reclaimIdleMemoryOverride ?? reclaimIdleMemoryIfAvailable)();

  BistreEngineGateway get _gw => _folio.gateway;
  SessionStore get _ses => _folio.session;
  ThreadStore get _ts => _folio.threadStore;
  CatalogStore get _cat => _folio.catalog;
  UiPrefsStore get _prefs => _folio.prefs;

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

  Future<void> _probeLowMemoryHost() async {
    final low = await detectLowMemoryHost();
    if (!low || _ses.disposed) return;
    _folio.setLowMemoryMode(true);
    IdleMemoryManager.instance.setLowMemoryHost(true);
    configureImageCacheCap(lowMemory: true);
    if (!IdleMemoryManager.instance.isGpuIdleTrimmed) {
      unawaited(configureGpuResourceCacheCap(lowMemory: true));
    }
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
    if (deferPostBoot) CodeHighlightGate.deferForBoot();
    try {
      final sw = Stopwatch()..start();
      final snap = await _gw.initAndLoadBootSnapshot(dataDir);
      _ses.health = snap.health;
      _ses.engineInitMs = sw.elapsedMilliseconds;
      _ses.bootSnapshotMs = 0;
      _folio.engineEventController.subscribeEvents();
      if (_ses.disposed) return;
      await _applyBootSnapshot(
        dataDir,
        snap,
        sw: sw,
        deferPostBoot: deferPostBoot,
        restoreMainWindowBounds: restoreMainWindowBounds,
        l10nReady: l10nReady,
        onReadyPainted: onReadyPainted,
      );
    } catch (e, stack) {
      debugPrint('[bistre] bootstrap failed: $e\n$stack');
      if (dataDir.isNotEmpty && dataDir != 'memory') {
        CrashRecorder.recordSync(dataDir, e, stack);
        CrashRecorder.recordStartupCrashSync(dataDir);
      }
      _ses.postBootDeferred = false;
      CodeHighlightGate.releaseAfterBoot();
      _ses.setDiagnosticFor(
        null,
        FolioControllerBase.extractDiagKey(e),
        detail: FolioControllerBase.extractDiagDetail(e),
      );
      _ses.bootState = BootState.failed;
      _folio.notify(StoreMask.sessionComposer);
    }
  }

  Future<void> _applyBootSnapshot(
    String dataDir,
    EngineBootSnapshot snap, {
    required Stopwatch sw,
    required bool deferPostBoot,
    required bool restoreMainWindowBounds,
    Future<void>? l10nReady,
    VoidCallback? onReadyPainted,
  }) async {
    _ses.health = snap.health;
    _ses.bootEventCursor = snap.eventCursor;
    _prefs.uiPrefs = snap.uiPrefs;
    if (snap.uiSidebarTab case final tab?) {
      _prefs.sidebarTab = SidebarTab.fromStorage(tab);
    }
    _cat.defaultModels = snap.defaultModels;
    _prefs.settings = snap.settings;
    _prefs.disabledThinkingLevels = _prefs.settings.disabledThinkingLevels
        .toSet();
    _prefs.sidebarOpen = _prefs.settings.sidebarOpen;
    _folio.sidebarOpenNotifier.value = _prefs.sidebarOpen;
    if (l10nReady != null) await l10nReady;
    await _folio.onLocaleSynced?.call(_prefs.settings.locale);
    _folio.onClockFormatSynced?.call(_prefs.settings.clockFormat);
    _cat.providers = snap.providers;
    _cat.assistants = snap.assistants;
    _ts.threads = snap.threads;
    _ts.totalThreadCount = snap.health.threadCount > snap.threads.length
        ? snap.health.threadCount
        : snap.threads.length;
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
      _ts.totalThreadCount += 1;
    }
    _ses.postBootDeferred = deferPostBoot;
    _ses.contextUsageDeferred = deferPostBoot;
    sw.reset();
    final firstThread = _ts.threads.first;
    await _folio.threadActivationController.activateThread(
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
      final bootDir = _ses.bootDataDir;
      if (bootDir != null && bootDir.isNotEmpty && bootDir != 'memory') {
        final pendingCrash = CrashRecorder.readAndClearPending(bootDir);
        if (pendingCrash != null) {
          _folio.attachPendingCrashReport(pendingCrash);
          _folio.notify(StoreMask.session);
        }
      }
      _folio.hostHandoffController.drainHostHandoffs(
        includeWorkspaceFolders: false,
      );
      _folio.syncContextUsage();
      if (defer && _folio.isStillOn(threadId, generation)) {
        final pending = _folio.threadActivationController
            .takePendingViewedRev();
        unawaited(
          _folio.agentRunController.markThreadViewed(
            threadId,
            historyRev: pending?.threadId == threadId ? pending!.rev : null,
          ),
        );
        _folio.agentRunController.maybeEnsureSubagentRunsLoaded();
      }
      unawaited(_probeLowMemoryHost());
      if (restoreMainWindowBounds && (Platform.isWindows || Platform.isLinux)) {
        final bounds = DesktopWindowBounds.tryParseJson(
          _prefs.settings.windowBoundsJson,
        );
        if (bounds != null) {
          final desktop = BistreHostBridge.desktop;
          if (desktop != null) unawaited(desktop.restoreWindowBounds(bounds));
        }
      }
      unawaited(_hydratePostBootMetadata(deferSecondary: defer));
    }

    if (!defer) {
      CodeHighlightGate.releaseAfterBoot();
      onReadyPainted?.call();
      run();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ses.disposed) {
        onReadyPainted?.call();
        CodeHighlightGate.releaseAfterBoot();
        Timer(Duration.zero, run);
      } else {
        CodeHighlightGate.releaseAfterBoot();
      }
    });
  }

  Future<void> _runPostSettleIdleCompaction() async {
    if (_inactive) return;
    final isAndroid = IdleMemoryManager.instance.isAndroid;
    await IdleMemoryManager.instance.runIdleCompaction(
      isActive: () => !_inactive,
      clearDartCaches: () {
        _ts.clearTransientCaches();
        evictTransientCachesForIdle();
      },
      reclaimEngineMemory: () =>
          _folio.nonFatalVoid('post_boot_idle_reclaim', _reclaimIdleMemory),
      awaitAndroidMaintenance: true,
      notifyMemoryPressure: isAndroid,
      trimGpuCache: isAndroid,
    );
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
        if (_ses.health case final h?) {
          _ses.health = EngineHealth(
            coreVersion: h.coreVersion,
            schemaVersion: stats.schemaVersion,
            walModeActive: stats.walModeActive,
            threadCount: stats.threadCount,
            nodeCount: stats.nodeCount,
            activeRuns: stats.activeRuns,
            statusKey: h.statusKey,
            vaultState: h.vaultState,
            vaultDetail: h.vaultDetail,
          );
        }
        _ts.totalThreadCount = stats.threadCount > _ts.threads.length
            ? stats.threadCount
            : _ts.threads.length;
        await Future.wait([
          if (!_ses.workspaceConfigHydrated)
            _folio.threadWorkspaceController.loadAgentWorkspaceConfig(),
          _folio.settingsController.refreshSettingsProjection(notify: false),
          _folio.assistantCatalogController.loadAllAssistantTools(),
          _folio.otaStorageController.loadPendingUpdate(),
          _folio.settingsController.loadExtendedKvPrefs(),
          if (!_ses.safeMode) _prefs.hydrateCustomFonts(),
        ]);
        if (_ses.disposed) return;
        if (!_ses.workspaceConfigHydrated) {
          _ses.workspaceConfigHydrated = true;
          _folio.hostHandoffController.drainHostHandoffs(
            includeWorkspaceFolders: true,
          );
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
        if (!_ses.disposed) {
          evictIdleCaches();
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
      final activeChanged = _folio.agentRunController.applyRunsSnapshot(
        active,
        threadRun,
        snapshotSeq: snapshotSeq,
      );
      final changed = _ses.agentRuns.isNotEmpty;
      _ses.fullAgentRunsLoaded = false;
      if (activeChanged) _folio.notify(StoreMask.run);
      _folio.agentRunController.maybeEnsureSubagentRunsLoaded();
      final hydrateWorkspaceNow =
          !deferSecondary || _ses.pendingHostHandoffs.isNotEmpty;
      final activeGen = _folio.threadEpoch;
      await Future.wait([
        _folio.agentRunController.restoreUnreadDone(),
        _folio.toolApprovalController.restorePendingApprovals(),
        if (activeTid != null)
          _folio.threadBranchController.refreshTodos(generation: activeGen),
        if (activeTid != null)
          _folio.nonFatalVoid(
            'post_boot_steering',
            () => _folio.sessionOpsController.reloadSteering(activeTid),
          ),
        if (hydrateWorkspaceNow)
          _folio.threadWorkspaceController.loadAgentWorkspaceConfig(),
      ]);
      if (_ses.disposed) return;
      if (hydrateWorkspaceNow) {
        _ses.workspaceConfigHydrated = true;
        _folio.hostHandoffController.drainHostHandoffs(
          includeWorkspaceFolders: true,
        );
      }
      await _finishPostBootHydration(
        deferSecondary: deferSecondary,
        changed: changed,
        activeChanged: activeChanged,
      );
    } catch (e) {
      debugPrint('Bistre: post-boot metadata hydration skipped: $e');
    }
  }

  Future<void> _finishPostBootHydration({
    required bool deferSecondary,
    required bool changed,
    required bool activeChanged,
  }) async {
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
            _folio.otaStorageController.checkForUpdates(background: true),
          );
        }
      });
    }
    if (BistrePowerGuardHost.isAndroid) {
      _ses.chatState.androidKeepReadyInBackground =
          _prefs.settings.androidKeepReady;
      await _folio.hostHandoffController.refreshAndroidHostStates();
      if (_ses.chatState.androidKeepReadyInBackground ||
          _folio.hasAnyActiveRun) {
        await _folio.hostHandoffController.syncAndroidService();
      }
      BistrePowerGuardHost.attachPowerEventListener(
        (k) => unawaited(_gw.notifyPowerEvent(k)),
      );
    }
    if (!_ses.disposed && (changed || activeChanged)) {
      _folio.notify(
        StoreMask.catalog |
            (activeChanged ? StoreMask.run : (changed ? StoreMask.session : 0)),
      );
    }
    if (!_inactive) {
      unawaited(_runPostSettleIdleCompaction());
    }
  }

  /// Evicts transient controller and rendering caches and requests idle allocator trim.
  void evictIdleCaches({
    bool clearImageCache = false,
    bool clearLiveImages = false,
    bool notifyMemoryPressure = false,
    bool trimGpuCache = false,
    bool trimHost = true,
  }) {
    if (IdleMemoryManager.instance.isDispatchingMemoryPressure) return;
    unawaited(
      IdleMemoryManager.instance.runIdleCompaction(
        isActive: () => !_inactive,
        clearDartCaches: () {
          _ts.clearTransientCaches();
          evictTransientCachesForIdle(
            clearImageCache: clearImageCache,
            clearLiveImages: clearLiveImages,
          );
        },
        reclaimEngineMemory: () =>
            _folio.nonFatalVoid('post_boot_idle_reclaim', _reclaimIdleMemory),
        notifyMemoryPressure: notifyMemoryPressure,
        trimGpuCache: trimGpuCache,
        trimHost: trimHost,
      ),
    );
  }

  Future<void> onAppResumed() async {
    IdleMemoryManager.instance.notifyUserInteraction();
    if (_ses.bootState != BootState.ready) return;
    final isAndroid = BistrePowerGuardHost.isAndroid;
    await Future.wait<void>(<Future<void>>[
      _folio.nonFatalVoid(
        'app_resumed',
        () => _gw.notifyPowerEvent('app_resumed'),
      ),
      _folio.refreshAgentRuns(),
      _folio.toolApprovalController.restorePendingApprovals(),
      if (isAndroid) _folio.hostHandoffController.refreshAndroidHostStates(),
    ]);
    if (!_ses.disposed && isAndroid) {
      await _folio.hostHandoffController.syncAndroidService();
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
      await _folio.composerDraftController.flushPendingDraft();
      await _ts.transitions.awaitAllDraftSaves();
      await _folio.settingsController.persistCurrentWindowBounds();
      await _prefs.settingsSaveChain;
    });
    await _folio.nonFatalVoid('engine_shutdown', _gw.shutdown);
  }();
}
