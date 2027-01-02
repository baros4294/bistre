part of 'session_lifecycle_controller.dart';

mixin _SessionPostBootHydration on _SessionLifecycleBase {
  Future<void> _probeLowMemoryHost() async {
    final low = await detectLowMemoryHost();
    if (_ses.disposed) return;
    if (low) {
      _folio.diagnosticsController.setLowMemoryMode(true);
      IdleMemoryManager.instance.setLowMemoryHost(true);
      configureImageCacheCap(lowMemory: true);
    }
    if (!IdleMemoryManager.instance.isGpuIdleTrimmed) {
      unawaited(configureGpuResourceCacheCap(lowMemory: low));
    }
  }

  void _markWorkspaceHydrated() {
    if (_ses.workspaceConfigHydrated) return;
    _ses.workspaceConfigHydrated = true;
    if (_ses.pendingHostHandoffs.isNotEmpty) {
      _folio.hostHandoffController.drainHostHandoffs(
        includeWorkspaceFolders: true,
      );
    }
  }

  void evictIdleCaches({
    bool clearImageCache = false,
    bool clearLiveImages = false,
    bool awaitAndroidMaintenance = false,
    bool notifyMemoryPressure = false,
    bool trimGpuCache = false,
    bool trimHost = true,
  }) {
    if (_inactive || IdleMemoryManager.instance.isDispatchingMemoryPressure) {
      return;
    }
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
        awaitAndroidMaintenance: awaitAndroidMaintenance,
        notifyMemoryPressure: notifyMemoryPressure,
        trimGpuCache: trimGpuCache,
        trimHost: trimHost,
      ),
    );
  }

  Future<void> loadSecondaryBootMetadata() {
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
        _syncThreadCount(stats.threadCount);
        await Future.wait([
          if (!_ses.workspaceConfigHydrated)
            _folio.threadWorkspaceController.loadAgentWorkspaceConfig(),
          if (_folio.settingsController.settingsProjection.sections.isEmpty)
            _folio.settingsController.refreshSettingsProjection(notify: false),
          _folio.assistantCatalogController.loadAllAssistantTools(),
          _folio.otaStorageController.loadPendingUpdate(),
          _folio.settingsController.loadExtendedKvPrefs(),
          if (!_ses.safeMode) _prefs.hydrateCustomFonts(),
        ]);
        if (_ses.disposed) return;
        _markWorkspaceHydrated();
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
        if (!_inactive && !_folio.hasAnyActiveRun) {
          evictIdleCaches(notifyMemoryPressure: true);
        }
      } catch (e) {
        _folio.noteNonFatal('post_boot_secondary_metadata', e);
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
      final hydrateWorkspaceNow =
          !deferSecondary || _ses.pendingHostHandoffs.isNotEmpty;
      final activeGen = _folio.threadEpoch;
      await Future.wait([
        _folio.agentRunController.restoreUnreadDone(),
        _folio.toolApprovalController.restorePendingApprovals(),
        if (activeTid != null)
          _folio.threadBranchController.refreshTodos(generation: activeGen),
        if (activeTid != null &&
            _ts.treeOutline.isEmpty &&
            _ts.visibleBranchNodes.isNotEmpty)
          _folio.historyWindowController.refreshTreeOutline(),
        if (activeTid != null)
          _folio.nonFatalVoid(
            'post_boot_steering',
            () => _folio.sessionOpsController.reloadSteering(activeTid),
          ),
        if (hydrateWorkspaceNow)
          _folio.threadWorkspaceController.loadAgentWorkspaceConfig(),
      ]);
      if (_ses.disposed) return;
      if (hydrateWorkspaceNow) _markWorkspaceHydrated();
      await _finishPostBootHydration(
        deferSecondary: deferSecondary,
        changed: changed,
        activeChanged: activeChanged,
      );
    } catch (e) {
      _folio.noteNonFatal('post_boot_metadata', e);
    }
  }

  Future<void> _finishPostBootHydration({
    required bool deferSecondary,
    required bool changed,
    required bool activeChanged,
  }) async {
    if (!deferSecondary) {
      await loadSecondaryBootMetadata();
    } else if (!_ses.secondaryMetadataLoaded &&
        _ses.secondaryMetadataFuture == null) {
      _ses.secondaryMetadataTimer?.cancel();
      _ses.secondaryMetadataTimer = Timer(
        SessionStore.kDeferredSecondaryMetadataDelay,
        () {
          _ses.secondaryMetadataTimer = null;
          if (!_inactive) unawaited(loadSecondaryBootMetadata());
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
    if (!_ses.disposed && changed && !activeChanged) {
      _folio.notify(StoreMask.session);
    }
    await _awaitPostBootVisualSettle();
    if (!_inactive) {
      evictIdleCaches(
        awaitAndroidMaintenance: true,
        notifyMemoryPressure: true,
      );
      if (deferSecondary) _warmInteractiveSurfaces();
    }
  }

  static const List<BistreUiIcon> _kFirstClickIcons = <BistreUiIcon>[
    BistreUiIcon.sliders,
    BistreUiIcon.palette,
    BistreUiIcon.key,
    BistreUiIcon.think,
    BistreUiIcon.shield,
    BistreUiIcon.terminal,
    BistreUiIcon.server,
    BistreUiIcon.arrowBack,
    BistreUiIcon.search,
    BistreUiIcon.close,
    BistreUiIcon.check,
    BistreUiIcon.chevronDown,
    BistreUiIcon.chevronEnd,
    BistreUiIcon.pin,
    BistreUiIcon.branchTree,
    BistreUiIcon.keyboard,
  ];

  void _warmInteractiveSurfaces() {
    unawaited(FolioCarvedShaderRegistry.warmUp());
    EngravedIcon.schedulePrewarm(<String>[
      for (final icon in _kFirstClickIcons) icon.assetPath,
    ]);
  }

  /// Waits for deferred `.vec` icons, lazy monospace fonts, and any resulting
  /// scheduled frame to finish painting before initial idle compaction runs.
  Future<void> _awaitPostBootVisualSettle() async {
    for (var pass = 0; pass < 3 && !_inactive; pass++) {
      final waitingMono = LazyFontGate.mono.isLoading;
      if (waitingMono) await LazyFontGate.mono.waitIfLoading();
      await EngravedIcon.waitForPendingLoads();
      if (_inactive) return;
      final binding = SchedulerBinding.instance;
      if (!binding.hasScheduledFrame && !waitingMono) break;
      if (binding.hasScheduledFrame) await binding.endOfFrame;
    }
  }

  void cancelPostStreamIdleCompaction() {
    _ses.postStreamCompactionTimer?.cancel();
    _ses.postStreamCompactionTimer = null;
  }

  /// Debounces genuine cache, GPU, Dart GC, and Rust SQLite/buffer reclaim after a
  /// streaming run settles so idle memory returns toward baseline without touching active frames.
  void schedulePostStreamIdleCompaction() {
    cancelPostStreamIdleCompaction();
    if (_inactive || _folio.hasAnyActiveRun) return;
    _ses.postStreamCompactionTimer = Timer(
      SessionStore.kPostStreamIdleCompactionDelay,
      () {
        _ses.postStreamCompactionTimer = null;
        if (_inactive || _folio.hasAnyActiveRun) return;
        evictIdleCaches(
          clearImageCache: true,
          notifyMemoryPressure: true,
          trimHost: false,
        );
      },
    );
  }
}
