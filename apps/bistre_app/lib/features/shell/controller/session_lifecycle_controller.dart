import 'dart:async';

import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/widgets.dart';

import '../../../bridge/api.dart' show reclaimIdleMemoryIfAvailable;
import '../../../bridge/bistre_engine.dart';
import '../../../design/layout/plain_preview.dart' show clearPlainPreviewCache;
import '../../../design/primitives/bistre_icons.dart' show BistreUiIcon;
import '../../../design/primitives/engraved_icon.dart'
    show EngravedIcon, clearEngravedVectorPictureCache;
import '../../../design/theme/bistre_atelier_materials.dart'
    show clearPaperGrainTileCache;
import '../../../design/theme/bistre_sculpt_painters.dart'
    show FolioCarvedShaderRegistry;
import '../../../design/theme/lazy_font_gate.dart'
    show CodeHighlightGate, LazyFontGate;
import '../../../platform/crash_recorder.dart';
import '../../../platform/host_bridge.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/power_guard_host.dart';
import '../../chat/markdown/code_syntax_highlighter.dart'
    show clearSyntaxHighlightCaches;
import '../../chat/markdown/markdown_folio_view.dart';
import '../../chat/timeline/tool_timeline_view.dart'
    show clearTimelineMemoCaches;
import 'folio_controller.dart';
import 'folio_controller_base.dart';

part 'session_post_boot_hydration.dart';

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
      clearPaperGrainTileCache();
      PaintingBinding.instance.imageCache.clearLiveImages();
    }
  }
}

abstract class _SessionLifecycleBase {
  _SessionLifecycleBase(this._folio);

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

  bool _abortedBoot() {
    if (!_inactive) return false;
    CodeHighlightGate.releaseAfterBoot();
    return true;
  }

  void _syncThreadCount(int reported) => _ts.totalThreadCount =
      reported > _ts.threads.length ? reported : _ts.threads.length;
}

/// Manages boot, event-stream reconnect, safe mode, post-boot metadata
/// hydration, app resume, and engine shutdown.
class SessionLifecycleController extends _SessionLifecycleBase
    with _SessionPostBootHydration {
  SessionLifecycleController(super.folio);

  Future<void> retryBootstrap({
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
  }) async {
    final dir = _ses.bootDataDir;
    if (_inactive || dir == null || _ses.bootState == BootState.loading) return;
    _ses.bootState = BootState.loading;
    _folio.notify(StoreMask.session);
    await bootstrap(
      dir,
      deferPostBoot: deferPostBoot,
      restoreMainWindowBounds: restoreMainWindowBounds,
    );
  }

  void exitSafeMode() {
    if (_ses.disposed) return;
    final dir = _ses.bootDataDir;
    if (dir != null) CrashRecorder.clearStartupCrashes(dir);
    if (!_ses.safeMode) return;
    _ses.safeMode = false;
    unawaited(_prefs.hydrateCustomFonts());
    _folio.notify(StoreMask.session | StoreMask.prefsAppearance);
  }

  /// Consumes an already-completed native prewarmed `BootSnapshot` synchronously
  /// before `runApp` so desktop renders the live chat directly on Frame 1 without
  /// a loading-frame vsync gap. Returns `false` immediately when prewarm is still
  /// in flight or when async thread creation / projection is required.
  bool tryBootstrapFromPrewarmedSync(
    String dataDir, {
    bool deferPostBoot = true,
    bool restoreMainWindowBounds = true,
    VoidCallback? onReadyPainted,
  }) {
    if (_inactive || _gw is! FrbBistreEngineGateway) return false;
    final sw = Stopwatch()..start();
    final snap = (_gw as FrbBistreEngineGateway).tryTakePrewarmedBootSnapshot(
      dataDir,
    );
    if (snap == null || snap.threads.isEmpty) return false;
    final freshAtLaunch =
        snap.uiPrefs.newChatOnLaunch &&
        snap.threads.first.activeHeadNodeId != null;
    if (freshAtLaunch) return false;
    final firstThread = snap.threads.first;
    final proj = snap.activeRenderProjection;
    if (proj == null || proj.threadId != firstThread.id) return false;
    _ses.bootDataDir = dataDir;
    _ses.workspaceConfigHydrated = false;
    _ses.engineInitMs = sw.elapsedMilliseconds;
    _ses.bootSnapshotMs = 0;
    if (deferPostBoot) CodeHighlightGate.deferForBoot();
    _applyBootSnapshotStores(snap);
    final localeSync = _folio.onLocaleSynced?.call(_prefs.settings.locale);
    if (localeSync is Future<void>) unawaited(localeSync);
    _folio.onClockFormatSynced?.call(_prefs.settings.clockFormat);
    _ses.postBootDeferred = deferPostBoot;
    _ses.contextUsageDeferred = deferPostBoot;
    sw.reset();
    final activated = _folio.threadActivationController
        .activateFromBootSnapshotSync(
          firstThread,
          snap,
          deferExtras: deferPostBoot,
        );
    if (!activated) {
      CodeHighlightGate.releaseAfterBoot();
      return false;
    }
    _completeBootReady(
      firstThread,
      sw: sw,
      deferPostBoot: deferPostBoot,
      restoreMainWindowBounds: restoreMainWindowBounds,
      onReadyPainted: onReadyPainted,
    );
    return true;
  }

  void _applyBootSnapshotStores(EngineBootSnapshot snap) {
    _ses
      ..health = snap.health
      ..bootEventCursor = snap.eventCursor;
    _prefs
      ..uiPrefs = snap.uiPrefs
      ..settings = snap.settings
      ..disabledThinkingLevels = snap.settings.disabledThinkingLevels.toSet()
      ..sidebarOpen = _folio.sidebarOpenNotifier.value =
          snap.settings.sidebarOpen;
    if (snap.uiSidebarTab case final tab?) {
      _prefs.sidebarTab = SidebarTab.fromStorage(tab);
    }
    _cat
      ..defaultModels = snap.defaultModels
      ..providers = snap.providers
      ..assistants = snap.assistants;
    _ts.threads = snap.threads;
    _syncThreadCount(snap.health.threadCount);
  }

  void _completeBootReady(
    EngineThread firstThread, {
    required Stopwatch sw,
    required bool deferPostBoot,
    required bool restoreMainWindowBounds,
    VoidCallback? onReadyPainted,
  }) {
    _ses.threadActivateMs = sw.elapsedMilliseconds;
    _ses.lastDiagnosticKey = null;
    _ses.lastDiagnosticReason = null;
    _ses.bootState = BootState.ready;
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

  Future<void> bootstrap(
    String dataDir, {
    bool deferPostBoot = false,
    bool restoreMainWindowBounds = true,
    Future<void>? l10nReady,
    VoidCallback? onReadyPainted,
  }) async {
    if (_inactive) return;
    _ses.bootDataDir = dataDir;
    _ses.workspaceConfigHydrated = false;
    if (deferPostBoot) CodeHighlightGate.deferForBoot();
    try {
      final sw = Stopwatch()..start();
      final snap = await _gw.openBootSnapshot(dataDir);
      if (_abortedBoot()) return;
      _ses.engineInitMs = sw.elapsedMilliseconds;
      _ses.bootSnapshotMs = 0;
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
      if (_ses.disposed) return;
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
    _applyBootSnapshotStores(snap);
    if (l10nReady != null) await l10nReady;
    await _folio.onLocaleSynced?.call(_prefs.settings.locale);
    if (_abortedBoot()) return;
    _folio.onClockFormatSynced?.call(_prefs.settings.clockFormat);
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
      if (_abortedBoot()) return;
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
    if (_abortedBoot()) return;
    _completeBootReady(
      firstThread,
      sw: sw,
      deferPostBoot: deferPostBoot,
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
      if (_inactive) return;
      _ses.postBootDeferred = false;
      _folio.engineEventController.subscribeEvents();
      final bootDir = _ses.bootDataDir;
      if (bootDir != null && bootDir.isNotEmpty && bootDir != 'memory') {
        final safe = CrashRecorder.isSafeModeActive(bootDir);
        if (_ses.safeMode != safe) {
          _ses.safeMode = safe;
          _folio.notify(StoreMask.session | StoreMask.prefsAppearance);
        }
        if (!safe) CrashRecorder.clearStartupCrashes(bootDir);
        if (CrashRecorder.takePendingCrashReport(bootDir) case final crash?) {
          _folio.attachPendingCrashReport(crash);
          _folio.notify(StoreMask.session);
        }
      }
      if (_ses.pendingHostHandoffs.isNotEmpty) {
        _folio.hostHandoffController.drainHostHandoffs(
          includeWorkspaceFolders: false,
        );
      }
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
      }
      unawaited(_probeLowMemoryHost());
      final desktop = BistreHostBridge.desktop;
      if (restoreMainWindowBounds && desktop != null) {
        final bounds = DesktopWindowBounds.tryParseJson(
          _prefs.settings.windowBoundsJson,
        );
        if (bounds != null) unawaited(desktop.restoreWindowBounds(bounds));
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
      if (_inactive) {
        CodeHighlightGate.releaseAfterBoot();
        return;
      }
      onReadyPainted?.call();
      Timer(Duration.zero, () {
        CodeHighlightGate.releaseAfterBoot();
        run();
      });
    });
  }

  Future<void> onAppResumed() async {
    IdleMemoryManager.instance.notifyUserInteraction();
    if (_inactive || _ses.bootState != BootState.ready) return;
    final isAndroid = BistrePowerGuardHost.isAndroid;
    await Future.wait<void>(<Future<void>>[
      _folio.nonFatalVoid(
        'app_resumed',
        () => _gw.notifyPowerEvent('app_resumed'),
      ),
      _folio.diagnosticsController.refreshAgentRuns(),
      _folio.toolApprovalController.restorePendingApprovals(),
      if (isAndroid) _folio.hostHandoffController.refreshAndroidHostStates(),
    ]);
    if (!_inactive && isAndroid) {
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
    cancelPostStreamIdleCompaction();
    await _folio.nonFatalVoid('shutdown_flush', () async {
      await _folio.composerDraftController.flushPendingDraft();
      await _ts.transitions.awaitAllDraftSaves();
      await _folio.settingsController.persistCurrentWindowBounds();
      await _prefs.settingsSaveChain;
    });
    await _folio.nonFatalVoid('engine_shutdown', _gw.shutdown);
  }();
}
