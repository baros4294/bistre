import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'app/bistre_app_bootstrap.dart';
import 'app/desktop_host_bootstrap.dart';
import 'app/desktop_self_test.dart';
import 'features/shell/controller/folio_controller.dart';
import 'features/shell/screen/folio_shell_screen.dart';
import 'l10n/bistre_localizations.dart';
import 'platform/desktop_host.dart';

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

  debugPrint(
    '[BISTRE_PERF] bootstrap_start_ms=${handles.bootClock.elapsedMilliseconds}',
  );
  void onAfterBootstrap() =>
      DesktopHostBootstrap.syncTrayLabels(handles.l10nController);
  if (!tryRunPrewarmedDesktopBootstrap(
    bootClock: handles.bootClock,
    folioController: handles.folioController,
    onAfterBootstrap: onAfterBootstrap,
  )) {
    unawaited(
      runBistreBootstrap(
        bootClock: handles.bootClock,
        l10nController: handles.l10nController,
        folioController: handles.folioController,
        onAfterBootstrap: onAfterBootstrap,
      ),
    );
  }

  runApp(
    BistreDesktopApp(
      l10nController: handles.l10nController,
      folioController: handles.folioController,
    ),
  );
}

/// Desktop root app widget wired exclusively to desktop host listeners and [FolioShellScreen].
class BistreDesktopApp extends StatelessWidget {
  const BistreDesktopApp({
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
    deferHostListenersUntilReady: true,
    onLanguageChanged: () =>
        DesktopHostBootstrap.syncTrayLabels(l10nController),
    onAttachPlatformListeners: DesktopHostBootstrap.attachHostListeners,
    onPostFirstFrame: (ctrl, isMounted) => unawaited(
      DesktopHostBootstrap.drainPendingLinuxHandoffs(ctrl, isMounted),
    ),
    home: FolioShellScreen(controller: folioController),
  );
}
