import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../app/listenable_selector.dart';
import '../../../bridge/bistre_engine.dart'
    show EngineAgentRun, EngineNode, EngineSearchHit;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/target_platform.dart';
import '../../chat/overlays/chat_overlays.dart';
import '../../chat/overlays/turn_rewind_overlay.dart';
import '../../studio/runs_dock_panel.dart';
import '../../subagents/subagent_live_drawer.dart';
import '../../subagents/subagent_overlay_coordinator.dart';
import '../chrome/command_palette.dart';
import '../chrome/global_search_modal.dart';
import '../chrome/inline_find_bar.dart';
import '../chrome/shortcuts_overlay.dart';
import '../chrome/thread_export_sheet.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_parts.dart';
import 'shell_layout_state.dart';
import 'shell_overlay_host.dart';

export '../../../app/listenable_selector.dart' show ListenableSelector;
export 'folio_toast_overlay_host.dart' show buildFolioToastOverlay;

/// Shared boot-state gate for the main shell and Quick Ask: mounts the lightweight
/// [DesktopBootShellScaffold] on desktop (warming Inter text and Skia caches on
/// Frame 1), a flat canvas on mobile, [BootFailedPage] on failure, and [readyBuilder]
/// when ready.
Widget buildBootStateGate(
  FolioController ctrl, {
  required WidgetBuilder readyBuilder,
  bool deferPostBoot = false,
  bool restoreMainWindowBounds = true,
}) => ListenableSelector<(BootState, String?, String?)>(
  listenable: ctrl.session,
  selector: () => ctrl.bootState == BootState.failed
      ? (BootState.failed, ctrl.lastDiagnosticKey, ctrl.lastDiagnosticDetail)
      : (ctrl.bootState, null, null),
  builder: (context, boot, _) => switch (boot.$1) {
    BootState.loading =>
      kTargetIsDesktop
          ? const DesktopBootShellScaffold()
          : ColoredBox(color: BistreTheme.of(context).bgCanvas),
    BootState.failed => BootFailedPage(
      diagnosticKey: boot.$2,
      diagnosticDetail: boot.$3,
      bootDataDir: ctrl.session.bootDataDir,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onRetry: () => unawaited(
        ctrl.lifecycleController.retryBootstrap(
          deferPostBoot: deferPostBoot,
          restoreMainWindowBounds: restoreMainWindowBounds,
        ),
      ),
    ),
    BootState.ready => readyBuilder(context),
  },
);

/// Lightweight `const` desktop shell scaffold rendered on Frame 1 while
/// `BootState.loading` so `assets/fonts/inter-variable.ttf` and Skia text
/// caches warm before `BootSnapshot` arrives with zero layout shift.
class DesktopBootShellScaffold extends StatelessWidget {
  const DesktopBootShellScaffold({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = context
        .getInheritedWidgetOfExactType<BistreLocalizations>()
        ?.notifier;
    final appTitle = l10n?.t(L10nKey.appTitle) ?? 'Bistre';
    final threadTitle = l10n?.t(L10nKey.shellThreadDefaultTitle) ?? 'New chat';
    final composerHint =
        l10n?.t(L10nKey.shellComposerMessageBistre) ??
        'Ask anything, @ to mention, / for actions';

    final body = ColoredBox(
      color: theme.bgCanvas,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showSidebar = constraints.maxWidth >= 840.0;
          final showComposer = constraints.maxHeight >= 200;
          final sidebarW = math.min(
            textScaledWidth(
              context,
              BistreSpacing.sidebarDefaultWidthFor(constraints.maxWidth),
            ),
            BistreSpacing.sidebarMaxWidth,
          );
          final mainArea = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: BistreSpacing.topBarHeight,
                ),
                child: Padding(
                  padding: BistreSpacing.xy(16, 8),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: InkText(
                      threadTitle,
                      role: InkTextRole.titleMedium,
                      singleLine: true,
                      softWrap: false,
                    ),
                  ),
                ),
              ),
              const FolioDivider(),
              const Expanded(child: SizedBox.shrink()),
              if (showComposer)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(24, 6, 24, 12),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: DecoratedBox(
                        decoration: bistreBox(
                          color: theme.bgElevated,
                          borderColor: theme.borderHairline,
                          radius: BistreRadius.sheet,
                        ),
                        child: Padding(
                          padding: const EdgeInsetsDirectional.fromSTEB(
                            16,
                            13,
                            16,
                            46,
                          ),
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: InkText(
                              composerHint,
                              color: theme.inkMuted,
                              singleLine: true,
                              softWrap: false,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
          if (!showSidebar) return mainArea;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: sidebarW,
                child: ColoredBox(
                  color: theme.bgSurface,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: BistreSpacing.topBarHeight,
                        ),
                        child: Padding(
                          padding: BistreSpacing.xy(16, 8),
                          child: Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: InkText(
                              appTitle,
                              role: InkTextRole.titleMedium,
                              singleLine: true,
                              softWrap: false,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SizedBox(
                width: 1,
                child: ColoredBox(color: theme.borderHairline),
              ),
              Expanded(child: mainArea),
            ],
          );
        },
      ),
    );
    if (Directionality.maybeOf(context) != null) return body;
    return Directionality(textDirection: TextDirection.ltr, child: body);
  }
}

/// Cross-platform chat modal overlay stack shared by desktop and Android shells.
List<Widget> buildSharedChatModalOverlays({
  required FolioController controller,
  required void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit,
  String globalSearchInitialQuery = '',
}) {
  final listenable = controller.stores.modal;
  bool reduce() => controller.reduceMotionOverride;
  return <Widget>[
    PaletteOverlayHost(
      listenable: listenable,
      isOpen: () => controller.prefs.globalSearchOpen,
      reduceMotionOverride: reduce,
      builder: (visible, onExitComplete) => GlobalSearchModal(
        controller: controller,
        initialQuery: globalSearchInitialQuery,
        visible: visible,
        onExitComplete: onExitComplete,
        onClose: controller.closeGlobalSearch,
        onSelectHit: onSelectGlobalSearchHit,
      ),
    ),
    ShellOverlayHost<String>(
      listenable: listenable,
      resolvePayload: () => controller.rewindMenuOpen
          ? (controller.rewindCheckpointId ?? '')
          : null,
      reduceMotionOverride: reduce,
      builder: (cpId, visible, onExitComplete) => FolioPresence(
        visible: visible,
        animateEntrance: false,
        onExitComplete: onExitComplete,
        reduceMotionOverride: controller.reduceMotionOverride,
        child: TurnRewindOverlay(
          controller: controller,
          checkpointId: cpId.isEmpty ? null : cpId,
          onClose: controller.closeRewindMenu,
        ),
      ),
    ),
    PaletteOverlayHost(
      listenable: listenable,
      isOpen: () => controller.pinnedPanelOpen,
      reduceMotionOverride: reduce,
      builder: (visible, onExitComplete) => PinnedRepliesModal(
        controller: controller,
        visible: visible,
        onExitComplete: onExitComplete,
        onClose: controller.closePinnedPanel,
      ),
    ),
    ShellOverlayHost<EngineNode>(
      listenable: listenable,
      resolvePayload: () => controller.inspectingTurnNode,
      reduceMotionOverride: reduce,
      builder: (node, visible, onExitComplete) => TurnDetailsModal(
        node: node,
        controller: controller,
        visible: visible,
        onExitComplete: onExitComplete,
        onClose: controller.closeTurnDetails,
      ),
    ),
    ShellOverlayHost<ComposerAttachment>(
      listenable: listenable,
      resolvePayload: () => controller.previewingAttachment,
      reduceMotionOverride: reduce,
      builder: (att, visible, onExitComplete) => Builder(
        builder: (ctx) => FolioPresence(
          visible: visible,
          animateEntrance: false,
          onExitComplete: onExitComplete,
          reduceMotionOverride: controller.reduceMotionOverride,
          child: _buildAttachmentViewerModal(
            controller,
            BistreLocalizations.of(ctx),
            att,
          ),
        ),
      ),
    ),
  ];
}

/// Leaf-scoped modal and drawer overlay layer for `FolioShellScreen`.
/// Every modal/drawer uses [ShellOverlayHost] or [PaletteOverlayHost] so exit
/// transitions settle smoothly (`100 ms`, `0 ms` under reduced motion).
Widget buildFolioModalOverlays({
  required FolioController controller,
  required bool canDockInspector,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
  required void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit,
  String globalSearchInitialQuery = '',
}) {
  final listenable = controller.stores.modal;
  bool reduce() => controller.reduceMotionOverride;
  ShellTrailingPanel trailing() => ShellLayoutSnapshot.resolve(
    controller: controller,
    isWide: false,
    canDockInspector: canDockInspector,
  ).trailingPanel;

  return Stack(
    fit: StackFit.expand,
    children: [
      PaletteOverlayHost(
        listenable: listenable,
        isOpen: () =>
            trailing() is ShellTrailingWorkbench && !trailing().isDocked,
        reduceMotionOverride: reduce,
        builder: (visible, onExitComplete) => FolioModalBackdrop(
          debugLabel: 'workbench_drawer',
          onDismiss: controller.closeWorkbench,
          visible: visible,
          onExitComplete: onExitComplete,
          reduceMotionOverride: controller.reduceMotionOverride,
          alignment: AlignmentDirectional.centerEnd,
          slideBeginOffset: const Offset(0.08, 0),
          child: RunsDockPanel(controller: controller),
        ),
      ),
      ShellOverlayHost<EngineAgentRun>(
        listenable: listenable,
        resolvePayload: () => switch (trailing()) {
          ShellTrailingSubagent(:final run, docked: false) => run,
          _ => null,
        },
        reduceMotionOverride: reduce,
        builder: (run, visible, onExitComplete) => SubagentLiveDrawer(
          key: ValueKey<String>(effectiveSubRunId(run)),
          controller: controller,
          run: run,
          visible: visible,
          onExitComplete: onExitComplete,
          onClose: controller.closeSubagentDrawer,
        ),
      ),
      Builder(
        builder: (ctx) => CommandPaletteHost(
          controller: controller,
          onTriggerFindInChat: onTriggerFindInChat,
          onTriggerSearch: onTriggerSearch,
          onToggleSidebar: onToggleSidebar,
          onTriggerExport: () => unawaited(
            pushBistreModal(
              ctx,
              (c) => ThreadExportSheet(controller: controller, onClose: c),
              reduceMotionOverride: controller.reduceMotionOverride,
            ),
          ),
        ),
      ),
      ...buildSharedChatModalOverlays(
        controller: controller,
        onSelectGlobalSearchHit: onSelectGlobalSearchHit,
        globalSearchInitialQuery: globalSearchInitialQuery,
      ),
      ShortcutsOverlayHost(
        controller: controller,
        onTriggerFindInChat: onTriggerFindInChat,
        onTriggerSearch: onTriggerSearch,
        onToggleSidebar: onToggleSidebar,
      ),
    ],
  );
}

Widget _buildAttachmentViewerModal(
  FolioController ctrl,
  BistreLocalizationController l10n,
  ComposerAttachment att,
) {
  final transfer = ctrl.threadTransferController;
  VoidCallback? when(bool ok, Future<void> Function() fn) =>
      ok ? () => unawaited(fn()) : null;
  final isAudio = att.mimeType.toLowerCase().startsWith('audio/');
  final canPlayVideo = !isAudio && transfer.canPlayOf(att);
  return AttachmentViewerModal(
    attachment: att,
    attachments: ctrl.previewingAttachments,
    initialIndex: ctrl.previewingAttachmentIndex,
    onSelectAttachment: transfer.selectPreviewAttachment,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onClose: ctrl.closeAttachmentPreview,
    audioSession: transfer.audioSession,
    onOpenFolder: when(
      transfer.canOpenFolderOf(att),
      () => transfer.openFolderOf(att),
    ),
    onOpenInApp: when(
      transfer.canOpenInAppOf(att),
      () => transfer.openInAppOf(att),
    ),
    onSaveCopy: when(
      transfer.canSaveCopyOf(att),
      () => transfer.saveCopyOf(att, l10n.t(L10nKey.viewerSaveCopy)),
    ),
    onCopyPicture: when(
      transfer.canCopyPictureOf(att),
      () => transfer.copyPictureOf(att),
    ),
    onPlay: when(canPlayVideo, () => transfer.playOf(att)),
    onStop: when(canPlayVideo, transfer.stopPlayback),
    onCopied: () => ctrl.showToast(L10nKey.toastCopied),
  );
}

/// Lazily allocates and disposes inline-find text and focus controllers.
final class LazyInlineFindController {
  TextEditingController? controller;
  FocusNode? focusNode;
  bool animateOnMount = false;

  bool get isActive => controller != null;

  TextEditingController ensure({bool animate = false}) {
    if (controller == null) animateOnMount = animate;
    focusNode ??= FocusNode(debugLabel: 'folio_inline_find');
    return controller ??= TextEditingController();
  }

  void clear() => controller?.clear();

  void requestFocus() => focusNode?.requestFocus();

  void dispose() {
    controller?.dispose();
    controller = null;
    focusNode?.dispose();
    focusNode = null;
    animateOnMount = false;
  }

  Widget? buildSlot({
    required double hPad,
    required FolioController ctrl,
    required VoidCallback onClose,
    required VoidCallback onOpenGlobalSearch,
    required VoidCallback onDismissed,
  }) {
    if (!ctrl.searchPanelOpen && !isActive) return null;
    return BistreSpacing.sym(hPad).pad(
      InlineFindBarHost(
        visible: ctrl.searchPanelOpen,
        initialVisible: animateOnMount ? false : null,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        controller: ctrl,
        textController: ensure(),
        focusNode: focusNode!,
        onClose: onClose,
        onOpenGlobalSearch: onOpenGlobalSearch,
        onDismissed: onDismissed,
      ),
    );
  }
}

/// Attaches shell listeners for the main shell, returning a single disposer callback.
VoidCallback attachShellHostListeners(
  FolioController ctrl,
  FocusNode composerFocus,
  bool Function() isMounted,
) {
  ctrl.session.onFocusComposerRequested = () {
    if (isMounted()) composerFocus.requestFocus();
  };
  return () {
    ctrl.session.onFocusComposerRequested = null;
  };
}
