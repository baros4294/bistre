import 'dart:async';

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, VoidCallback;
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineAgentRun;
import '../../../design/controls/resize_divider.dart'
    show ResizeDivider, ResizePaneSide;
import '../../../design/motion/sidebar_drawer_host.dart'
    show InteractiveSidebarController;
import '../../../design/overlays/popover_placement.dart'
    show AnchoredPopoverRegistry;
import '../../../design/theme/bistre_layout_tokens.dart' show bistreRow;
import '../../../l10n/l10n_keys.g.dart' show L10nKey;
import '../controller/folio_controller.dart';

/// Exhaustive primary surface displayed by the workspace shell.
enum ShellSurfaceMode { workspace, settings }

/// Exhaustive presentation mode for the leading sidebar.
sealed class ShellSidebarPresentation {
  const ShellSidebarPresentation();
}

final class ShellSidebarDocked extends ShellSidebarPresentation {
  const ShellSidebarDocked({required this.open});
  final bool open;
}

final class ShellSidebarMobileDrawer extends ShellSidebarPresentation {
  const ShellSidebarMobileDrawer({required this.gestureEnabled});
  final bool gestureEnabled;
}

/// Exhaustive trailing inspector panel state (unrepresentable dual panel).
sealed class ShellTrailingPanel {
  const ShellTrailingPanel();

  bool get isDocked => switch (this) {
    ShellTrailingNone() => false,
    ShellTrailingWorkbench(:final docked) => docked,
    ShellTrailingSubagent(:final docked) => docked,
  };

  bool get isModalOverlay => switch (this) {
    ShellTrailingNone() => false,
    ShellTrailingWorkbench(:final docked) => !docked,
    ShellTrailingSubagent(:final docked) => !docked,
  };
}

final class ShellTrailingNone extends ShellTrailingPanel {
  const ShellTrailingNone();
}

final class ShellTrailingWorkbench extends ShellTrailingPanel {
  const ShellTrailingWorkbench({required this.docked});
  final bool docked;
}

final class ShellTrailingSubagent extends ShellTrailingPanel {
  const ShellTrailingSubagent({required this.run, required this.docked});
  final EngineAgentRun run;
  final bool docked;
}

/// True when any shell modal overlay is open.
bool hasShellModalOverlayOpen(FolioController ctrl) =>
    ctrl.commandPaletteOpen ||
    ctrl.shortcutsOverlayOpen ||
    ctrl.prefs.globalSearchOpen ||
    ctrl.rewindMenuOpen ||
    ctrl.pinnedPanelOpen ||
    ctrl.inspectingTurnNode != null ||
    ctrl.previewingAttachment != null;

/// Pure-core immutable snapshot of shell layout, surface, and modal state.
class ShellLayoutSnapshot {
  const ShellLayoutSnapshot({
    required this.surface,
    required this.sidebar,
    required this.trailingPanel,
    required this.hasModalOverlay,
    required this.isWide,
    required this.canDockInspector,
    required this.reduceMotion,
  });

  factory ShellLayoutSnapshot.resolve({
    required FolioController controller,
    required bool isWide,
    required bool canDockInspector,
  }) {
    final settingsOpen = controller.settingsOpen;
    final subagent = controller.inspectedSubagentRun;
    final trailingPanel = settingsOpen
        ? const ShellTrailingNone()
        : subagent != null
        ? ShellTrailingSubagent(run: subagent, docked: canDockInspector)
        : controller.workbenchOpen
        ? ShellTrailingWorkbench(docked: canDockInspector)
        : const ShellTrailingNone();
    final hasModalOverlay =
        !settingsOpen &&
        (trailingPanel.isModalOverlay || hasShellModalOverlayOpen(controller));
    return ShellLayoutSnapshot(
      surface: settingsOpen
          ? ShellSurfaceMode.settings
          : ShellSurfaceMode.workspace,
      sidebar: isWide
          ? ShellSidebarDocked(open: controller.sidebarOpen)
          : ShellSidebarMobileDrawer(
              gestureEnabled: !settingsOpen && !hasModalOverlay,
            ),
      trailingPanel: trailingPanel,
      hasModalOverlay: hasModalOverlay,
      isWide: isWide,
      canDockInspector: canDockInspector,
      reduceMotion: controller.reduceMotionOverride,
    );
  }

  final ShellSurfaceMode surface;
  final ShellSidebarPresentation sidebar;
  final ShellTrailingPanel trailingPanel;
  final bool hasModalOverlay, isWide, canDockInspector, reduceMotion;

  bool get isSettingsOpen => surface == ShellSurfaceMode.settings;
  bool get excludeWorkspaceSubtree => isSettingsOpen || hasModalOverlay;
}

/// Exhaustive dismissal action produced by Back or Escape navigation.
enum ShellBackAction {
  exitApp,
  dismissPopover,
  settingsSubpage,
  closeSettings,
  dismissModal,
  closeSubagent,
  closeWorkbench,
  closeSearch,
  closeMobileDrawer,
  promptOrExit,
  noop,
}

/// Pure priority resolver for Android system Back navigation.
ShellBackAction resolveShellBackAction({
  required bool bootReady,
  required bool hasAnchoredPopover,
  required bool settingsOpen,
  required bool hasSettingsSubpage,
  required bool hasActiveModal,
  required bool subagentOpen,
  required bool workbenchOpen,
  required bool searchPanelOpen,
  required bool mobileDrawerOpen,
}) {
  if (!bootReady) return ShellBackAction.exitApp;
  if (hasAnchoredPopover) return ShellBackAction.dismissPopover;
  if (settingsOpen) {
    return hasSettingsSubpage
        ? ShellBackAction.settingsSubpage
        : ShellBackAction.closeSettings;
  }
  if (hasActiveModal) return ShellBackAction.dismissModal;
  if (subagentOpen) return ShellBackAction.closeSubagent;
  if (workbenchOpen) return ShellBackAction.closeWorkbench;
  if (searchPanelOpen) return ShellBackAction.closeSearch;
  if (mobileDrawerOpen) return ShellBackAction.closeMobileDrawer;
  return ShellBackAction.promptOrExit;
}

/// Pure priority resolver for keyboard Escape handling.
ShellBackAction resolveShellEscapeAction({
  required bool hasAnchoredPopover,
  required bool settingsOpen,
  required bool hasSettingsSubpage,
  required bool mobileDrawerOpen,
}) {
  if (hasAnchoredPopover) return ShellBackAction.dismissPopover;
  if (settingsOpen && hasSettingsSubpage) {
    return ShellBackAction.settingsSubpage;
  }
  if (!settingsOpen && mobileDrawerOpen) {
    return ShellBackAction.closeMobileDrawer;
  }
  return ShellBackAction.noop;
}

/// Pure-core split-pane width clamp resolving [customWidth] or [defaultWidth]
/// within `[minWidth, maxWidth]` (safe even when `maxWidth < minWidth`).
double resolveSplitPaneWidth({
  required double? customWidth,
  required double defaultWidth,
  required double minWidth,
  required double maxWidth,
}) {
  final lo = minWidth <= maxWidth ? minWidth : maxWidth;
  final hi = minWidth <= maxWidth ? maxWidth : minWidth;
  return (customWidth ?? defaultWidth).clamp(lo, hi);
}

/// Normalizes a resized pane width to `null` when snapped within `0.25 dp`
/// of [defaultWidth], preserving responsive default tracking.
double? normalizeSplitPaneWidth(double next, double defaultWidth) =>
    (next - defaultWidth).abs() < 0.25 ? null : next;

/// Single-source coordinator for adaptive sidebar drawer state and resizable
/// split-pane widths owned by [FolioShellScreen].
class ShellNavigationCoordinator {
  static const Duration _kBackExitWindow = Duration(seconds: 2);

  final InteractiveSidebarController mobileDrawer =
      InteractiveSidebarController();
  final ValueNotifier<double?> sidebarWidth = ValueNotifier<double?>(null);
  final ValueNotifier<double?> workbenchWidth = ValueNotifier<double?>(null);
  final ValueNotifier<double?> subagentWidth = ValueNotifier<double?>(null);

  bool _lastIsWide = true;
  bool _lastCanDockInspector = false;
  DateTime? _lastRootBackAt;

  bool get isWide => _lastIsWide;
  bool get canDockInspector => _lastCanDockInspector;

  void syncIsWide(bool isWide) {
    if (!_lastIsWide && isWide && mobileDrawer.isOpenOrOpening) {
      mobileDrawer.resetImmediate();
    }
    _lastIsWide = isWide;
  }

  void syncCanDockInspector(bool canDockInspector) =>
      _lastCanDockInspector = canDockInspector;

  ValueListenable<bool> sidebarOpenListenable(
    FolioController ctrl, {
    required bool isWide,
  }) => isWide ? ctrl.sidebarOpenNotifier : mobileDrawer.openNotifier;

  void toggleSidebar(FolioController ctrl, {bool? isWide}) {
    if (isWide ?? _lastIsWide) {
      ctrl.toggleSidebar();
      return;
    }
    ctrl.closeSettings();
    mobileDrawer.toggle();
  }

  void handleBack(
    FolioController ctrl, {
    bool? isWide,
    bool Function()? settingsBackHandler,
    VoidCallback? onCloseSearch,
    bool includeDesktopPanels = false,
  }) {
    final wide = isWide ?? _lastIsWide;
    final action = resolveShellBackAction(
      bootReady: ctrl.bootState == BootState.ready,
      hasAnchoredPopover: AnchoredPopoverRegistry.dismissTop(),
      settingsOpen: ctrl.settingsOpen,
      hasSettingsSubpage: false,
      hasActiveModal: hasShellModalOverlayOpen(ctrl),
      subagentOpen: includeDesktopPanels && ctrl.inspectedSubagentRun != null,
      workbenchOpen: includeDesktopPanels && ctrl.workbenchOpen,
      searchPanelOpen: includeDesktopPanels && ctrl.searchPanelOpen,
      mobileDrawerOpen: !wide && mobileDrawer.isOpenOrOpening,
    );
    if (action == ShellBackAction.exitApp) {
      unawaited(SystemNavigator.pop());
      return;
    }
    if (action == ShellBackAction.promptOrExit) {
      final now = DateTime.now();
      if (_lastRootBackAt != null &&
          now.difference(_lastRootBackAt!) <= _kBackExitWindow) {
        _lastRootBackAt = null;
        unawaited(SystemNavigator.pop());
        return;
      }
      _lastRootBackAt = now;
      ctrl.showToast(L10nKey.toastBackAgainToExit, duration: _kBackExitWindow);
      return;
    }
    _lastRootBackAt = null;
    switch (action) {
      case ShellBackAction.settingsSubpage || ShellBackAction.closeSettings:
        if (settingsBackHandler?.call() != true) ctrl.closeSettings();
      case ShellBackAction.dismissModal:
        ctrl.dismissActiveModal();
      case ShellBackAction.closeSubagent:
        ctrl.closeSubagentDrawer();
      case ShellBackAction.closeWorkbench:
        ctrl.closeWorkbench();
      case ShellBackAction.closeSearch:
        onCloseSearch?.call();
      case ShellBackAction.closeMobileDrawer:
        mobileDrawer.close();
      case ShellBackAction.dismissPopover ||
          ShellBackAction.noop ||
          ShellBackAction.exitApp ||
          ShellBackAction.promptOrExit:
        break;
    }
  }

  void dispose() {
    mobileDrawer.dispose();
    sidebarWidth.dispose();
    workbenchWidth.dispose();
    subagentWidth.dispose();
  }
}

/// Intent dispatched by global shell keyboard shortcuts.
class ShellIntent extends Intent {
  const ShellIntent(this.action);
  final String action;
}

/// Intent dispatched by chat-scoped keyboard shortcuts.
class ChatIntent extends Intent {
  const ChatIntent(this.action);
  final String action;
}

/// Unified split-pane container combining width resolution, [RepaintBoundary]
/// isolation, and a localized [ResizeDivider] for leading or trailing panes.
class ShellSplitPane extends StatelessWidget {
  const ShellSplitPane({
    super.key,
    required this.paneId,
    required this.widthNotifier,
    required this.defaultWidth,
    required this.minWidth,
    required this.maxWidth,
    required this.paneSide,
    required this.reduceMotionOverride,
    required this.semanticsLabel,
    required this.semanticsHint,
    required this.paneBuilder,
  });

  final String paneId, semanticsLabel, semanticsHint;
  final ValueNotifier<double?> widthNotifier;
  final double defaultWidth, minWidth, maxWidth;
  final ResizePaneSide paneSide;
  final bool reduceMotionOverride;
  final Widget Function(BuildContext context, double width) paneBuilder;

  Widget _divider(double w, double maxW) => RepaintBoundary(
    child: ResizeDivider(
      key: ValueKey<String>('shell.${paneId}_resize_divider'),
      width: w,
      defaultWidth: defaultWidth,
      minWidth: minWidth,
      maxWidth: maxW,
      paneSide: paneSide,
      reduceMotionOverride: reduceMotionOverride,
      semanticsLabel: semanticsLabel,
      semanticsHint: semanticsHint,
      onChanged: (n) =>
          widthNotifier.value = normalizeSplitPaneWidth(n, defaultWidth),
    ),
  );

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double?>(
    valueListenable: widthNotifier,
    builder: (ctx, customW, _) {
      final resolved = resolveSplitPaneWidth(
        customWidth: customW,
        defaultWidth: defaultWidth,
        minWidth: minWidth,
        maxWidth: maxWidth,
      );
      if (paneSide == ResizePaneSide.trailing) {
        return Stack(
          clipBehavior: Clip.none,
          children: [
            bistreRow([
              const SizedBox(width: 1),
              RepaintBoundary(child: paneBuilder(ctx, resolved)),
            ], crossAxisAlignment: CrossAxisAlignment.stretch),
            PositionedDirectional(
              start: 0,
              top: 0,
              bottom: 0,
              child: _divider(resolved, maxWidth),
            ),
          ],
        );
      }
      final pane = RepaintBoundary(child: paneBuilder(ctx, resolved));
      return LayoutBuilder(
        builder: (_, c) {
          final maxFit = c.hasBoundedWidth
              ? (c.maxWidth > 1.0 ? c.maxWidth - 1.0 : 0.0)
              : maxWidth;
          final fitW = resolved < maxFit ? resolved : maxFit;
          return bistreRow([
            SizedBox(width: fitW, child: pane),
            _divider(fitW, maxWidth < maxFit ? maxWidth : maxFit),
          ], crossAxisAlignment: CrossAxisAlignment.stretch);
        },
      );
    },
  );
}
