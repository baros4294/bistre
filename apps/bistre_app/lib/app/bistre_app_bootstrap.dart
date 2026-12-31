import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException;
import 'package:flutter/widgets.dart';

import '../bridge/api.dart' show BistreNativeBridge;
import '../bridge/bistre_engine.dart';
import '../design/primitives/folio_error_fallback.dart';
import '../features/shell/controller/folio_controller.dart';
import '../l10n/bistre_localizations.dart';
import '../l10n/l10n_keys.g.dart';
import '../platform/crash_recorder.dart';
import '../platform/host_bridge.dart';
import '../platform/host_channel.dart';
import '../platform/host_memory.dart';
import '../platform/target_platform.dart';
import 'bistre_root_app_shell.dart';

/// Shared bootstrap controllers created synchronously before `runApp` with zero pre-mount I/O.
typedef BistreBootstrapHandles = ({
  Stopwatch bootClock,
  BistreLocalizationController l10nController,
  FolioController folioController,
});

/// Resolves the isolated local data directory for SQLite + encrypted `SecretVault`:
/// 1. Explicit `BISTRE_DATA_DIR` environment variable override (when set)
/// 2. Prewarmed Android data directory (when provided by Android host)
/// 3. Debug / dev builds: `<repo>/.bistre-dev/` (falls back to OS app-data dir if detached)
/// 4. Release / production builds: direct OS application data directory (no `path_provider`).
Future<(Directory, bool)> resolveBistreDataDir({
  String? prewarmedAndroidDir,
}) async {
  final env = Platform.environment;
  final envOverride = env['BISTRE_DATA_DIR']?.trim() ?? '';
  final prewarmed = prewarmedAndroidDir?.trim() ?? '';
  if (envOverride.isEmpty && prewarmed.isNotEmpty) {
    return (Directory(prewarmed), kDebugMode);
  }
  final (dir, dev) = await _resolveRawBistreDataDir(envOverride, env);
  if (kTargetIsAndroid) await dir.create(recursive: true);
  return (dir, dev);
}

/// Synchronously resolves the desktop data directory from environment variables
/// without async microtasks or disk I/O (mirrors native C++ prewarm resolution).
(Directory, bool) resolveDesktopDataDirSync([Map<String, String>? envMap]) {
  final env = envMap ?? Platform.environment;
  final envOverride = env['BISTRE_DATA_DIR']?.trim() ?? '';
  if (envOverride.isNotEmpty) {
    return (
      Directory(envOverride),
      kDebugMode || envOverride.contains('.bistre-dev'),
    );
  }
  if (kDebugMode && !kTargetIsAndroid) {
    final visited = <String>{};
    final repoRoot =
        _findRepoRoot(Directory.current, visited) ??
        _findRepoRoot(File(Platform.resolvedExecutable).parent, visited);
    if (repoRoot != null) {
      return (Directory('${repoRoot.path}/.bistre-dev'), true);
    }
  }
  if (kTargetIsWindows) {
    final localAppData = env['LOCALAPPDATA']?.trim() ?? '';
    if (localAppData.isNotEmpty) {
      return (
        Directory('$localAppData\\${kDebugMode ? 'Bistre-Dev' : 'Bistre'}'),
        kDebugMode,
      );
    }
  }
  final home = env['HOME']?.trim() ?? '';
  final xdg = env['XDG_DATA_HOME']?.trim() ?? '';
  final base = xdg.isNotEmpty
      ? xdg
      : (home.isNotEmpty ? '$home/.local/share' : Directory.systemTemp.path);
  return (
    Directory('$base/${kDebugMode ? 'bistre-dev' : 'bistre'}'),
    kDebugMode,
  );
}

Future<(Directory, bool)> _resolveRawBistreDataDir(
  String envOverride,
  Map<String, String> env,
) async {
  if (envOverride.isEmpty && kTargetIsAndroid) {
    try {
      final androidDir = await const MethodChannel(kBistreHostChannelName)
          .invokeMethod<String>('getAppDataDir');
      if (androidDir != null && androidDir.trim().isNotEmpty) {
        return (Directory('${androidDir.trim()}/bistre_data'), kDebugMode);
      }
    } on MissingPluginException {
      // Headless unit test without Android host activity.
    }
  }
  return resolveDesktopDataDirSync(env);
}

Directory? _findRepoRoot(Directory start, Set<String> visited) {
  var dir = start.absolute;
  for (var depth = 0; depth < 12; depth++) {
    if (!visited.add(dir.path)) break;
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

/// Starts the cold-start clock, logs isolate readiness, and ensures Flutter binding is initialized
/// without constructing controllers before Frame 1.
Stopwatch initBistreFlutterBinding() {
  final bootClock = Stopwatch()..start();
  debugPrint(
    '[BISTRE_PERF] phase=dart_isolate_ready epoch_ms=${DateTime.now().millisecondsSinceEpoch}',
  );
  WidgetsFlutterBinding.ensureInitialized();
  return bootClock;
}

/// Initializes Flutter binding, error widget, image cache cap, and root controllers.
BistreBootstrapHandles createBistreBootstrapControllers({
  Stopwatch? bootClock,
}) {
  final clock = bootClock ?? initBistreFlutterBinding();
  if (bootClock != null) {
    WidgetsFlutterBinding.ensureInitialized();
  }
  ErrorWidget.builder = FolioErrorFallback.fromFlutterError;
  configureImageCacheCap(lowMemory: false);

  final l10nController = BistreLocalizationController.fromPlatformLocale();
  late final FolioController folioController;
  folioController = FolioController(
    gateway: FrbBistreEngineGateway(),
    defaultThreadTitle: l10nController.t(L10nKey.sidebarNewFolio),
    translateKey: l10nController.t,
    onLocaleSynced: (locale) {
      final prevLocale = l10nController.activeLocale;
      final prevCatalog = l10nController.currentCatalog;
      l10nController.setLocale(locale);
      if ((l10nController.activeLocale != prevLocale ||
              !identical(l10nController.currentCatalog, prevCatalog)) &&
          l10nController.hasL10nKey(L10nKey.sidebarNewFolio)) {
        folioController.defaultThreadTitle = l10nController.t(
          L10nKey.sidebarNewFolio,
        );
      }
    },
    onClockFormatSynced: l10nController.setClockFormat,
    isDevEnvironment: kDebugMode,
  );
  return (
    bootClock: clock,
    l10nController: l10nController,
    folioController: folioController,
  );
}

/// Asserts that FFI bridge initialization remains deferred until after `runApp`.
void assertNativeBridgeNotInitialized(String message) {
  assert(!BistreNativeBridge.isInitialized, message);
}

/// Logs first-frame performance timing once the initial Flutter frame paints.
void logFirstFrameAfterPaint(Stopwatch? bootClock) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (bootClock != null) {
      debugPrint(
        '[BISTRE_PERF] phase=first_frame epoch_ms=${DateTime.now().millisecondsSinceEpoch} first_frame_ms=${bootClock.elapsedMilliseconds} rss_bytes=${ProcessInfo.currentRss}',
      );
    }
  });
}

void _installBootstrapCrashHandlers(
  String dataDirPath,
  FolioController folioController,
) {
  void recordCrash(Object error, StackTrace? stack) {
    CrashRecorder.recordSync(dataDirPath, error, stack);
    if (folioController.bootState != BootState.ready) {
      CrashRecorder.recordStartupCrashSync(dataDirPath);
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
}

VoidCallback _buildReadyPaintedCallback(
  Stopwatch bootClock,
  FolioController folioController,
  VoidCallback? onAfterBootstrap,
) => () {
  debugPrint(
    '[BISTRE_PERF] chat_ready_ms=${bootClock.elapsedMilliseconds} threads=${folioController.threads.length}',
  );
  if (onAfterBootstrap != null) Timer(Duration.zero, onAfterBootstrap);
};

/// Attempts non-blocking consumption of an already-completed native C++ prewarmed
/// `BootSnapshot` before `runApp` so Frame 1 renders the ready chat directly.
bool tryRunPrewarmedDesktopBootstrap({
  required Stopwatch bootClock,
  required FolioController folioController,
  VoidCallback? onAfterBootstrap,
}) {
  final (dataDir, isDevEnv) = resolveDesktopDataDirSync();
  folioController.isDevEnvironment = isDevEnv;
  final ready = folioController.lifecycleController
      .tryBootstrapFromPrewarmedSync(
        dataDir.path,
        onReadyPainted: _buildReadyPaintedCallback(
          bootClock,
          folioController,
          onAfterBootstrap,
        ),
      );
  if (ready) _installBootstrapCrashHandlers(dataDir.path, folioController);
  return ready;
}

/// Runs data directory resolution, crash recorder wiring, and engine bootstrap.
Future<void> runBistreBootstrap({
  required Stopwatch bootClock,
  required BistreLocalizationController l10nController,
  required FolioController folioController,
  String? prewarmedAndroidDir,
  VoidCallback? onAfterBootstrap,
}) async {
  final (dataDir, isDevEnv) = await resolveBistreDataDir(
    prewarmedAndroidDir: prewarmedAndroidDir,
  );
  _installBootstrapCrashHandlers(dataDir.path, folioController);

  folioController.isDevEnvironment = isDevEnv;
  await folioController.lifecycleController.bootstrap(
    dataDir.path,
    deferPostBoot: true,
    onReadyPainted: _buildReadyPaintedCallback(
      bootClock,
      folioController,
      onAfterBootstrap,
    ),
  );
}

/// Shared lifecycle host around [BistreRootAppShell] used by both desktop and Android apps.
class BistreAppShellHost extends StatefulWidget {
  const BistreAppShellHost({
    super.key,
    required this.l10nController,
    required this.folioController,
    required this.home,
    this.syncAndroidSystemUi = false,
    this.deferHostListenersUntilReady = false,
    this.onLanguageChanged,
    this.onAttachPlatformListeners,
    this.onPostFirstFrame,
  });

  final BistreLocalizationController l10nController;
  final FolioController folioController;
  final Widget home;
  final bool syncAndroidSystemUi;
  final bool deferHostListenersUntilReady;
  final VoidCallback? onLanguageChanged;
  final VoidCallback? Function(FolioController controller)?
  onAttachPlatformListeners;
  final void Function(FolioController controller, bool Function() isMounted)?
  onPostFirstFrame;

  @override
  State<BistreAppShellHost> createState() => _BistreAppShellHostState();
}

class _BistreAppShellHostState extends State<BistreAppShellHost>
    with WidgetsBindingObserver {
  bool _appResumed = true;
  bool _hostListenersAttached = false;
  bool _waitingBootReady = false;
  VoidCallback? _detachPlatformListeners;
  VoidCallback? _detachL10nIdleClear;
  String? _lastSyncedLocale;
  BistreLocaleCatalog? _lastSyncedCatalog;

  void _followLanguage() {
    final l10n = widget.l10nController;
    if (_lastSyncedLocale == l10n.activeLocale &&
        identical(_lastSyncedCatalog, l10n.currentCatalog)) {
      return;
    }
    if (!l10n.hasL10nKey(L10nKey.sidebarNewFolio)) return;
    _lastSyncedLocale = l10n.activeLocale;
    _lastSyncedCatalog = l10n.currentCatalog;
    widget.folioController.defaultThreadTitle = l10n.t(L10nKey.sidebarNewFolio);
    widget.onLanguageChanged?.call();
  }

  void _registerL10nIdleClear() {
    _detachL10nIdleClear?.call();
    _detachL10nIdleClear = IdleMemoryManager.instance.registerCacheClearHook(
      widget.l10nController.clearDecodeCaches,
    );
  }

  void _attachDeferredListeners() {
    if (_hostListenersAttached || !mounted) return;
    _hostListenersAttached = true;
    _registerL10nIdleClear();
    _followLanguage();
    widget.l10nController.addListener(_followLanguage);
    BistreHostBridge.attachFilesDroppedListener(_onFilesDropped);
    BistreHostBridge.attachMediaPlaybackProgressListener(
      _onMediaPlaybackProgress,
    );
    BistreHostBridge.attachMediaPlaybackCompletedListener(
      _onMediaPlaybackCompleted,
    );
    BistreHostBridge.attachMediaPlaybackFailedListener(_onMediaPlaybackFailed);
    _detachPlatformListeners = widget.onAttachPlatformListeners?.call(
      widget.folioController,
    );
  }

  void _scheduleDeferredHostSetup() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Timer(Duration.zero, () {
        if (!mounted) return;
        _attachDeferredListeners();
        widget.onPostFirstFrame?.call(widget.folioController, () => mounted);
      });
    });
  }

  void _onDesktopBootStateChanged() {
    if (widget.folioController.bootState == BootState.loading) return;
    if (_waitingBootReady) {
      _waitingBootReady = false;
      widget.folioController.session.removeListener(_onDesktopBootStateChanged);
    }
    _scheduleDeferredHostSetup();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.folioController.liveTurn.coalescePerVsync = true;
    if (widget.deferHostListenersUntilReady && kTargetIsDesktop) {
      if (widget.folioController.bootState == BootState.loading) {
        _waitingBootReady = true;
        widget.folioController.session.addListener(_onDesktopBootStateChanged);
      } else {
        _scheduleDeferredHostSetup();
      }
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _attachDeferredListeners();
        widget.onPostFirstFrame?.call(widget.folioController, () => mounted);
      });
    }
  }

  @override
  void didUpdateWidget(covariant BistreAppShellHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.folioController != widget.folioController) {
      widget.folioController.liveTurn.coalescePerVsync = true;
    }
    if (!_hostListenersAttached) return;
    if (oldWidget.l10nController != widget.l10nController) {
      oldWidget.l10nController.removeListener(_followLanguage);
      _registerL10nIdleClear();
      _lastSyncedLocale = null;
      _lastSyncedCatalog = null;
      _followLanguage();
      widget.l10nController.addListener(_followLanguage);
    }
    if (oldWidget.folioController != widget.folioController) {
      _lastSyncedLocale = null;
      _followLanguage();
    }
  }

  @override
  void dispose() {
    if (_waitingBootReady) {
      _waitingBootReady = false;
      widget.folioController.session.removeListener(_onDesktopBootStateChanged);
    }
    WidgetsBinding.instance.removeObserver(this);
    if (_hostListenersAttached) {
      _hostListenersAttached = false;
      widget.l10nController.removeListener(_followLanguage);
      BistreHostBridge.detachFilesDroppedListener(_onFilesDropped);
      BistreHostBridge.detachMediaPlaybackProgressListener(
        _onMediaPlaybackProgress,
      );
      BistreHostBridge.detachMediaPlaybackCompletedListener(
        _onMediaPlaybackCompleted,
      );
      BistreHostBridge.detachMediaPlaybackFailedListener(
        _onMediaPlaybackFailed,
      );
      _detachPlatformListeners?.call();
      _detachPlatformListeners = null;
      _detachL10nIdleClear?.call();
      _detachL10nIdleClear = null;
    }
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    if (IdleMemoryManager.instance.isDispatchingMemoryPressure) return;
    widget.folioController.lifecycleController.evictIdleCaches(
      clearImageCache: true,
      trimGpuCache: true,
      trimHost: false,
    );
  }

  void _onMediaPlaybackProgress(HostMediaPlaybackProgress progress) => widget
      .folioController
      .threadTransferController
      .onMediaPlaybackProgress(progress);

  void _onMediaPlaybackCompleted(int durationMs) => widget
      .folioController
      .threadTransferController
      .onMediaPlaybackCompleted(durationMs);

  void _onMediaPlaybackFailed(String? detail) => widget
      .folioController
      .threadTransferController
      .onMediaPlaybackFailed(detail);

  void _onFilesDropped(List<String> paths) => paths.forEach(
    widget.folioController.attachmentController.attachLocalFile,
  );

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_appResumed != resumed && mounted)
      setState(() => _appResumed = resumed);
    if (!resumed) {
      unawaited(widget.folioController.persistCurrentWindowBounds());
      unawaited(widget.folioController.flushPendingDraft());
    }
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      widget.folioController.lifecycleController.evictIdleCaches(
        clearImageCache: true,
        trimGpuCache: true,
      );
    } else if (resumed) {
      unawaited(widget.folioController.lifecycleController.onAppResumed());
    } else if (state == AppLifecycleState.detached) {
      unawaited(widget.folioController.lifecycleController.shutdownEngine());
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await widget.folioController.lifecycleController.shutdownEngine();
    return AppExitResponse.exit;
  }

  String _windowTitle(FolioController ctrl) {
    final l10n = widget.l10nController;
    if (ctrl.settingsOpen) return l10n.t(L10nKey.appWindowTitleSettings);
    final title = ctrl.activeThread?.title.trim() ?? '';
    if (title.isEmpty) return l10n.t(L10nKey.appTitle);
    final displayTitle = l10n.textDirection == TextDirection.rtl
        ? l10n.isolate(title)
        : title;
    return l10n.t(
      ctrl.isStreaming
          ? L10nKey.appWindowTitleReplying
          : L10nKey.appWindowTitle,
      {'title': displayTitle},
    );
  }

  @override
  Widget build(BuildContext context) => BistreRootAppShell(
    l10nController: widget.l10nController,
    folioController: widget.folioController,
    appTitle: () => widget.l10nController.t(L10nKey.appTitle),
    windowTitle: () => _windowTitle(widget.folioController),
    windowTitleListenable: widget.folioController.stores.windowTitle,
    tickersEnabled: _appResumed,
    syncAndroidSystemUi: widget.syncAndroidSystemUi,
    home: widget.home,
  );
}
