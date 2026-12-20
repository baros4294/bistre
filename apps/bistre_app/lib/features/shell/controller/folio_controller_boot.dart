import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../platform/crash_recorder.dart';
import '../../../platform/desktop_host.dart';
import '../../../platform/font_manager.dart';
import '../../../platform/host_memory.dart';
import '../../../platform/power_guard_host.dart';
import 'folio_controller_base.dart';
import 'folio_controller_models.dart';
import 'session_store.dart';
import 'ui_display_prefs.dart';

/// First load, engine-event subscription, and font hydration of [FolioController].
mixin FolioBootMixin on FolioControllerBase {
  /// Whether the first load finished; the shell shows a plain page until [BootState.ready]
  /// so defaults never flash, and a retry screen on [BootState.failed].
  BootState get bootState => session.bootState;

  /// Retries a failed first load (the boot screen's "Try again").
  Future<void> retryBootstrap() async {
    final dir = session.bootDataDir;
    if (dir == null) return;
    session.bootState = BootState.loading;
    notifyListeners();
    await bootstrap(dir);
  }

  /// Subscribes to engine events first, so nothing that happens during startup is missed, and
  /// re-subscribes (bounded) if the stream errors or closes.
  void _subscribeEvents() {
    unawaited(session.eventSub?.cancel());
    session.eventSub = gateway.subscribeEvents().listen(
      (event) {
        session.eventResubscribesLeft = SessionStore.kMaxEventResubscribes;
        handleEngineEvent(event);
      },
      onError: _onEventStreamLost,
      onDone: () => _onEventStreamLost(null),
    );
  }

  void _onEventStreamLost(Object? error) {
    // A stream closed by our own shutdown is not a lost connection: never resubscribe.
    if (session.disposed || session.engineShutDown) return;
    if (session.eventResubscribesLeft <= 0) {
      session.lastDiagnosticKey = error == null
          ? 'diag.runtime.not_initialized'
          : FolioControllerBase.extractDiagKey(error);
      notifyListeners();
      return;
    }
    final attempt =
        SessionStore.kMaxEventResubscribes - session.eventResubscribesLeft;
    session.eventResubscribesLeft--;
    unawaited(
      Future<void>.delayed(Duration(milliseconds: 250 << attempt), () {
        if (session.disposed || session.engineShutDown) return;
        _subscribeEvents();
        unawaited(reconcileAfterReconnect());
      }),
    );
  }

  Future<void> bootstrap(String dataDir) async {
    session.bootDataDir = dataDir;
    try {
      session.health = await gateway.init(dataDir);
      _subscribeEvents();
      // Fire-and-forget: platform probes must never block startup.
      unawaited(
        detectLowMemoryHost().then((low) {
          if (low && !session.disposed) {
            setLowMemoryMode(true);
            PaintingBinding.instance.imageCache
              ..maximumSize = 24
              ..maximumSizeBytes = 6 << 20;
            unawaited(configureGpuResourceCacheCap(lowMemory: true));
          }
        }),
      );
      // Parallel WAL reads cut 300-chat startup latency ~4-5x vs sequential FFI roundtrips.
      final (
        loadedSettings,
        loadedProviders,
        loadedAssistants,
        loadedThreads,
        rawUiPrefs,
        rawDefaultModels,
      ) = await (
        gateway.loadSettings(),
        gateway.listProviders(),
        gateway.listAssistants(),
        gateway.listThreads(),
        gateway.getKvMeta(kUiPrefsKvKey),
        gateway.getKvMeta('settings.default_models'),
      ).wait;
      // Read before the first chat opens: it decides which chat and default model show on Frame 1.
      try {
        final uiPrefs = rawUiPrefs == null ? null : jsonDecode(rawUiPrefs);
        if (uiPrefs is Map<String, Object?>) {
          prefs.uiPrefs = UiDisplayPrefs.fromJson(uiPrefs);
        }
      } on FormatException catch (e) {
        noteNonFatal('ui_prefs_at_launch', e);
      }
      try {
        final dm = rawDefaultModels == null
            ? null
            : jsonDecode(rawDefaultModels);
        if (dm is Map<String, Object?>) {
          catalog.defaultModels = DefaultModelsConfig.fromJson(dm);
        }
      } on FormatException catch (e) {
        noteNonFatal('default_models_at_launch', e);
      }
      if (session.disposed) return;
      prefs.settings = loadedSettings;
      prefs.sidebarOpen = prefs.settings.sidebarOpen;
      sidebarOpenNotifier.value = prefs.sidebarOpen;
      await onLocaleSynced?.call(prefs.settings.locale);
      catalog.providers = loadedProviders;
      catalog.assistants = loadedAssistants;
      threadStore.threads = withoutPendingDeletes(loadedThreads);

      if (Platform.isWindows || Platform.isLinux) {
        final savedBounds = DesktopWindowBounds.tryParseJson(
          prefs.settings.windowBoundsJson,
        );
        if (savedBounds != null) {
          unawaited(BistreDesktopHost.restoreWindowBounds(savedBounds));
        }
      }

      // An empty last chat is reused rather than adding another empty one.
      final freshAtLaunch =
          prefs.uiPrefs.newChatOnLaunch &&
          threadStore.threads.firstOrNull?.activeHeadNodeId != null;
      if (threadStore.threads.isEmpty || freshAtLaunch) {
        final created = await gateway.createThread(
          threadStore.defaultThreadTitle,
          'act',
          topic: 'general',
          assistantId: catalog.assistants.isEmpty
              ? 'default_assistant'
              : catalog.assistants.first.id,
        );
        threadStore.threads = <EngineThread>[created, ...threadStore.threads];
      }
      await activateThread(threadStore.threads.first);

      // Clear any transient pre-boot diagnostic before painting ready state.
      session.lastDiagnosticKey = null;
      session.lastDiagnosticReason = null;
      session.bootState = BootState.ready;
      notifyListeners();

      unawaited(_hydratePostBootMetadata());
    } catch (e, stack) {
      debugPrint('[bistre] bootstrap failed: $e\n$stack');
      if (dataDir.isNotEmpty && dataDir != 'memory') {
        CrashRecorder.recordSync(dataDir, e, stack);
      }
      session.lastDiagnosticKey = FolioControllerBase.extractDiagKey(e);
      session.bootState = BootState.failed;
      notifyListeners();
    }
  }

  /// Hydrates minimal post-boot metadata (wallet totals, storage stats, active runs, power
  /// status, KV prefs, custom fonts) after first paint. Full historical `agent_runs`, cached
  /// model catalogs, and library contents load lazily when their panels open.
  Future<void> _hydratePostBootMetadata() async {
    try {
      final activeTid = threadStore.activeThread?.id;
      final (
        dailySpend,
        stats,
        activeRuns,
        activeThreadRun,
        power,
        bgTasks,
      ) = await (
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
      final seenRunIds = <String>{};
      final runs = <EngineAgentRun>[
        for (final r in activeRuns)
          if (seenRunIds.add(r.id)) r,
        for (final r in activeThreadRun)
          if (seenRunIds.add(r.id)) r,
      ];
      final changed =
          dailySpend != catalog.walletDailySpendMicros ||
          runs.isNotEmpty ||
          bgTasks.isNotEmpty;
      catalog.walletDailySpendMicros = dailySpend;
      catalog.storageStats = stats;
      session.agentRuns = runs;
      session.fullAgentRunsLoaded = false;
      session.powerStatus = power;
      session.chatState.backgroundTasks = bgTasks;
      // Run independent post-boot KV/workspace/font hydrations concurrently instead of
      // paying serial FFI roundtrips after first paint; defer cached models & library.
      await Future.wait<void>(<Future<void>>[
        restoreUnreadDone(),
        loadAgentWorkspaceConfig(),
        loadExtendedKvPrefs(),
        loadAllAssistantTools(),
        _hydrateCustomFontsFromSettings(),
      ]);
      if (session.disposed) return;
      unawaited(loadPendingUpdate());
      unawaited(restorePendingApprovals());
      if (prefs.settings.otaAutoCheck && !session.disposed) {
        unawaited(checkForUpdates(background: true));
      }
      if (BistrePowerGuardHost.isAndroid) {
        session.chatState.androidKeepReadyInBackground =
            prefs.settings.androidKeepReady;
        await refreshAndroidHostStates();
        if (session.chatState.androidKeepReadyInBackground) {
          await syncAndroidService();
        }
        BistrePowerGuardHost.attachPowerEventListener((eventKind) {
          unawaited(gateway.notifyPowerEvent(eventKind));
        });
      }
      if (!session.disposed && changed) {
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Bistre: post-boot metadata hydration skipped: $e');
    }
  }

  Future<void> _hydrateCustomFontsFromSettings() async {
    if (prefs.settings.proseFontPath.isNotEmpty) {
      final loaded = await BistreFontManager.loadFontFromFile(
        prefs.settings.proseFontPath,
        preferredFamily: prefs.settings.proseFontFamily,
      );
      prefs.loadedProseFontFamily = loaded ?? BistreTypography.fontProse;
    } else if (prefs.settings.proseFontFamily.isNotEmpty) {
      prefs.loadedProseFontFamily = prefs.settings.proseFontFamily;
    } else {
      prefs.loadedProseFontFamily = BistreTypography.fontProse;
    }

    if (prefs.settings.monoFontPath.isNotEmpty) {
      final loaded = await BistreFontManager.loadFontFromFile(
        prefs.settings.monoFontPath,
        preferredFamily: prefs.settings.monoFontFamily,
      );
      prefs.loadedMonoFontFamily = loaded ?? BistreTypography.fontMono;
    } else if (prefs.settings.monoFontFamily.isNotEmpty) {
      prefs.loadedMonoFontFamily = prefs.settings.monoFontFamily;
    } else {
      prefs.loadedMonoFontFamily = BistreTypography.fontMono;
    }
  }

  /// Flushes pending work (deleted chats, window bounds, quiet settings) and shuts the engine
  /// down, which checkpoints the WAL and lets cancelled runs record their final state.
  /// Called once on app exit; later calls do nothing.
  Future<void> shutdownEngine() async {
    if (session.engineShutDown) return;
    session.engineShutDown = true;
    prefs.settingsSaveTimer?.cancel();
    final unsaved = prefs.pendingQuietSettings;
    prefs.pendingQuietSettings = null;
    try {
      await flushPendingDraft();
      await flushPendingDeletes();
      await persistCurrentWindowBounds();
      final pendingSave = prefs.settingsSaveChain;
      if (pendingSave != null) await pendingSave;
      if (unsaved != null) await gateway.saveSettings(unsaved);
    } catch (e) {
      noteNonFatal('shutdown_flush', e);
    }
    try {
      await gateway.shutdown();
    } catch (e) {
      noteNonFatal('engine_shutdown', e);
    }
  }
}
