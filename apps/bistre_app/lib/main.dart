import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException;
import 'package:flutter/widgets.dart';

import 'app/bistre_root_app_shell.dart';
import 'bridge/api.dart' show BistreNativeBridge;
import 'bridge/bistre_engine.dart';
import 'design/primitives/folio_error_fallback.dart';
import 'features/shell/controller/folio_controller.dart';
import 'features/shell/screen/folio_shell_screen.dart';
import 'l10n/bistre_localizations.dart';
import 'l10n/l10n_keys.g.dart';
import 'platform/android_host_contract.dart';
import 'platform/crash_recorder.dart';
import 'platform/desktop_host.dart';
import 'platform/host_memory.dart';
import 'platform/target_platform.dart';
import 'platform/vault_key_host.dart';

const MethodChannel _kHostDataDirChannel = MethodChannel(
  AndroidHostContract.desktopHostChannel,
);

/// Resolves the isolated local data directory for SQLite + encrypted `SecretVault`:
/// 1. Explicit `BISTRE_DATA_DIR` environment variable override (when set)
/// 2. Debug / dev builds: `<repo>/.bistre-dev/` (strictly isolated from real user data;
///    falls back to OS app-data directory if launched detached outside repo)
/// 3. Release / production builds: direct OS application data directory (no `path_provider`).
Future<(Directory, bool)> resolveBistreDataDir({
  String? prewarmedAndroidDir,
}) async {
  (Directory, bool) ensure(Directory d, bool dev) {
    if (kTargetIsAndroid && !d.existsSync()) d.createSync(recursive: true);
    return (d, dev);
  }

  final envOverride = Platform.environment['BISTRE_DATA_DIR']?.trim() ?? '';
  if (envOverride.isNotEmpty) {
    return ensure(
      Directory(envOverride),
      kDebugMode || envOverride.contains('.bistre-dev'),
    );
  }
  final prewarmed = prewarmedAndroidDir?.trim() ?? '';
  if (prewarmed.isNotEmpty) {
    return (Directory(prewarmed), kDebugMode);
  }
  if (kDebugMode) {
    final repoRoot =
        _findRepoRoot(Directory.current) ??
        _findRepoRoot(File(Platform.resolvedExecutable).parent);
    if (repoRoot != null) {
      return ensure(Directory('${repoRoot.path}/.bistre-dev'), true);
    }
  }
  if (kTargetIsWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA']?.trim() ?? '';
    if (localAppData.isNotEmpty) {
      return ensure(
        Directory('$localAppData\\${kDebugMode ? 'Bistre-Dev' : 'Bistre'}'),
        kDebugMode,
      );
    }
  }
  if (kTargetIsAndroid) {
    try {
      final androidDir = await _kHostDataDirChannel.invokeMethod<String>(
        'getAppDataDir',
      );
      if (androidDir != null && androidDir.trim().isNotEmpty) {
        return ensure(
          Directory('${androidDir.trim()}/bistre_data'),
          kDebugMode,
        );
      }
    } on MissingPluginException {
      // Headless unit test without Android host activity.
    }
  }
  final home = Platform.environment['HOME']?.trim() ?? '';
  if (kTargetIsMacOS && home.isNotEmpty) {
    const folder = kDebugMode ? 'Bistre-Dev' : 'Bistre';
    return ensure(
      Directory('$home/Library/Application Support/$folder'),
      kDebugMode,
    );
  }
  final xdg = Platform.environment['XDG_DATA_HOME']?.trim() ?? '';
  final base = xdg.isNotEmpty
      ? xdg
      : (home.isNotEmpty ? '$home/.local/share' : Directory.systemTemp.path);
  return ensure(
    Directory('$base/${kDebugMode ? 'bistre-dev' : 'bistre'}'),
    kDebugMode,
  );
}

Directory? _findRepoRoot(Directory start) {
  var dir = start.absolute;
  for (var depth = 0; depth < 12; depth++) {
    if (File('${dir.path}/AGENTS.md').existsSync() &&
        File('${dir.path}/Cargo.toml').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return null;
}

Future<void> main(List<String> args) async {
  final bootClock = Stopwatch()..start();
  debugPrint(
    '[BISTRE_PERF] phase=dart_isolate_ready epoch_ms=${DateTime.now().millisecondsSinceEpoch}',
  );
  WidgetsFlutterBinding.ensureInitialized();
  ErrorWidget.builder = FolioErrorFallback.fromFlutterError;
  // Bound decoded image memory (4 MiB on Android, 8 MiB on desktop; halved on < 4 GB).
  configureImageCacheCap(lowMemory: false);

  // Mount immediately with zero pre-runApp I/O using compile-time const localization catalogs.
  final l10nController = BistreLocalizationController.fromPlatformLocale();
  late final FolioController folioController;
  folioController = FolioController(
    gateway: FrbBistreEngineGateway(),
    defaultThreadTitle: l10nController.t(L10nKey.sidebarNewFolio),
    translateKey: l10nController.t,
    onLocaleSynced: (locale) {
      l10nController.setLocale(locale);
      if (l10nController.hasL10nKey(L10nKey.sidebarNewFolio)) {
        folioController.defaultThreadTitle = l10nController.t(
          L10nKey.sidebarNewFolio,
        );
      }
    },
    onClockFormatSynced: l10nController.setClockFormat,
    isDevEnvironment: kDebugMode,
  );

  scheduleBootstrapAfterFirstFrame(
    bootClock: bootClock,
    onBootstrap: () {
      debugPrint(
        '[BISTRE_PERF] bootstrap_start_ms=${bootClock.elapsedMilliseconds}',
      );
      unawaited(
        _bootstrapAfterFirstFrame(
          bootClock: bootClock,
          l10nController: l10nController,
          folioController: folioController,
        ),
      );
    },
  );

  assert(
    !BistreNativeBridge.isInitialized,
    'BistreNativeBridge must not initialize before runApp',
  );

  runApp(
    BistreApp(l10nController: l10nController, folioController: folioController),
  );

  assert(
    !BistreNativeBridge.isInitialized,
    'BistreNativeBridge must remain uninitialized until SessionLifecycleController.bootstrap runs after runApp',
  );
}

/// Schedules startup bootstrap.
///
/// On Android, waits for the explicit `MainActivity.onFlutterUiDisplayed` host
/// callback (posted after `finishDrawingWindow` completes) so Frame 1 presents
/// before l10n/FFI bootstrap runs on the merged Platform/UI thread.
/// On desktop hosts, starts immediately before `runApp` so FFI `dlopen`, Tokio
/// runtime warm-up, and `ipc_mux_boot` overlap with Frame 1 layout and raster.
@visibleForTesting
VoidCallback scheduleBootstrapAfterFirstFrame({
  required VoidCallback onBootstrap,
  Stopwatch? bootClock,
  bool? isAndroidOverride,
  VoidCallback? ensureChannelHandler,
}) {
  final isAndroid =
      !kExcludeAndroidHost && (isAndroidOverride ?? kTargetIsAndroid);
  var started = false;
  VoidCallback? detach;

  void runOnce() {
    if (started) return;
    started = true;
    detach?.call();
    detach = null;
    onBootstrap();
  }

  if (isAndroid) {
    detach = BistreAndroidHostCallbacks.attachAll(
      onFlutterUiDisplayed: runOnce,
      ensureHandler:
          ensureChannelHandler ?? BistreDesktopHost.ensureChannelHandler,
    );
  }

  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (bootClock != null) {
      debugPrint(
        '[BISTRE_PERF] phase=first_frame epoch_ms=${DateTime.now().millisecondsSinceEpoch} first_frame_ms=${bootClock.elapsedMilliseconds} rss_bytes=${ProcessInfo.currentRss}',
      );
    }
  });

  if (!isAndroid) {
    runOnce();
  }

  return () {
    started = true;
    detach?.call();
    detach = null;
  };
}

Future<void> _bootstrapAfterFirstFrame({
  required Stopwatch bootClock,
  required BistreLocalizationController l10nController,
  required FolioController folioController,
}) async {
  unawaited(configureGpuResourceCacheCap(lowMemory: false));
  unawaited(
    l10nController.ensureDesiredLocaleLoaded().then((_) {
      if (l10nController.hasL10nKey(L10nKey.sidebarNewFolio)) {
        folioController.defaultThreadTitle = l10nController.t(
          L10nKey.sidebarNewFolio,
        );
      }
    }),
  );
  final prewarm = kExcludeAndroidHost
      ? null
      : BistreAndroidHostCallbacks.takeBootstrapPrewarm();
  primePrewarmedAndroidVaultKey(prewarm?.vaultKey);
  final (dataDir, isDevEnv) = await resolveBistreDataDir(
    prewarmedAndroidDir: prewarm?.dataDir,
  );

  // Local-only redacted crash recorder (zero telemetry; scrubs API keys/bearer tokens).
  void recordCrash(Object error, StackTrace? stack) {
    CrashRecorder.recordSync(dataDir.path, error, stack);
    if (folioController.bootState != BootState.ready) {
      CrashRecorder.recordStartupCrashSync(dataDir.path);
    }
  }

  final prevFlutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    recordCrash(details.exception, details.stack);
    prevFlutterError?.call(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    recordCrash(error, stack);
    return false;
  };

  folioController.isDevEnvironment = isDevEnv;

  await folioController.lifecycleController.bootstrap(
    dataDir.path,
    deferPostBoot: true,
    onReadyPainted: () {
      debugPrint(
        '[BISTRE_PERF] chat_ready_ms=${bootClock.elapsedMilliseconds} threads=${folioController.threads.length}',
      );
    },
  );
  if (kTargetIsLinux) _syncTrayLabels(l10nController);
}

void _syncTrayLabels(BistreLocalizationController l10n) => unawaited(
  BistreDesktopHost.setTrayLabels(
    open: l10n.t(L10nKey.trayOpen),
    quit: l10n.t(L10nKey.trayQuit),
  ),
);

/// Pure `WidgetsApp` root shell: zero Material or Cupertino UI library dependencies (ADR-0001).
class BistreApp extends StatefulWidget {
  const BistreApp({
    super.key,
    required this.l10nController,
    required this.folioController,
  });

  final BistreLocalizationController l10nController;
  final FolioController folioController;

  @override
  State<BistreApp> createState() => _BistreAppState();
}

class _BistreAppState extends State<BistreApp> with WidgetsBindingObserver {
  bool _appResumed = true;

  static bool get _isDesktop => kTargetIsDesktop;

  void _followLanguage() {
    if (!widget.l10nController.hasL10nKey(L10nKey.sidebarNewFolio)) return;
    widget.folioController.defaultThreadTitle = widget.l10nController.t(
      L10nKey.sidebarNewFolio,
    );
    if (_isDesktop) _syncTrayLabels(widget.l10nController);
  }

  VoidCallback? _detachAndroidHost;
  VoidCallback? _detachL10nIdleClear;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _detachL10nIdleClear = IdleMemoryManager.instance.registerCacheClearHook(
      widget.l10nController.clearDecodeCaches,
    );
    _followLanguage();
    widget.l10nController.addListener(_followLanguage);
    if (_isDesktop) {
      BistreDesktopHost.attachWindowBoundsListener(_onWindowBoundsChanged);
      BistreDesktopHost.attachHostPasteListener(_onHostPaste);
    }
    BistreDesktopHost.attachFilesDroppedListener(_onFilesDropped);
    BistreDesktopHost.attachMediaPlaybackFailedListener(_onMediaPlaybackFailed);
    final ctrl = widget.folioController;
    _detachAndroidHost = BistreAndroidHostCallbacks.attachAll(
      onSharedText: (t) => ctrl.hostHandoffController.handleSharedText(t),
      onWorkspaceSync: (r) =>
          ctrl.hostHandoffController.handleWorkspaceSyncResult(r),
      onPendingPicker: (r) =>
          ctrl.hostHandoffController.handlePendingPickerResult(r),
      ensureHandler: BistreDesktopHost.ensureChannelHandler,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_consumePendingHandoffsAfterDisplay(ctrl));
    });
  }

  Future<void> _consumePendingHandoffsAfterDisplay(FolioController ctrl) async {
    await BistreAndroidHostCallbacks.waitForFirstFrameDisplayed();
    if (!mounted) return;
    final xs = await BistreAndroidHostCallbacks.consumePendingHandoffs();
    if (mounted) xs.forEach(ctrl.hostHandoffController.enqueueHostHandoff);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.l10nController.removeListener(_followLanguage);
    if (_isDesktop) {
      BistreDesktopHost.detachWindowBoundsListener(_onWindowBoundsChanged);
      BistreDesktopHost.detachHostPasteListener(_onHostPaste);
    }
    BistreDesktopHost.detachFilesDroppedListener(_onFilesDropped);
    BistreDesktopHost.detachMediaPlaybackFailedListener(_onMediaPlaybackFailed);
    _detachAndroidHost?.call();
    _detachL10nIdleClear?.call();
    super.dispose();
  }

  void _onHostPaste() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null || !ctx.mounted) return;
    Actions.maybeInvoke<PasteTextIntent>(
      ctx,
      const PasteTextIntent(SelectionChangedCause.keyboard),
    );
  }

  @override
  void didHaveMemoryPressure() {
    if (IdleMemoryManager.instance.isDispatchingMemoryPressure) return;
    widget.folioController.lifecycleController.evictIdleCaches(
      clearImageCache: true,
      clearLiveImages: true,
      trimHost: false,
    );
  }

  void _onMediaPlaybackFailed() =>
      widget.folioController.threadTransferController.onMediaPlaybackFailed();

  void _onFilesDropped(List<String> paths) => paths.forEach(
    widget.folioController.attachmentController.attachLocalFile,
  );

  void _onWindowBoundsChanged(DesktopWindowBounds bounds) =>
      unawaited(widget.folioController.persistWindowBounds(bounds));

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_appResumed != resumed && mounted) {
      setState(() => _appResumed = resumed);
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      unawaited(widget.folioController.persistCurrentWindowBounds());
      // A phone may kill the app once it is in the background.
      unawaited(widget.folioController.flushPendingDraft());
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      widget.folioController.lifecycleController.evictIdleCaches(
        clearImageCache: true,
        clearLiveImages: true,
      );
    }
    // Back from the background: core ends streams that died meanwhile, and the
    // chats' live state is rechecked against core's run list.
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.folioController.lifecycleController.onAppResumed());
    }
    // The process is going away without an exit request (Android activity destroyed).
    if (state == AppLifecycleState.detached) {
      unawaited(widget.folioController.lifecycleController.shutdownEngine());
    }
  }

  /// Desktop window close: finish pending work and shut the engine down before exiting, so
  /// the WAL is checkpointed and running chats record their final state.
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await widget.folioController.lifecycleController.shutdownEngine();
    return AppExitResponse.exit;
  }

  /// `<chat title> - Bistre`, `Settings - Bistre`, or a live `Replying · …` caption.
  String _windowTitle(FolioController ctrl) {
    final l10n = widget.l10nController;
    if (ctrl.settingsOpen) return l10n.t(L10nKey.appWindowTitleSettings);
    final title = ctrl.activeThread?.title.trim() ?? '';
    if (title.isEmpty) return l10n.t(L10nKey.appTitle);
    return l10n.t(
      ctrl.isStreaming
          ? L10nKey.appWindowTitleReplying
          : L10nKey.appWindowTitle,
      {'title': title},
    );
  }

  @override
  Widget build(BuildContext context) => BistreRootAppShell(
    l10nController: widget.l10nController,
    folioController: widget.folioController,
    appTitle: () => widget.l10nController.t(L10nKey.appTitle),
    windowTitle: () => _windowTitle(widget.folioController),
    windowTitleListenable: widget.folioController,
    tickersEnabled: _appResumed,
    syncAndroidSystemUi: true,
    home: FolioShellScreen(controller: widget.folioController),
  );
}
