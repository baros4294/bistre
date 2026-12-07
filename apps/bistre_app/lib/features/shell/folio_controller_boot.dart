part of 'folio_controller.dart';

/// First load, engine-event subscription, and font hydration of [FolioController].
extension FolioBootActions on FolioController {
  /// Whether the first load finished; the shell shows a plain page until [BootState.ready]
  /// so defaults never flash, and a retry screen on [BootState.failed].
  BootState get bootState => _bootState;

  /// Retries a failed first load (the boot screen's "Try again").
  Future<void> retryBootstrap() async {
    final dir = _bootDataDir;
    if (dir == null) return;
    _bootState = BootState.loading;
    notifyListeners();
    await bootstrap(dir);
  }

  /// Subscribes to engine events first, so nothing that happens during startup is missed, and
  /// re-subscribes (bounded) if the stream errors or closes.
  void _subscribeEvents() {
    unawaited(_eventSub?.cancel());
    _eventSub = _gateway.subscribeEvents().listen(
      (event) {
        _eventResubscribesLeft = FolioController._kMaxEventResubscribes;
        _handleEngineEvent(event);
      },
      onError: _onEventStreamLost,
      onDone: () => _onEventStreamLost(null),
    );
  }

  void _onEventStreamLost(Object? error) {
    // A stream closed by our own shutdown is not a lost connection: never resubscribe.
    if (_disposed || _engineShutDown) return;
    if (_eventResubscribesLeft <= 0) {
      _lastDiagnosticKey = error == null
          ? 'diag.runtime.not_initialized'
          : FolioController.extractDiagnosticKey(error);
      notifyListeners();
      return;
    }
    final attempt =
        FolioController._kMaxEventResubscribes - _eventResubscribesLeft;
    _eventResubscribesLeft--;
    unawaited(
      Future<void>.delayed(Duration(milliseconds: 250 << attempt), () {
        if (!_disposed) _subscribeEvents();
      }),
    );
  }

  Future<void> bootstrap(String dataDir) async {
    _bootDataDir = dataDir;
    try {
      _health = await _gateway.init(dataDir);
      _subscribeEvents();
      // Fire-and-forget: platform probes must never block startup.
      unawaited(
        detectLowMemoryHost().then((low) {
          if (low && !_disposed) {
            setLowMemoryMode(true);
            PaintingBinding.instance.imageCache.maximumSizeBytes = 8 << 20;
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
        _gateway.loadSettings(),
        _gateway.listProviders(),
        _gateway.listAssistants(),
        _gateway.listThreads(),
        _gateway.getKvMeta(kUiPrefsKvKey),
        _gateway.getKvMeta('settings.default_models'),
      ).wait;
      // Read before the first chat opens: it decides which chat and default model show on Frame 1.
      try {
        final uiPrefs = rawUiPrefs == null ? null : jsonDecode(rawUiPrefs);
        if (uiPrefs is Map<String, Object?>) {
          _uiPrefs = UiDisplayPrefs.fromJson(uiPrefs);
        }
      } on FormatException catch (e) {
        _noteNonFatal('ui_prefs_at_launch', e);
      }
      try {
        final dm = rawDefaultModels == null
            ? null
            : jsonDecode(rawDefaultModels);
        if (dm is Map<String, Object?>) {
          _defaultModels = DefaultModelsConfig.fromJson(dm);
        }
      } on FormatException catch (e) {
        _noteNonFatal('default_models_at_launch', e);
      }
      _settings = loadedSettings;
      _sidebarOpen = _settings.sidebarOpen;
      sidebarOpenNotifier.value = _sidebarOpen;
      _onLocaleSynced?.call(_settings.locale);
      _providers = loadedProviders;
      _assistants = loadedAssistants;
      _threads = _withoutPendingDeletes(loadedThreads);

      if (Platform.isWindows || Platform.isLinux) {
        final savedBounds = DesktopWindowBounds.tryParseJson(
          _settings.windowBoundsJson,
        );
        if (savedBounds != null) {
          unawaited(BistreDesktopHost.restoreWindowBounds(savedBounds));
        }
      }

      // An empty last chat is reused rather than adding another empty one.
      final freshAtLaunch =
          _uiPrefs.newChatOnLaunch &&
          _threads.firstOrNull?.activeHeadNodeId != null;
      if (_threads.isEmpty || freshAtLaunch) {
        final created = await _gateway.createThread(
          _defaultThreadTitle,
          'chat',
          topic: 'general',
          assistantId: _assistants.isEmpty
              ? 'default_assistant'
              : _assistants.first.id,
        );
        _threads = <EngineThread>[created, ..._threads];
      }
      await _activateThread(_threads.first);

      // Clear any transient pre-boot diagnostic before painting ready state.
      _lastDiagnosticKey = null;
      _lastDiagnosticReason = null;
      _bootState = BootState.ready;
      notifyListeners();

      unawaited(_hydratePostBootMetadata());
    } catch (e, stack) {
      debugPrint('[bistre] bootstrap failed: $e\n$stack');
      if (dataDir.isNotEmpty && dataDir != 'memory') {
        CrashRecorder.recordSync(dataDir, e, stack);
      }
      _lastDiagnosticKey = FolioController.extractDiagnosticKey(e);
      _bootState = BootState.failed;
      notifyListeners();
    }
  }

  /// Hydrates secondary metadata (wallet totals, storage stats, recent runs, power status,
  /// KV prefs, custom fonts) after first paint, notifying only if anything visible changed.
  Future<void> _hydratePostBootMetadata() async {
    try {
      final (spend, dailySpend, stats, runs, power, bgTasks) = await (
        _gateway.getWalletSpendMicros(),
        _gateway.getWalletDailySpendMicros(),
        _gateway.getStorageStats(),
        _gateway.listAgentRuns(limit: 30),
        _gateway.powerGuardStatus(),
        _gateway.listBackgroundTasks(threadId: _activeThread?.id),
      ).wait;
      if (_disposed) return;
      final changed =
          spend != _walletSpendMicros ||
          dailySpend != _walletDailySpendMicros ||
          runs.isNotEmpty ||
          bgTasks.isNotEmpty;
      _walletSpendMicros = spend;
      _walletDailySpendMicros = dailySpend;
      _storageStats = stats;
      _agentRuns = runs;
      _powerStatus = power;
      _chatState.backgroundTasks = bgTasks;
      // Run independent post-boot KV/workspace/font hydrations concurrently instead of
      // paying 6 serial FFI roundtrips after first paint.
      await Future.wait<void>(<Future<void>>[
        _restoreUnreadDone(),
        _loadCachedModelsForProviders(),
        _loadAgentWorkspaceConfig(),
        _loadExtendedKvPrefs(),
        loadAllAssistantTools(),
        _hydrateCustomFontsFromSettings(),
      ]);
      if (_disposed) return;
      unawaited(refreshLibrary());
      unawaited(_loadPendingUpdate());
      unawaited(_restorePendingApprovals());
      if (_settings.otaAutoCheck && !_disposed) {
        unawaited(checkForUpdates(background: true));
      }
      if (BistrePowerGuardHost.isAndroid) {
        final keepReadyRaw = await _gateway.getKvMeta(
          'android.keep_ready_in_background',
        );
        _chatState.androidKeepReadyInBackground =
            keepReadyRaw == '1' || keepReadyRaw == 'true';
        await refreshAndroidHostStates();
        if (_chatState.androidKeepReadyInBackground) {
          await _syncAndroidService();
        }
        BistrePowerGuardHost.attachPowerEventListener((eventKind) {
          unawaited(_gateway.notifyPowerEvent(eventKind));
        });
      }
      if (!_disposed && changed) {
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Bistre: post-boot metadata hydration skipped: $e');
    }
  }

  Future<void> _hydrateCustomFontsFromSettings() async {
    if (_settings.proseFontPath.isNotEmpty) {
      final loaded = await BistreFontManager.loadFontFromFile(
        _settings.proseFontPath,
        preferredFamily: _settings.proseFontFamily,
      );
      _loadedProseFontFamily = loaded ?? BistreTypography.fontProse;
    } else if (_settings.proseFontFamily.isNotEmpty) {
      _loadedProseFontFamily = _settings.proseFontFamily;
    } else {
      _loadedProseFontFamily = BistreTypography.fontProse;
    }

    if (_settings.monoFontPath.isNotEmpty) {
      final loaded = await BistreFontManager.loadFontFromFile(
        _settings.monoFontPath,
        preferredFamily: _settings.monoFontFamily,
      );
      _loadedMonoFontFamily = loaded ?? BistreTypography.fontMono;
    } else if (_settings.monoFontFamily.isNotEmpty) {
      _loadedMonoFontFamily = _settings.monoFontFamily;
    } else {
      _loadedMonoFontFamily = BistreTypography.fontMono;
    }
  }

  /// Flushes pending work (deleted chats, window bounds, quiet settings) and shuts the engine
  /// down, which checkpoints the WAL and lets cancelled runs record their final state.
  /// Called once on app exit; later calls do nothing.
  Future<void> shutdownEngine() async {
    if (_engineShutDown) return;
    _engineShutDown = true;
    _settingsSaveTimer?.cancel();
    final unsaved = _pendingQuietSettings;
    _pendingQuietSettings = null;
    try {
      await flushPendingDraft();
      await flushPendingDeletes();
      await persistCurrentWindowBounds();
      if (unsaved != null) await _gateway.saveSettings(unsaved);
    } catch (e) {
      _noteNonFatal('shutdown_flush', e);
    }
    try {
      await _gateway.shutdown();
    } catch (e) {
      _noteNonFatal('engine_shutdown', e);
    }
  }
}
