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
import '../../studio/chat_inspector_drawer.dart';
import '../../studio/runs_dock_panel.dart';
import '../chrome/command_palette.dart';
import '../chrome/global_search_modal.dart';
import '../chrome/inline_editor_dialog.dart';
import '../chrome/tab_switcher_modal.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_parts.dart';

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
    if (oldWidget.listenable != widget.listenable) {
      oldWidget.listenable.removeListener(_onChanged);
      widget.listenable.addListener(_onChanged);
    }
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
class FolioModalOverlays extends StatelessWidget {
  const FolioModalOverlays({
    super.key,
    required this.controller,
    required this.isWide,
    required this.canDockInspector,
    required this.onTriggerFindInChat,
    required this.onTriggerSearch,
    required this.onSelectGlobalSearchHit,
    this.globalSearchInitialQuery = '',
  });

  final FolioController controller;
  final bool isWide, canDockInspector;
  final VoidCallback onTriggerFindInChat;
  final VoidCallback onTriggerSearch;
  final void Function(EngineSearchHit hit, String query)
  onSelectGlobalSearchHit;
  final String globalSearchInitialQuery;

  @override
  Widget build(BuildContext context) {
    final ctrl = controller;
    return ListenableSelector<Object>(
      listenable: ctrl,
      selector: () => (
        ctrl.settingsOpen,
        ctrl.projectEditorOpen,
        ctrl.editingProjectId,
        ctrl.assistantEditorOpen,
        ctrl.editingAssistantId,
        ctrl.inspectorOpen,
        ctrl.studioPaneOpen,
        ctrl.commandPaletteOpen,
        ctrl.globalSearchOpen,
        ctrl.tabSwitcherOpen,
        ctrl.sessionTreeOpen,
        ctrl.sessionTreePromptsOnly,
        ctrl.rewindMenuOpen,
        ctrl.rewindCheckpointId,
        ctrl.pinnedPanelOpen,
        ctrl.inspectingTurnNode,
        ctrl.previewingAttachment,
        ctrl.reduceMotionOverride,
      ),
      builder: (context, _, _) => _buildStack(context, ctrl),
    );
  }

  Widget _buildStack(BuildContext context, FolioController ctrl) {
    final l10n = BistreLocalizations.of(context);
    final overlays = <Widget>[
      if (!ctrl.settingsOpen && !canDockInspector && ctrl.inspectorOpen)
        _backdrop(
          ctrl,
          onDismiss: ctrl.toggleInspector,
          child: ChatInspectorDrawer(controller: ctrl),
        ),
      if (!ctrl.settingsOpen && !canDockInspector && ctrl.studioPaneOpen)
        _backdrop(
          ctrl,
          onDismiss: ctrl.toggleStudioPane,
          child: RunsDockPanel(controller: ctrl),
        ),
      if (ctrl.commandPaletteOpen)
        CommandPalette(
          controller: ctrl,
          onTriggerFindInChat: onTriggerFindInChat,
          onTriggerSearch: onTriggerSearch,
        ),
      if (ctrl.globalSearchOpen)
        GlobalSearchModal(
          controller: ctrl,
          initialQuery: globalSearchInitialQuery,
          onClose: ctrl.closeGlobalSearch,
          onSelectHit: onSelectGlobalSearchHit,
        ),
      if (ctrl.tabSwitcherOpen)
        TabSwitcherModal(
          controller: ctrl,
          isWide: isWide,
          onClose: ctrl.closeTabSwitcher,
        ),
      if (ctrl.sessionTreeOpen)
        SessionTreeOverlay(
          controller: ctrl,
          onlyUserPrompts: ctrl.sessionTreePromptsOnly,
          onClose: ctrl.closeSessionTree,
        ),
      if (ctrl.rewindMenuOpen)
        TurnRewindOverlay(
          controller: ctrl,
          checkpointId: ctrl.rewindCheckpointId,
          onClose: ctrl.closeRewindMenu,
        ),
      if (ctrl.pinnedPanelOpen)
        PinnedRepliesModal(controller: ctrl, onClose: ctrl.closePinnedPanel),
      if (ctrl.projectEditorOpen)
        InlineProjectEditorModal(
          key: ValueKey<String?>('project_editor_${ctrl.editingProjectId}'),
          controller: ctrl,
        ),
      if (ctrl.assistantEditorOpen)
        InlineAssistantEditorModal(
          key: ValueKey<String?>('assistant_editor_${ctrl.editingAssistantId}'),
          controller: ctrl,
        ),
      if (ctrl.inspectingTurnNode case final inspected?)
        TurnDetailsModal(
          node: inspected,
          controller: ctrl,
          onClose: ctrl.closeTurnDetails,
        ),
      if (ctrl.previewingAttachment case final previewAtt?)
        _buildAttachmentModal(ctrl, l10n, previewAtt),
    ];
    if (overlays.isEmpty) return const SizedBox.shrink();
    return Stack(fit: StackFit.expand, children: overlays);
  }

  Widget _backdrop(
    FolioController ctrl, {
    required VoidCallback onDismiss,
    required Widget child,
  }) => FolioModalBackdrop(
    onDismiss: onDismiss,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    alignment: AlignmentDirectional.centerEnd,
    child: ListenableBuilder(listenable: ctrl, builder: (_, _) => child),
  );

  Widget _buildAttachmentModal(
    FolioController ctrl,
    BistreLocalizationController l10n,
    ComposerAttachment att,
  ) => AttachmentViewerModal(
    attachment: att,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onClose: ctrl.closeAttachmentPreview,
    onOpenFolder: ctrl.canOpenFolderOf(att)
        ? () => unawaited(ctrl.openFolderOf(att))
        : null,
    onOpenInApp: ctrl.canOpenInAppOf(att)
        ? () => unawaited(ctrl.openInAppOf(att))
        : null,
    onSaveCopy: ctrl.canSaveCopyOf(att)
        ? () => unawaited(ctrl.saveCopyOf(att, l10n.t(L10nKey.viewerSaveCopy)))
        : null,
    onCopyPicture: ctrl.canCopyPictureOf(att)
        ? () => unawaited(ctrl.copyPictureOf(att))
        : null,
    onPlay: ctrl.canPlayOf(att) ? () => unawaited(ctrl.playOf(att)) : null,
    onStop: ctrl.canPlayOf(att) ? () => unawaited(ctrl.stopPlayback()) : null,
    onCopied: () => ctrl.showToast(L10nKey.toastCopied),
  );
}

/// Leaf-scoped toast overlay that listens only to `controller.toast`.
class FolioToastOverlay extends StatelessWidget {
  const FolioToastOverlay({super.key, required this.controller});

  final FolioController controller;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    return ValueListenableBuilder(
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
              extendLabel: toast.canExtend
                  ? l10n.t(L10nKey.toastExtendTime)
                  : null,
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
  }
}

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

  final detachQuickEntry = BistreDesktopHost.attachQuickEntryListener(
    onQuickEntry,
  );
  final detachOpen = BistreQuickAskHost.attachOpenThreadFromQuickAskListener(
    onOpenThread,
  );
  return () {
    detachQuickEntry();
    detachOpen();
  };
}
