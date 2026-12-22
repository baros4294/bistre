import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'app/bistre_root_app_shell.dart';
import 'app/perf_probe.dart';
import 'bridge/bistre_engine.dart';
import 'design/primitives/ink_primitives.dart';
import 'features/chat/markdown/code_syntax_highlighter.dart';
import 'features/chat/markdown/markdown_folio_view.dart';
import 'features/chat/timeline/tool_timeline_view.dart'
    show clearTimelineMemoCaches;
import 'features/quick_ask/quick_ask_app.dart';
import 'features/shell/controller/folio_controller.dart';
import 'features/shell/screen/folio_shell_screen.dart';
import 'l10n/bistre_localizations.dart';
import 'l10n/l10n_keys.g.dart';
import 'platform/android_host_contract.dart';
import 'platform/crash_recorder.dart';
import 'platform/desktop_host.dart';
import 'platform/host_memory.dart';

/// Resolves the isolated local data directory for SQLite + encrypted `SecretVault`:
/// 1. Explicit `BISTRE_DATA_DIR` environment variable override (when set)
/// 2. Debug / dev builds: `<repo>/.bistre-dev/` (strictly isolated from real user data;
///    falls back to `%LOCALAPPDATA%\Bistre-Dev` if launched detached outside repo)
/// 3. Release / production builds: OS application data directory (`%LOCALAPPDATA%\Bistre` on Windows)
Future<(Directory, bool)> resolveBistreDataDir() async {
  final envOverride = Platform.environment['BISTRE_DATA_DIR']?.trim() ?? '';
  if (envOverride.isNotEmpty) {
    final dir = Directory(envOverride);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return (dir, kDebugMode || envOverride.contains('.bistre-dev'));
  }

  if (kDebugMode) {
    final repoRoot =
        _findRepoRoot(Directory.current) ??
        _findRepoRoot(File(Platform.resolvedExecutable).parent);
    if (repoRoot != null) {
      final devDir = Directory('${repoRoot.path}/.bistre-dev');
      if (!devDir.existsSync()) devDir.createSync(recursive: true);
      return (devDir, true);
    }
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
      if (localAppData.isNotEmpty) {
        final devDir = Directory('$localAppData\\Bistre-Dev');
        if (!devDir.existsSync()) devDir.createSync(recursive: true);
        return (devDir, true);
      }
    }
  }

  if (Platform.isWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
    if (localAppData.isNotEmpty) {
      final prodDir = Directory('$localAppData\\Bistre');
      if (!prodDir.existsSync()) prodDir.createSync(recursive: true);
      return (prodDir, false);
    }
  }

  final supportDir = await getApplicationSupportDirectory();
  final dataDir = Directory('${supportDir.path}/bistre_data');
  if (!dataDir.existsSync()) {
    dataDir.createSync(recursive: true);
  }
  return (dataDir, kDebugMode);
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
  final isQuickAsk = args.contains('--quick-ask');
  final bootClock = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  // Bound decoded image memory (8 MiB normal on 8 GB hosts; lowered to 4 MiB on < 4 GB).
  PaintingBinding.instance.imageCache
    ..maximumSize = 32
    ..maximumSizeBytes = 8 << 20;
  unawaited(configureGpuResourceCacheCap(lowMemory: false));

  // Mount immediately with zero pre-runApp I/O while inferring initial platform locale & RTL.
  final l10nController = BistreLocalizationController.deferred();
  late final FolioController folioController;
  folioController = FolioController(
    gateway: FrbBistreEngineGateway(),
    defaultThreadTitle: '',
    translateKey: l10nController.t,
    onLocaleSynced: (locale) async {
      await l10nController.setLocaleAndLoad(locale);
      if (l10nController.hasKey(L10nKey.sidebarNewFolio.key)) {
        folioController.defaultThreadTitle = l10nController.t(
          L10nKey.sidebarNewFolio,
        );
      }
    },
    isDevEnvironment: kDebugMode,
  );

  // Opt-in perf probe for `just perf` (Spec 11 §5): metrics are appended as `key=value` lines to
  // the file named by `BISTRE_PERF_PROBE`. Never instantiated in normal use.
  final probePath = Platform.environment['BISTRE_PERF_PROBE']?.trim() ?? '';
  final BistrePerfProbe? perfProbe = probePath.isEmpty
      ? null
      : BistrePerfProbe(
          bootClock: bootClock,
          write: (line) {
            try {
              File(probePath)
                  .writeAsStringSync('$line\n', mode: FileMode.append);
            } on FileSystemException {
              // Probe output is best-effort; a missing directory must never affect the app.
            }
          },
          currentRssBytes: () => ProcessInfo.currentRss,
          streamProbeEnabled:
              Platform.environment['BISTRE_PERF_STREAM_PROBE']?.trim() == '1',
        );
  perfProbe?.attachStartupTimings();

  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (perfProbe != null) {
      perfProbe.recordFirstFrame();
    } else {
      debugPrint(
        '[BISTRE_PERF] first_frame_ms=${bootClock.elapsedMilliseconds} rss_bytes=${ProcessInfo.currentRss}',
      );
    }
  });

  unawaited(
    _bootstrapAfterFirstFrame(
      l10nController: l10nController,
      folioController: folioController,
      perfProbe: perfProbe,
      isQuickAsk: isQuickAsk,
    ),
  );

  perfProbe?.recordRunApp();
  runApp(
    isQuickAsk
        ? BistreQuickAskApp(
            l10nController: l10nController,
            folioController: folioController,
          )
        : BistreApp(
            l10nController: l10nController,
            folioController: folioController,
          ),
  );
}

Future<void> _bootstrapAfterFirstFrame({
  required BistreLocalizationController l10nController,
  required FolioController folioController,
  required BistrePerfProbe? perfProbe,
  bool isQuickAsk = false,
}) async {
  final dirSw = perfProbe == null ? null : (Stopwatch()..start());
  final (_, (dataDir, isDevEnv)) = await (
    l10nController.hydrateBundled(),
    resolveBistreDataDir(),
  ).wait;
  if (dirSw != null) perfProbe?.recordL10nAndDir(dirSw.elapsedMilliseconds);

  // Local-only redacted crash recorder (zero telemetry; scrubs API keys/bearer tokens).
  final prevFlutterError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    CrashRecorder.recordSync(dataDir.path, details.exception, details.stack);
    if (folioController.bootState != BootState.ready) {
      CrashRecorder.recordStartupCrashSync(dataDir.path);
    }
    prevFlutterError?.call(details);
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    CrashRecorder.recordSync(dataDir.path, error, stack);
    if (folioController.bootState != BootState.ready) {
      CrashRecorder.recordStartupCrashSync(dataDir.path);
    }
    return false;
  };

  folioController
    ..isDevEnvironment = isDevEnv
    ..defaultThreadTitle = l10nController.t(L10nKey.sidebarNewFolio)
    ..attachPendingCrashReport(CrashRecorder.readAndClearPending(dataDir.path));

  await folioController.bootstrap(
    dataDir.path,
    deferPostBoot: true,
    restoreMainWindowBounds: !isQuickAsk,
  );
  if (!isQuickAsk && Platform.isLinux) {
    unawaited(
      BistreDesktopHost.setTrayLabels(
        quickAsk: l10nController.t(L10nKey.trayQuickAsk),
        open: l10nController.t(L10nKey.trayOpen),
        quit: l10nController.t(L10nKey.trayQuit),
      ),
    );
  }
  if (perfProbe != null) {
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => perfProbe.onChatReady(folioController),
    );
    WidgetsBinding.instance.scheduleFrame();
  }
}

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

  static final bool _isDesktop = Platform.isWindows || Platform.isLinux;

  void _followLanguage() {
    if (!widget.l10nController.hasKey(L10nKey.sidebarNewFolio.key)) return;
    widget.folioController.defaultThreadTitle = widget.l10nController.t(
      L10nKey.sidebarNewFolio,
    );
    if (_isDesktop) {
      unawaited(
        BistreDesktopHost.setTrayLabels(
          quickAsk: widget.l10nController.t(L10nKey.trayQuickAsk),
          open: widget.l10nController.t(L10nKey.trayOpen),
          quit: widget.l10nController.t(L10nKey.trayQuit),
        ),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _followLanguage();
    widget.l10nController.addListener(_followLanguage);
    if (_isDesktop) {
      BistreDesktopHost.attachWindowBoundsListener(_onWindowBoundsChanged);
      BistreDesktopHost.attachHostPasteListener(_onHostPaste);
    }
    BistreDesktopHost.attachFilesDroppedListener(_onFilesDropped);
    BistreDesktopHost.attachMediaPlaybackFailedListener(_onMediaPlaybackFailed);
    BistreAndroidHostCallbacks.attachSharedTextListener(
      _onSharedText,
      ensureHandler: BistreDesktopHost.ensureChannelHandler,
    );
    BistreAndroidHostCallbacks.attachWorkspaceSyncResultListener(
      _onWorkspaceSyncResult,
      ensureHandler: BistreDesktopHost.ensureChannelHandler,
    );
    BistreAndroidHostCallbacks.attachPendingPickerResultListener(
      _onPendingPickerResult,
      ensureHandler: BistreDesktopHost.ensureChannelHandler,
    );
    unawaited(
      BistreAndroidHostCallbacks.consumePendingSharedText().then((shared) {
        if (mounted && shared != null) _onSharedText(shared);
      }),
    );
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
    BistreAndroidHostCallbacks.detachSharedTextListener(_onSharedText);
    BistreAndroidHostCallbacks.detachWorkspaceSyncResultListener(
      _onWorkspaceSyncResult,
    );
    BistreAndroidHostCallbacks.detachPendingPickerResultListener(
      _onPendingPickerResult,
    );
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
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    MarkdownFolioView.clearParseCache();
    clearSyntaxHighlightCaches();
    clearTimelineMemoCaches();
    EngravedIcon.clearRasterCache();
  }

  void _onMediaPlaybackFailed() =>
      widget.folioController.onMediaPlaybackFailed();

  void _onSharedText(String text) =>
      widget.folioController.handleSharedText(text);

  void _onWorkspaceSyncResult(List<AndroidWorkspaceSyncReport> reports) =>
      widget.folioController.handleWorkspaceSyncResult(reports);

  void _onPendingPickerResult(AndroidPendingPickerResult result) =>
      widget.folioController.handlePendingPickerResult(result);

  void _onFilesDropped(List<String> paths) {
    for (final path in paths) {
      widget.folioController.attachLocalFile(path);
    }
  }

  void _onWindowBoundsChanged(DesktopWindowBounds bounds) {
    unawaited(widget.folioController.persistWindowBounds(bounds));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_appResumed != resumed && mounted) {
      setState(() => _appResumed = resumed);
    }
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(widget.folioController.persistCurrentWindowBounds());
      // A phone may kill the app once it is in the background.
      unawaited(widget.folioController.flushPendingDraft());
    }
    // On desktop `inactive` fires on every focus loss (Alt-Tab), so pending deletes are
    // committed only when the app is really going away; a phone may be killed once paused.
    final mobile = Platform.isAndroid || Platform.isIOS;
    if (state == AppLifecycleState.detached ||
        (mobile && state == AppLifecycleState.paused)) {
      unawaited(widget.folioController.flushPendingDeletes());
    }
    // Back from the background: core ends streams that died meanwhile, and the
    // chats' live state is rechecked against core's run list.
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.folioController.onAppResumed());
    }
    // The process is going away without an exit request (Android activity destroyed).
    if (state == AppLifecycleState.detached) {
      unawaited(widget.folioController.shutdownEngine());
    }
  }

  /// Desktop window close: finish pending work and shut the engine down before exiting, so
  /// the WAL is checkpointed and running chats record their final state.
  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await widget.folioController.shutdownEngine();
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
  Widget build(BuildContext context) {
    return BistreRootAppShell(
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
}
