import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'app/bistre_app_bootstrap.dart';
import 'app/desktop_self_test.dart';
import 'features/shell/controller/folio_controller.dart';
import 'features/shell/screen/folio_shell_screen.dart';
import 'l10n/bistre_localizations.dart';
import 'l10n/l10n_keys.g.dart';
import 'platform/desktop_host.dart';
import 'platform/target_platform.dart';

/// Explicit compile-time entrypoint for desktop builds (Linux, Windows, macOS).
///
/// Built with `flutter build <linux|windows|macos> -t lib/main_desktop.dart`.
/// Excludes Android-only host bridges (`android_host_contract.dart`,
/// `vault_key_host.dart`, and Android prewarm paths) from the desktop AOT graph.
Future<void> main(List<String> args) async {
  if (isSelfTestRequested(args)) {
    final code = await runDesktopSelfTestEntrypoint(args);
    exit(code);
  }
  registerDesktopHostHooks();
  final handles = createBistreBootstrapControllers();
  logFirstFrameAfterPaint(handles.bootClock);

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must not initialize before runApp',
  );

  runApp(
    BistreDesktopApp(
      l10nController: handles.l10nController,
      folioController: handles.folioController,
    ),
  );

  assertNativeBridgeNotInitialized(
    'BistreNativeBridge must remain uninitialized until SessionLifecycleController.bootstrap runs after runApp',
  );

  scheduleDesktopBootstrapAfterRunApp(() {
    debugPrint(
      '[BISTRE_PERF] bootstrap_start_ms=${handles.bootClock.elapsedMilliseconds}',
    );
    unawaited(
      runBistreBootstrap(
        bootClock: handles.bootClock,
        l10nController: handles.l10nController,
        folioController: handles.folioController,
        onAfterBootstrap: () {
          if (kTargetIsLinux) _syncTrayLabels(handles.l10nController);
        },
      ),
    );
  });
}

/// Schedules desktop FFI bootstrap on the next microtask after synchronous `runApp` returns.
void scheduleDesktopBootstrapAfterRunApp(VoidCallback onBootstrap) {
  scheduleMicrotask(onBootstrap);
}

void _syncTrayLabels(BistreLocalizationController l10n) => unawaited(
  BistreDesktopHost.setTrayLabels(
    open: l10n.t(L10nKey.trayOpen),
    quit: l10n.t(L10nKey.trayQuit),
  ),
);

/// Desktop root app widget wired exclusively to desktop host listeners and [FolioShellScreen].
class BistreDesktopApp extends StatelessWidget {
  const BistreDesktopApp({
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

  @override
  Widget build(BuildContext context) => BistreAppShellHost(
    l10nController: l10nController,
    folioController: folioController,
    onLanguageChanged: () => _syncTrayLabels(l10nController),
    onAttachPlatformListeners: (ctrl) {
      void onBounds(DesktopWindowBounds bounds) =>
          unawaited(ctrl.persistWindowBounds(bounds));
      BistreDesktopHost.attachWindowBoundsListener(onBounds);
      BistreDesktopHost.attachHostPasteListener(_onHostPaste);
      return () {
        BistreDesktopHost.detachWindowBoundsListener(onBounds);
        BistreDesktopHost.detachHostPasteListener(_onHostPaste);
      };
    },
    home: FolioShellScreen(controller: folioController),
  );
}
