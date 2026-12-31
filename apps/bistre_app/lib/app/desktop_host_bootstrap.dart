import 'dart:async';

import 'package:flutter/widgets.dart';

import '../features/shell/controller/folio_controller.dart';
import '../l10n/bistre_localizations.dart';
import '../l10n/l10n_keys.g.dart';
import '../platform/desktop_host.dart';
import '../platform/host_bridge.dart';
import '../platform/host_handoff_models.dart';
import '../platform/target_platform.dart';

/// Shared desktop host bootstrap hooks owned jointly by `main_desktop.dart` and `main.dart`.
///
/// Keeps release desktop builds isolated from Android host bridges while ensuring
/// Windows boot/language tray sync, Linux post-first-frame handoff draining, and
/// desktop window/paste listeners never diverge across entrypoints.
class DesktopHostBootstrap {
  const DesktopHostBootstrap._();

  /// Syncs localized Windows tray menu labels after bootstrap or language change.
  static void syncTrayLabels(
    BistreLocalizationController l10n, {
    @visibleForTesting bool? isWindowsOverride,
    @visibleForTesting
    Future<void> Function({required String open, required String quit})?
    setTrayLabels,
  }) {
    if (!(isWindowsOverride ?? kTargetIsWindows)) return;
    final apply = setTrayLabels ?? BistreDesktopHost.setTrayLabels;
    unawaited(
      apply(open: l10n.t(L10nKey.trayOpen), quit: l10n.t(L10nKey.trayQuit)),
    );
  }

  /// Drains queued Linux startup handoffs after the first frame and routes them
  /// through [HostHandoffController].
  static Future<void> drainPendingLinuxHandoffs(
    FolioController ctrl,
    bool Function() isMounted, {
    @visibleForTesting bool? isLinuxOverride,
    @visibleForTesting
    Future<List<HostHandoff>> Function()? consumePendingHandoffs,
  }) async {
    if (!(isLinuxOverride ?? kTargetIsLinux) || !isMounted()) return;
    final consume =
        consumePendingHandoffs ?? BistreHostBridge.consumePendingHandoffs;
    final handoffs = await consume();
    if (!isMounted() || handoffs.isEmpty) return;
    for (final handoff in handoffs) {
      ctrl.hostHandoffController.enqueueHostHandoff(handoff);
    }
  }

  static void _onHostPaste() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null || !ctx.mounted) return;
    Actions.maybeInvoke<PasteTextIntent>(
      ctx,
      const PasteTextIntent(SelectionChangedCause.keyboard),
    );
  }

  /// Attaches desktop window-bounds and host-paste listeners and returns a detach handle.
  static VoidCallback attachHostListeners(
    FolioController ctrl, {
    @visibleForTesting bool? isDesktopOverride,
  }) {
    if (!(isDesktopOverride ?? kTargetIsDesktop)) return () {};
    void onBounds(DesktopWindowBounds bounds) =>
        unawaited(ctrl.persistWindowBounds(bounds));
    BistreDesktopHost.attachWindowBoundsListener(onBounds);
    BistreDesktopHost.attachHostPasteListener(_onHostPaste);
    return () {
      BistreDesktopHost.detachWindowBoundsListener(onBounds);
      BistreDesktopHost.detachHostPasteListener(_onHostPaste);
    };
  }
}
