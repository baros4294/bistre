import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart' show EngineSearchHit;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/overlays/chat_overlays.dart';
import '../../chat/overlays/session_tree_overlay.dart';
import '../../chat/overlays/turn_rewind_overlay.dart';
import '../../settings/shell/settings_helpers.dart' show rebindListenable;
import '../../studio/chat_inspector_drawer.dart';
import '../../studio/runs_dock_panel.dart';
import '../chrome/command_palette.dart';
import '../chrome/global_search_modal.dart';
import '../chrome/inline_editor_dialog.dart';
import '../chrome/tab_switcher_modal.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_parts.dart';

/// Shared boot-state gate used by both the main shell and Quick Ask.
Widget buildFolioBootGate(FolioController ctrl, WidgetBuilder readyBuilder) =>
    ListenableSelector<(BootState, String?)>(
      listenable: ctrl.session,
      selector: () => (
        ctrl.bootState,
        ctrl.bootState == BootState.failed ? ctrl.lastDiagnosticKey : null,
      ),
      builder: (context, boot, _) => switch (boot.$1) {
        BootState.loading => ColoredBox(
          color: BistreTheme.of(context).bgCanvas,
        ),
        BootState.failed => BootFailedPage(
          diagnosticKey: boot.$2,
          diagnosticDetail: ctrl.lastDiagnosticDetail,
          bootDataDir: ctrl.session.bootDataDir,
          onRetry: () => unawaited(ctrl.retryBootstrap()),
        ),
        BootState.ready => readyBuilder(context),
      },
    );

/// True when any shell modal overlay (palette, switcher, session tree, rewind, pins, or previews) is open.
bool hasFolioModalOverlayOpen(FolioController ctrl) =>
    ctrl.commandPaletteOpen ||
    ctrl.globalSearchOpen ||
    ctrl.tabSwitcherOpen ||
    ctrl.sessionTreeOpen ||
    ctrl.rewindMenuOpen ||
    ctrl.pinnedPanelOpen ||
    ctrl.inspectingTurnNode != null ||
    ctrl.previewingAttachment != null;

/// Leaf-scoped listener that rebuilds only when [selector] yields a different value.
class ListenableSelector<T> extends StatefulWidget {
  const ListenableSelector({
    super.key,
    required this.listenable,
    required this.selector,
    required this.builder,
    this.child,
  });

  final Listenable listenable;
  final T Function() selector;
  final Widget Function(BuildContext context, T value, Widget? child) builder;
  final Widget? child;

  @override
  State<ListenableSelector<T>> createState() => _ListenableSelectorState<T>();
}

class _ListenableSelectorState<T> extends State<ListenableSelector<T>> {
  late T _value = widget.selector();

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant ListenableSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    rebindListenable(oldWidget.listenable, widget.listenable, _onChanged);
    _value = widget.selector();
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    final next = widget.selector();
    if (next == _value) return;
    setState(() => _value = next);
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _value, widget.child);
}

/// Leaf-scoped modal and drawer overlay layer for `FolioShellScreen`.
Widget buildFolioModalOverlays({
  required FolioController controller,
  required bool isWide,
  required bool canDockInspector,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit,
  String globalSearchInitialQuery = '',
}) => ListenableSelector<Object>(
  listenable: controller,
  selector: () => (
    controller.settingsOpen,
    controller.projectEditorOpen,
    controller.editingProjectId,
    controller.assistantEditorOpen,
    controller.editingAssistantId,
    controller.inspectorOpen,
    controller.studioPaneOpen,
    controller.commandPaletteOpen,
    controller.globalSearchOpen,
    controller.tabSwitcherOpen,
    controller.sessionTreeOpen,
    controller.sessionTreePromptsOnly,
    controller.rewindMenuOpen,
    controller.rewindCheckpointId,
    controller.pinnedPanelOpen,
    controller.inspectingTurnNode,
    controller.previewingAttachment,
    controller.reduceMotionOverride,
  ),
  builder: (context, _, _) {
    final overlays = <Widget>[
      ..._buildNavigationOverlays(
        controller: controller,
        isWide: isWide,
        canDockInspector: canDockInspector,
        onTriggerFindInChat: onTriggerFindInChat,
        onTriggerSearch: onTriggerSearch,
        onSelectGlobalSearchHit: onSelectGlobalSearchHit,
        globalSearchInitialQuery: globalSearchInitialQuery,
      ),
      ..._buildDetailOverlays(controller, BistreLocalizations.of(context)),
    ];
    if (overlays.isEmpty) return const SizedBox.shrink();
    return Stack(fit: StackFit.expand, children: overlays);
  },
);

List<Widget> _buildNavigationOverlays({
  required FolioController controller,
  required bool isWide,
  required bool canDockInspector,
  required VoidCallback onTriggerFindInChat,
  required VoidCallback onTriggerSearch,
  required void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit,
  required String globalSearchInitialQuery,
}) {
  Widget backdrop(VoidCallback onDismiss, Widget child) => FolioModalBackdrop(
    onDismiss: onDismiss,
    reduceMotionOverride: controller.reduceMotionOverride,
    alignment: AlignmentDirectional.centerEnd,
    child: ListenableBuilder(listenable: controller, builder: (_, _) => child),
  );
  return <Widget>[
    if (!controller.settingsOpen &&
        !canDockInspector &&
        controller.inspectorOpen)
      backdrop(
        controller.toggleInspector,
        ChatInspectorDrawer(controller: controller),
      ),
    if (!controller.settingsOpen &&
        !canDockInspector &&
        controller.studioPaneOpen)
      backdrop(
        controller.toggleStudioPane,
        RunsDockPanel(controller: controller),
      ),
    if (controller.commandPaletteOpen)
      CommandPalette(
        controller: controller,
        onTriggerFindInChat: onTriggerFindInChat,
        onTriggerSearch: onTriggerSearch,
      ),
    if (controller.globalSearchOpen)
      GlobalSearchModal(
        controller: controller,
        initialQuery: globalSearchInitialQuery,
        onClose: controller.closeGlobalSearch,
        onSelectHit: onSelectGlobalSearchHit,
      ),
    if (controller.tabSwitcherOpen)
      TabSwitcherModal(
        controller: controller,
        isWide: isWide,
        onClose: controller.closeTabSwitcher,
      ),
    if (controller.sessionTreeOpen)
      SessionTreeOverlay(
        controller: controller,
        onlyUserPrompts: controller.sessionTreePromptsOnly,
        onClose: controller.closeSessionTree,
      ),
    if (controller.rewindMenuOpen)
      TurnRewindOverlay(
        controller: controller,
        checkpointId: controller.rewindCheckpointId,
        onClose: controller.closeRewindMenu,
      ),
  ];
}

List<Widget> _buildDetailOverlays(
  FolioController controller,
  BistreLocalizationController l10n,
) => <Widget>[
  if (controller.pinnedPanelOpen)
    PinnedRepliesModal(
      controller: controller,
      onClose: controller.closePinnedPanel,
    ),
  if (controller.projectEditorOpen)
    InlineProjectEditorModal(
      key: ValueKey('project_editor_${controller.editingProjectId}'),
      controller: controller,
    ),
  if (controller.assistantEditorOpen)
    InlineAssistantEditorModal(
      key: ValueKey('assistant_editor_${controller.editingAssistantId}'),
      controller: controller,
    ),
  ...buildFolioDetailOverlays(controller, l10n),
];

/// Shared Turn Details and Attachment Viewer modal overlays hosted by both
/// `FolioShellScreen` and `QuickAskScreen`.
List<Widget> buildFolioDetailOverlays(
  FolioController controller,
  BistreLocalizationController l10n,
) => <Widget>[
  if (controller.inspectingTurnNode case final inspected?)
    TurnDetailsModal(
      node: inspected,
      controller: controller,
      onClose: controller.closeTurnDetails,
    ),
  if (controller.previewingAttachment case final att?)
    _buildAttachmentViewerModal(controller, l10n, att),
];

/// Leaf-scoped detail overlay host for surfaces (such as `QuickAskScreen`) that
/// mount only `TurnDetailsModal` and `AttachmentViewerModal`.
Widget buildFolioDetailOverlayLayer(FolioController controller) =>
    ListenableSelector<Object>(
      listenable: controller,
      selector: () => (
        controller.inspectingTurnNode,
        controller.previewingAttachment,
        controller.reduceMotionOverride,
      ),
      builder: (context, _, _) {
        final overlays = buildFolioDetailOverlays(
          controller,
          BistreLocalizations.of(context),
        );
        if (overlays.isEmpty) return const SizedBox.shrink();
        return Stack(fit: StackFit.expand, children: overlays);
      },
    );

Widget _buildAttachmentViewerModal(
  FolioController ctrl,
  BistreLocalizationController l10n,
  ComposerAttachment att,
) {
  VoidCallback? when(bool ok, Future<void> Function() fn) =>
      ok ? () => unawaited(fn()) : null;
  final canPlay = ctrl.canPlayOf(att);
  return AttachmentViewerModal(
    attachment: att,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onClose: ctrl.closeAttachmentPreview,
    onOpenFolder: when(ctrl.canOpenFolderOf(att), () => ctrl.openFolderOf(att)),
    onOpenInApp: when(ctrl.canOpenInAppOf(att), () => ctrl.openInAppOf(att)),
    onSaveCopy: when(
      ctrl.canSaveCopyOf(att),
      () => ctrl.saveCopyOf(att, l10n.t(L10nKey.viewerSaveCopy)),
    ),
    onCopyPicture: when(
      ctrl.canCopyPictureOf(att),
      () => ctrl.copyPictureOf(att),
    ),
    onPlay: when(canPlay, () => ctrl.playOf(att)),
    onStop: when(canPlay, ctrl.stopPlayback),
    onCopied: () => ctrl.showToast(L10nKey.toastCopied),
  );
}

/// Leaf-scoped toast overlay that listens only to `controller.toast`.
Widget buildFolioToastOverlay(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) => ValueListenableBuilder(
  valueListenable: controller.toast,
  builder: (context, toast, _) => toast == null
      ? const SizedBox.shrink()
      : FolioToastBanner(
          key: ValueKey<int>(toast.id),
          message: l10n.t(toast.key, resolveToastArgs(toast.args, l10n)),
          dotColor: switch (toast.tone) {
            ToastTone.ok => theme.statusOk,
            ToastTone.error => theme.statusErr,
            ToastTone.info => theme.accentBrass,
          },
          reduceMotionOverride: controller.reduceMotionOverride,
          actionLabel: toast.actionKey == null
              ? null
              : l10n.t(toast.actionKey!),
          onAction: toast.onAction,
          extendLabel: toast.canExtend ? l10n.t(L10nKey.toastExtendTime) : null,
          extendSemanticsLabel: toast.canExtend
              ? l10n.t(L10nKey.toastExtendTimeSemantics)
              : null,
          onExtend: toast.canExtend ? controller.toast.extend : null,
          dismissLabel: l10n.t(L10nKey.shellDismiss),
          onDismiss: () => controller.dismissToast(triggerExpire: true),
          onPauseChanged: controller.toast.setPaused,
          pauseForAccessibleNavigation: toast.extendable,
          expiryWarning: toast.expiryWarning,
          expiryWarningLabel: toast.extendable
              ? l10n.t(L10nKey.toastExpiryWarning)
              : null,
        ),
);

/// Attaches the desktop quick-entry and Quick Ask handoff listeners for the main shell,
/// returning a single disposer callback.
VoidCallback attachShellQuickAskListeners(
  FolioController ctrl,
  FocusNode composerFocus,
  bool Function() isMounted,
) {
  Future<void> onQuickEntry() async {
    if (await BistreQuickAskHost.showQuickAskWindow()) return;
    ctrl.closeSettings();
    if (ctrl.visibleBranchNodes.isNotEmpty) await ctrl.createNewFolio();
    if (isMounted()) composerFocus.requestFocus();
  }

  Future<void> onOpenThread(String threadId) async {
    ctrl.closeSettings();
    if (threadId.isNotEmpty) {
      final threads = await ctrl.gateway.listThreads();
      if (!isMounted() || ctrl.disposed) return;
      ctrl.threadStore.threads = threads;
      final target = threads.where((t) => t.id == threadId).firstOrNull;
      if (target != null) await ctrl.activateThread(target);
    }
    if (isMounted()) composerFocus.requestFocus();
  }

  void onCaptureFromQuickAsk(QuickAskCapturePayload payload) {
    if (!isMounted() || ctrl.disposed) return;
    if (payload.text.isNotEmpty) ctrl.insertDraftText(payload.text);
    for (final path in payload.attachmentPaths) {
      ctrl.attachLocalFile(path);
    }
  }

  final detachQuickEntry = BistreDesktopHost.attachQuickEntryListener(
    onQuickEntry,
  );
  final detachOpen = BistreQuickAskHost.attachOpenThreadFromQuickAskListener(
    onOpenThread,
  );
  final detachCapture = BistreQuickAskHost.attachCaptureToMainListener(
    onCaptureFromQuickAsk,
  );
  return () {
    detachQuickEntry();
    detachOpen();
    detachCapture();
  };
}
