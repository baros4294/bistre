import 'dart:async';

import 'package:flutter/widgets.dart';

import 'app/bistre_app_bootstrap.dart';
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
/// Excludes desktop-only feature trees (`features/shell/chrome`,
/// `features/settings/shell`, `features/settings/agent`, `features/studio`) and
/// `platform/desktop_host.dart` from the Android AOT snapshot while preserving
/// `MainActivity.onFlutterUiDisplayed` boot sequencing, vault key prewarm, and
/// Android SAF/handoff flows.
Future<void> main(List<String> args) async {
  registerAndroidVaultKeyHooks();
  IdleMemoryManager.instance.registerAndroidMaintenanceWaiter(
    BistreAndroidHostCallbacks.waitForDeferredMaintenance,
  );
  final handles = createBistreBootstrapControllers();

  scheduleAndroidBootstrapAfterFirstFrame(
    bootClock: handles.bootClock,
    onBootstrap: () {
      debugPrint(
        '[BISTRE_PERF] bootstrap_start_ms=${handles.bootClock.elapsedMilliseconds}',
      );
      final prewarm = BistreAndroidHostCallbacks.takeBootstrapPrewarm();
      primePrewarmedAndroidVaultKey(prewarm?.vaultKey);
      unawaited(
        runBistreBootstrap(
          bootClock: handles.bootClock,
          l10nController: handles.l10nController,
          folioController: handles.folioController,
          prewarmedAndroidDir: prewarm?.dataDir,
        ),
      );
    },
  );

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must not initialize before runApp',
  );

  runApp(
    BistreAndroidApp(
      l10nController: handles.l10nController,
      folioController: handles.folioController,
    ),
  );

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must remain uninitialized until SessionLifecycleController.bootstrap runs after runApp',
  );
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

  Future<void> _consumePendingHandoffsAfterDisplay(
    FolioController ctrl,
    bool Function() isMounted,
  ) async {
    await BistreAndroidHostCallbacks.waitForFirstFrameDisplayed();
    if (!isMounted()) return;
    final xs = await BistreAndroidHostCallbacks.consumePendingHandoffs();
    if (isMounted()) xs.forEach(ctrl.hostHandoffController.enqueueHostHandoff);
  }

  @override
  Widget build(BuildContext context) => BistreAppShellHost(
    l10nController: l10nController,
    folioController: folioController,
    syncAndroidSystemUi: true,
    onAttachPlatformListeners: (ctrl) => BistreAndroidHostCallbacks.attachAll(
      onSharedText: (t) => ctrl.hostHandoffController.handleSharedText(t),
      onWorkspaceSync: (r) =>
          ctrl.hostHandoffController.handleWorkspaceSyncResult(r),
      onPendingPicker: (r) =>
          ctrl.hostHandoffController.handlePendingPickerResult(r),
      ensureHandler: BistreHostBridge.ensureChannelHandler,
    ),
    onPostFirstFrame: (ctrl, isMounted) =>
        unawaited(_consumePendingHandoffsAfterDisplay(ctrl, isMounted)),
    home: FolioMobileShellScreen(controller: folioController),
  );
}
