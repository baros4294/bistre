import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart' show EngineSearchHit;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/overlays/chat_overlays.dart';
import '../../chat/overlays/turn_rewind_overlay.dart';
import '../../settings/shell/settings_helpers.dart' show rebindListenable;
import '../../studio/runs_dock_panel.dart';
import '../../subagents/subagent_live_drawer.dart';
import '../../subagents/subagent_overlay_coordinator.dart';
import '../chrome/command_palette.dart';
import '../chrome/global_search_modal.dart';
import '../chrome/shortcuts_overlay.dart';
import '../chrome/thread_export_sheet.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_parts.dart';

/// True when any shell modal overlay (palette, session tree, rewind, pins, or previews) is open.
bool hasFolioModalOverlayOpen(FolioController ctrl) =>
    ctrl.commandPaletteOpen ||
    ctrl.shortcutsOverlayOpen ||
    ctrl.prefs.globalSearchOpen ||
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

/// Shared boot-state gate for the main shell and Quick Ask: renders a blank
/// canvas while loading, [BootFailedPage] on failure (forwarding retry options
/// to [FolioController.retryBootstrap]), and [readyBuilder] when ready.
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
    BootState.loading => _buildBootLoadingSurface(
      context,
      reduceMotionOverride: ctrl.reduceMotionOverride,
    ),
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

Widget _buildBootLoadingSurface(
  BuildContext context, {
  required bool reduceMotionOverride,
}) {
  final theme = BistreTheme.of(context);
  final l10n = BistreLocalizations.of(context);
  final hairline = theme.reducedEffects
      ? theme.borderControl
      : theme.borderHairline;
  return ColoredBox(
    key: const Key('boot_loading_surface'),
    color: theme.bgCanvas,
    child: Semantics(
      liveRegion: true,
      label: l10n.t(L10nKey.appTitle),
      child: FolioFadeSlide(
        beginOffset: const Offset(0, 0.03),
        fade: true,
        duration: BistreMotion.arriving,
        reduceMotionOverride: reduceMotionOverride,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: BistreSpacing.s12,
          children: [
            bistreRow([
              Container(width: 24, height: 1, color: hairline),
              const EngravedIcon(
                assetPath: 'assets/icons/bistre_icon.vec',
                semanticsLabel: '',
                size: 30,
              ),
              Container(width: 24, height: 1, color: hairline),
            ], spacing: 12),
            InkText.caption(
              l10n.t(L10nKey.appTitle),
              color: theme.inkSecondary,
              fontWeight: FontWeight.w600,
            ),
            SizedBox(
              width: 132,
              child: FolioProgressBar(
                progress: null,
                reduceMotionOverride: reduceMotionOverride,
              ),
            ),
          ],
        ),
      ).centered,
    ),
  );
}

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
      listenable: controller,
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
      builder: (context, _, _) => _overlayStack(<Widget>[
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
      ]),
    ),
    ShortcutsOverlayHost(
      controller: controller,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
    ),
  ],
);

Widget _overlayStack(List<Widget> overlays) => overlays.isEmpty
    ? const SizedBox.shrink()
    : Stack(fit: StackFit.expand, children: overlays);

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
}) => <Widget>[
  if (!ctrl.settingsOpen && !canDockInspector && ctrl.workbenchOpen)
    FolioModalBackdrop(
      onDismiss: ctrl.closeWorkbench,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      alignment: AlignmentDirectional.centerEnd,
      child: ListenableBuilder(
        listenable: ctrl,
        builder: (_, _) => RunsDockPanel(controller: ctrl),
      ),
    ),
  if (!ctrl.settingsOpen &&
      !canDockInspector &&
      ctrl.inspectedSubagentRun != null)
    SubagentLiveDrawer(
      key: ValueKey<String>(effectiveSubRunId(ctrl.inspectedSubagentRun!)),
      controller: ctrl,
      run: ctrl.inspectedSubagentRun!,
      onClose: ctrl.closeSubagentDrawer,
      onOpenConflict: (liveRun) => unawaited(
        SubagentOverlayCoordinator.openConflictSheet(context, liveRun),
      ),
    ),
  if (ctrl.commandPaletteOpen)
    CommandPalette(
      controller: ctrl,
      onTriggerFindInChat: onTriggerFindInChat,
      onTriggerSearch: onTriggerSearch,
      onToggleSidebar: onToggleSidebar,
      onTriggerExport: () => unawaited(
        pushBistreModal(
          context,
          (c) => ThreadExportSheet(controller: ctrl, onClose: c),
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
  VoidCallback? when(bool ok, Future<void> Function() fn) =>
      ok ? () => unawaited(fn()) : null;
  final canPlay = ctrl.threadTransferController.canPlayOf(att);
  return AttachmentViewerModal(
    attachment: att,
    attachments: ctrl.previewingAttachments,
    initialIndex: ctrl.previewingAttachmentIndex,
    onSelectAttachment: ctrl.threadTransferController.selectPreviewAttachment,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onClose: ctrl.closeAttachmentPreview,
    onOpenFolder: when(
      ctrl.threadTransferController.canOpenFolderOf(att),
      () => ctrl.threadTransferController.openFolderOf(att),
    ),
    onOpenInApp: when(
      ctrl.threadTransferController.canOpenInAppOf(att),
      () => ctrl.threadTransferController.openInAppOf(att),
    ),
    onSaveCopy: when(
      ctrl.threadTransferController.canSaveCopyOf(att),
      () => ctrl.threadTransferController.saveCopyOf(
        att,
        l10n.t(L10nKey.viewerSaveCopy),
      ),
    ),
    onCopyPicture: when(
      ctrl.threadTransferController.canCopyPictureOf(att),
      () => ctrl.threadTransferController.copyPictureOf(att),
    ),
    onPlay: when(canPlay, () => ctrl.threadTransferController.playOf(att)),
    onStop: when(canPlay, ctrl.threadTransferController.stopPlayback),
    onCopied: () => ctrl.showToast(L10nKey.toastCopied),
  );
}

/// Leaf-scoped toast overlay that listens only to `controller.toast` and modal/settings visibility.
Widget buildFolioToastOverlay(
  BistreThemeData theme,
  BistreLocalizationController l10n,
  FolioController controller,
) => _FolioToastOverlayHost(theme: theme, l10n: l10n, controller: controller);

class _FolioToastOverlayHost extends StatefulWidget {
  const _FolioToastOverlayHost({
    required this.theme,
    required this.l10n,
    required this.controller,
  });

  final BistreThemeData theme;
  final BistreLocalizationController l10n;
  final FolioController controller;

  @override
  State<_FolioToastOverlayHost> createState() => _FolioToastOverlayHostState();
}

class _FolioToastOverlayHostState extends State<_FolioToastOverlayHost> {
  ToastMessage? _retained;
  bool _exiting = false;

  @override
  void initState() {
    super.initState();
    _retained = widget.controller.toast.value;
    widget.controller.toast.addListener(_onToastChanged);
  }

  @override
  void didUpdateWidget(covariant _FolioToastOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller.toast, widget.controller.toast)) {
      oldWidget.controller.toast.removeListener(_onToastChanged);
      widget.controller.toast.addListener(_onToastChanged);
      _retained = widget.controller.toast.value;
      _exiting = false;
    }
  }

  @override
  void dispose() {
    widget.controller.toast.removeListener(_onToastChanged);
    super.dispose();
  }

  void _onToastChanged() {
    final current = widget.controller.toast.value;
    if (current != null) {
      setState(() {
        _retained = current;
        _exiting = false;
      });
      return;
    }
    if (_retained == null) return;
    final reduced =
        mounted &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.controller.reduceMotionOverride,
        );
    setState(() {
      if (reduced) {
        _retained = null;
        _exiting = false;
      } else {
        _exiting = true;
      }
    });
  }

  void _handleExitComplete(int toastId) {
    if (!mounted || !_exiting || _retained?.id != toastId) return;
    setState(() {
      _retained = null;
      _exiting = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final l10n = widget.l10n;
    final theme = widget.theme;
    return ListenableSelector<bool>(
      listenable: Listenable.merge([ctrl.stores.modal, ctrl.prefs]),
      selector: () => !ctrl.settingsOpen && !hasFolioModalOverlayOpen(ctrl),
      builder: (context, clearComposer, _) {
        final toast = _retained;
        if (toast == null) return const SizedBox.shrink();
        String? opt(bool on, L10nKey k) => on ? l10n.t(k) : null;
        return FolioToastBanner(
          key: ValueKey<int>(toast.id),
          visible: !_exiting,
          onExitComplete: () => _handleExitComplete(toast.id),
          clearHeader: clearComposer,
          message: l10n.t(toast.key, resolveToastArgs(toast.args, l10n)),
          dotColor: switch (toast.tone) {
            ToastTone.ok => theme.statusOk,
            ToastTone.error => theme.statusErr,
            ToastTone.info => theme.accentBrass,
          },
          reduceMotionOverride: ctrl.reduceMotionOverride,
          actionLabel: toast.actionKey == null
              ? null
              : l10n.t(toast.actionKey!),
          onAction: toast.onAction,
          extendLabel: opt(toast.canExtend, L10nKey.toastExtendTime),
          extendSemanticsLabel: opt(
            toast.canExtend,
            L10nKey.toastExtendTimeSemantics,
          ),
          onExtend: toast.canExtend ? ctrl.toast.extend : null,
          dismissLabel: l10n.t(L10nKey.shellDismiss),
          onDismiss: () => ctrl.dismissToast(triggerExpire: true),
          onPauseChanged: ctrl.toast.setPaused,
          pauseForAccessibleNavigation: toast.extendable,
          expiryWarning: toast.expiryWarning,
          expiryWarningLabel: opt(toast.extendable, L10nKey.toastExpiryWarning),
        );
      },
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
