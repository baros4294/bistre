import 'dart:async';

import 'package:flutter/widgets.dart';

import 'app/bistre_app_bootstrap.dart';
import 'features/shell/controller/folio_controller.dart';
import 'features/shell/screen/folio_shell_screen.dart';
import 'l10n/bistre_localizations.dart';
import 'l10n/l10n_keys.g.dart';
import 'platform/android_host_contract.dart';
import 'platform/desktop_host.dart';
import 'platform/host_memory.dart';
import 'platform/target_platform.dart';
import 'platform/vault_key_host.dart';

export 'app/bistre_app_bootstrap.dart' show resolveBistreDataDir;

/// Default development and widget-test entrypoint.
///
/// Release and CI builds use the explicit platform entrypoints:
/// - Desktop (Linux / Windows / macOS): `lib/main_desktop.dart`
/// - Android: `lib/main_android.dart`
Future<void> main(List<String> args) async {
  if (kTargetIsAndroid) {
    registerAndroidVaultKeyHooks();
    IdleMemoryManager.instance.registerAndroidMaintenanceWaiter(
      BistreAndroidHostCallbacks.waitForDeferredMaintenance,
    );
  } else {
    registerDesktopHostHooks();
  }
  final handles = createBistreBootstrapControllers();

  scheduleBootstrapAfterFirstFrame(
    bootClock: handles.bootClock,
    onBootstrap: () {
      debugPrint(
        '[BISTRE_PERF] bootstrap_start_ms=${handles.bootClock.elapsedMilliseconds}',
      );
      final prewarm = kExcludeAndroidHost
          ? null
          : BistreAndroidHostCallbacks.takeBootstrapPrewarm();
      primePrewarmedAndroidVaultKey(prewarm?.vaultKey);
      unawaited(
        runBistreBootstrap(
          bootClock: handles.bootClock,
          l10nController: handles.l10nController,
          folioController: handles.folioController,
          prewarmedAndroidDir: prewarm?.dataDir,
          onAfterBootstrap: () {
            if (kTargetIsLinux) _syncTrayLabels(handles.l10nController);
          },
        ),
      );
    },
  );

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must not initialize before runApp',
  );

  runApp(
    BistreApp(
      l10nController: handles.l10nController,
      folioController: handles.folioController,
    ),
  );

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must remain uninitialized until SessionLifecycleController.bootstrap runs after runApp',
  );
}

/// Schedules startup bootstrap for tests and default dev runs.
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

  logFirstFrameAfterPaint(bootClock);

  if (!isAndroid) {
    runOnce();
  }

  return () {
    started = true;
    detach?.call();
    detach = null;
  };
}

void _syncTrayLabels(BistreLocalizationController l10n) => unawaited(
  BistreDesktopHost.setTrayLabels(
    open: l10n.t(L10nKey.trayOpen),
    quit: l10n.t(L10nKey.trayQuit),
  ),
);

/// Pure `WidgetsApp` root shell used by dev runs and widget tests.
class BistreApp extends StatelessWidget {
  const BistreApp({
    super.key,
    required this.l10nController,
    required this.folioController,
  });

  final BistreLocalizationController l10nController;
  final FolioController folioController;

  void _onHostPaste() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null || !ctx.mounted) return;
    Actions.maybeInvoke<PasteTextIntent>(
      ctx,
      const PasteTextIntent(SelectionChangedCause.keyboard),
    );
  }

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
    onLanguageChanged: () {
      if (kTargetIsDesktop) _syncTrayLabels(l10nController);
    },
    onAttachPlatformListeners: (ctrl) {
      void onBounds(DesktopWindowBounds bounds) =>
          unawaited(ctrl.persistWindowBounds(bounds));
      if (kTargetIsDesktop) {
        BistreDesktopHost.attachWindowBoundsListener(onBounds);
        BistreDesktopHost.attachHostPasteListener(_onHostPaste);
      }
      final detachAndroid = BistreAndroidHostCallbacks.attachAll(
        onSharedText: (t) => ctrl.hostHandoffController.handleSharedText(t),
        onWorkspaceSync: (r) =>
            ctrl.hostHandoffController.handleWorkspaceSyncResult(r),
        onPendingPicker: (r) =>
            ctrl.hostHandoffController.handlePendingPickerResult(r),
        ensureHandler: BistreDesktopHost.ensureChannelHandler,
      );
      return () {
        if (kTargetIsDesktop) {
          BistreDesktopHost.detachWindowBoundsListener(onBounds);
          BistreDesktopHost.detachHostPasteListener(_onHostPaste);
        }
        detachAndroid();
      };
    },
    onPostFirstFrame: (ctrl, isMounted) =>
        unawaited(_consumePendingHandoffsAfterDisplay(ctrl, isMounted)),
    home: FolioShellScreen(controller: folioController),
  );
}
