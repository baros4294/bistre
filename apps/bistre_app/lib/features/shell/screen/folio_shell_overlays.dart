import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/listenable_selector.dart';
import '../../../bridge/bistre_engine.dart' show EngineSearchHit;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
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

export '../../../app/listenable_selector.dart' show ListenableSelector;
export 'folio_toast_overlay_host.dart' show buildFolioToastOverlay;

/// Shared boot-state gate for the main shell and Quick Ask: renders a blank
/// canvas while loading, [BootFailedPage] on failure, and [readyBuilder] when ready.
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
    BootState.loading => ColoredBox(color: BistreTheme.of(context).bgCanvas),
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

/// Leaf-scoped modal and drawer overlay layer for `FolioShellScreen`.
Widget buildFolioModalOverlays({
  required FolioController controller,
  required bool canDockInspector,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
  required void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit,
  String globalSearchInitialQuery = '',
}) => Stack(
  fit: StackFit.expand,
  children: [
    ListenableSelector<Object>(
      listenable: controller.stores.modal,
      selector: () => (
        controller.settingsOpen,
        controller.workbenchOpen,
        controller.inspectedSubagentRun,
        controller.commandPaletteOpen,
        controller.prefs.globalSearchOpen,
        controller.rewindMenuOpen,
        controller.rewindCheckpointId,
        controller.pinnedPanelOpen,
        controller.inspectingTurnNode,
        controller.previewingAttachment,
        controller.previewingAttachments.length,
        controller.previewingAttachmentIndex,
        controller.reduceMotionOverride,
      ),
      builder: (context, _, _) => Stack(
        fit: StackFit.expand,
        children: [
          ..._buildNavigationOverlays(
            context,
            controller,
            canDockInspector: canDockInspector,
            onTriggerFindInChat: onTriggerFindInChat,
            onTriggerSearch: onTriggerSearch,
            onToggleSidebar: onToggleSidebar,
            onSelectGlobalSearchHit: onSelectGlobalSearchHit,
            globalSearchInitialQuery: globalSearchInitialQuery,
          ),
          if (controller.pinnedPanelOpen)
            PinnedRepliesModal(
              controller: controller,
              onClose: controller.closePinnedPanel,
            ),
          ...buildFolioDetailOverlays(
            controller,
            BistreLocalizations.of(context),
          ),
        ],
      ),
    ),
    ShortcutsOverlayHost(
      controller: controller,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
    ),
  ],
);

List<Widget> _buildNavigationOverlays(
  BuildContext context,
  FolioController ctrl, {
  required bool canDockInspector,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required VoidCallback onToggleSidebar,
  required void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit,
  required String globalSearchInitialQuery,
}) {
  final trailing = ShellLayoutSnapshot.resolve(
    controller: ctrl,
    isWide: false,
    canDockInspector: canDockInspector,
  ).trailingPanel;
  return <Widget>[
    if (trailing case ShellTrailingWorkbench(docked: false))
      FolioModalBackdrop(
        debugLabel: 'workbench_drawer',
        onDismiss: ctrl.closeWorkbench,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        alignment: AlignmentDirectional.centerEnd,
        slideBeginOffset: const Offset(0.08, 0),
        child: ListenableBuilder(
          listenable: Listenable.merge([
            ctrl.session,
            ctrl.threadStore,
            ctrl.prefs,
          ]),
          builder: (_, _) => RunsDockPanel(controller: ctrl),
        ),
      )
    else if (trailing case ShellTrailingSubagent(:final run, docked: false))
      SubagentLiveDrawer(
        key: ValueKey<String>(effectiveSubRunId(run)),
        controller: ctrl,
        run: run,
        onClose: ctrl.closeSubagentDrawer,
        onOpenConflict: (liveRun) => unawaited(
          SubagentOverlayCoordinator.openConflictSheet(context, liveRun),
        ),
      ),
    CommandPaletteHost(
      controller: ctrl,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
      onTriggerExport: () => unawaited(
        pushBistreModal(
          context,
          (c) => ThreadExportSheet(controller: ctrl, onClose: c),
          reduceMotionOverride: ctrl.reduceMotionOverride,
        ),
      ),
    ),
    if (ctrl.prefs.globalSearchOpen)
      GlobalSearchModal(
        controller: ctrl,
        initialQuery: globalSearchInitialQuery,
        onClose: ctrl.closeGlobalSearch,
        onSelectHit: onSelectGlobalSearchHit,
      ),
    if (ctrl.rewindMenuOpen)
      TurnRewindOverlay(
        controller: ctrl,
        checkpointId: ctrl.rewindCheckpointId,
        onClose: ctrl.closeRewindMenu,
      ),
  ];
}

/// Turn Details and Attachment Viewer modal overlays hosted by `FolioShellScreen`.
List<Widget> buildFolioDetailOverlays(
  FolioController ctrl,
  BistreLocalizationController l10n,
) => <Widget>[
  if (ctrl.inspectingTurnNode case final inspected?)
    TurnDetailsModal(
      node: inspected,
      controller: ctrl,
      onClose: ctrl.closeTurnDetails,
    ),
  if (ctrl.previewingAttachment case final att?)
    _buildAttachmentViewerModal(ctrl, l10n, att),
];

Widget _buildAttachmentViewerModal(
  FolioController ctrl,
  BistreLocalizationController l10n,
  ComposerAttachment att,
) {
  final transfer = ctrl.threadTransferController;
  VoidCallback? when(bool ok, Future<void> Function() fn) =>
      ok ? () => unawaited(fn()) : null;
  final canPlay = transfer.canPlayOf(att);
  return AttachmentViewerModal(
    attachment: att,
    attachments: ctrl.previewingAttachments,
    initialIndex: ctrl.previewingAttachmentIndex,
    onSelectAttachment: transfer.selectPreviewAttachment,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onClose: ctrl.closeAttachmentPreview,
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
    onPlay: when(canPlay, () => transfer.playOf(att)),
    onStop: when(canPlay, transfer.stopPlayback),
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
