import 'dart:async';

import 'package:flutter/widgets.dart';

import 'app/bistre_app_bootstrap.dart';
import 'app/bistre_root_app_shell.dart';
import 'features/shell/controller/folio_controller.dart';
import 'features/shell/screen/folio_mobile_shell_screen.dart';
import 'l10n/bistre_localizations.dart';
import 'platform/android_host_contract.dart';
import 'platform/host_bridge.dart';
import 'platform/host_memory.dart';
import 'platform/vault_key_host.dart';

/// Explicit compile-time entrypoint for Android builds.
///
/// Built with `flutter build apk -t lib/main_android.dart`.
/// Excludes desktop-only feature trees (`features/shell/chrome` desktop palettes,
/// `features/studio`) and `platform/desktop_host.dart` from the Android AOT
/// snapshot while sharing unified `SettingsWorkspace` and isolating Frame 1
/// paint from controller allocation, native library loading, and vault IPC.
Future<void> main(List<String> args) async {
  final bootClock = initBistreFlutterBinding();
  registerAndroidVaultKeyHooks();
  registerAndroidAlertHooks();

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must not initialize before runApp',
  );

  runApp(BistreAndroidBootGate(bootClock: bootClock));

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must remain uninitialized until SessionLifecycleController.bootstrap runs after runApp',
  );
}

/// Minimal Frame 1 `ColoredBox` boot gate for Android that defers constructing
/// [FolioController] and [BistreLocalizationController] until `onFlutterUiDisplayed` fires.
class BistreAndroidBootGate extends StatefulWidget {
  const BistreAndroidBootGate({
    super.key,
    required this.bootClock,
    @visibleForTesting this.createControllers,
    @visibleForTesting this.onStartBootstrap,
    @visibleForTesting this.ensureChannelHandler,
  });

  final Stopwatch bootClock;
  final BistreBootstrapHandles Function(Stopwatch bootClock)? createControllers;
  final void Function(
    BistreBootstrapHandles handles,
    AndroidBootstrapPrewarm? prewarm,
  )?
  onStartBootstrap;
  final VoidCallback? ensureChannelHandler;

  @override
  State<BistreAndroidBootGate> createState() => _BistreAndroidBootGateState();
}

class _BistreAndroidBootGateState extends State<BistreAndroidBootGate>
    with WidgetsBindingObserver {
  BistreBootstrapHandles? _handles;
  VoidCallback? _cancelSchedule;
  bool _observingBinding = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _observingBinding = true;
    _cancelSchedule = scheduleAndroidBootstrapAfterFirstFrame(
      bootClock: widget.bootClock,
      ensureChannelHandler: widget.ensureChannelHandler,
      onBootstrap: _onFlutterUiDisplayed,
    );
  }

  Future<void> _consumePendingHandoffsAfterReady(FolioController ctrl) async {
    final xs = await BistreHostBridge.consumePendingHandoffs();
    if (!mounted || xs.isEmpty) return;
    var hasFolder = false;
    for (final h in xs) {
      if (h.kind == HostHandoffKind.pickerResult &&
          h.pickerKind == AndroidPickerKind.folder) {
        hasFolder = true;
      }
      ctrl.hostHandoffController.enqueueHostHandoff(h);
    }
    if (hasFolder && !ctrl.session.workspaceConfigHydrated) {
      unawaited(
        ctrl.lifecycleController.ensureSecondaryPostBootMetadataLoaded(),
      );
    }
  }

  void _onFlutterUiDisplayed() {
    if (!mounted || _handles != null) return;
    if (_observingBinding) {
      _observingBinding = false;
      WidgetsBinding.instance.removeObserver(this);
    }
    IdleMemoryManager.instance.registerAndroidMaintenanceWaiter(
      BistreAndroidHostCallbacks.waitForDeferredMaintenance,
    );
    final handles =
        widget.createControllers?.call(widget.bootClock) ??
        createBistreBootstrapControllers(bootClock: widget.bootClock);
    debugPrint(
      '[BISTRE_PERF] bootstrap_start_ms=${handles.bootClock.elapsedMilliseconds}',
    );
    final prewarm = BistreAndroidHostCallbacks.takeBootstrapPrewarm();
    if (widget.onStartBootstrap case final customStart?) {
      customStart(handles, prewarm);
    } else {
      primePrewarmedAndroidVaultKey(prewarm?.vaultKey);
      unawaited(
        runBistreBootstrap(
          bootClock: handles.bootClock,
          l10nController: handles.l10nController,
          folioController: handles.folioController,
          prewarmedAndroidDir: prewarm?.dataDir,
          onAfterBootstrap: () {
            if (!mounted) return;
            unawaited(
              _consumePendingHandoffsAfterReady(handles.folioController),
            );
          },
        ),
      );
    }
    setState(() => _handles = handles);
  }

  @override
  void didChangePlatformBrightness() {
    if (_handles == null && mounted) setState(() {});
  }

  @override
  void dispose() {
    _cancelSchedule?.call();
    _cancelSchedule = null;
    if (_observingBinding) {
      _observingBinding = false;
      WidgetsBinding.instance.removeObserver(this);
    }
    _handles?.folioController.dispose();
    _handles?.l10nController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final handles = _handles;
    if (handles == null) {
      final isDark =
          WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark;
      return buildBootCanvas(isDark: isDark);
    }
    return BistreAndroidApp(
      l10nController: handles.l10nController,
      folioController: handles.folioController,
    );
  }
}

/// Waits for `MainActivity.onFlutterUiDisplayed` before kicking off Android FFI
/// bootstrap so Frame 1 presents cleanly on the merged Platform/UI thread.
VoidCallback scheduleAndroidBootstrapAfterFirstFrame({
  required VoidCallback onBootstrap,
  Stopwatch? bootClock,
  VoidCallback? ensureChannelHandler,
}) {
  var started = false;
  VoidCallback? detach;

  void runOnce() {
    if (started) return;
    started = true;
    detach?.call();
    detach = null;
    onBootstrap();
  }

  detach = BistreAndroidHostCallbacks.attachAll(
    onFlutterUiDisplayed: runOnce,
    ensureHandler:
        ensureChannelHandler ?? BistreHostBridge.ensureChannelHandler,
  );
  logFirstFrameAfterPaint(bootClock);

  return () {
    started = true;
    detach?.call();
    detach = null;
  };
}

/// Android root app widget wired exclusively to Android host callbacks and [FolioMobileShellScreen].
class BistreAndroidApp extends StatelessWidget {
  const BistreAndroidApp({
    super.key,
    required this.l10nController,
    required this.folioController,
  });

  final BistreLocalizationController l10nController;
  final FolioController folioController;

  @override
  Widget build(BuildContext context) => BistreAppShellHost(
    l10nController: l10nController,
    folioController: folioController,
    syncAndroidSystemUi: true,
    onAttachPlatformListeners: (ctrl) => BistreAndroidHostCallbacks.attachAll(
      onSharedText: (t) => ctrl.hostHandoffController.handleSharedText(t),
      onOpenThread: (h) => ctrl.hostHandoffController.handleOpenThread(
        h.threadId,
        handoffId: h.id.isEmpty ? null : h.id,
      ),
      onWorkspaceSync: (r) =>
          ctrl.hostHandoffController.handleWorkspaceSyncResult(r),
      onPendingPicker: (r) =>
          ctrl.hostHandoffController.handlePendingPickerResult(r),
      ensureHandler: BistreHostBridge.ensureChannelHandler,
    ),
    home: FolioMobileShellScreen(controller: folioController),
  );
}
