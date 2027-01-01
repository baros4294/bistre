import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/listenable_selector.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/motion/bistre_motion_widgets.dart'
    show FolioSurfaceDeck;
import '../../../design/motion/sidebar_drawer_host.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/folio_composer.dart';
import '../../chat/feed/folio_message_feed.dart';
import '../../settings/shell/settings_workspace.dart';
import '../../sidebar/folio_sidebar.dart';
import '../chrome/header_branch_switcher.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_overlays.dart'
    show buildBootStateGate, buildSharedChatModalOverlays;
import 'folio_shell_parts.dart';
import 'folio_toast_overlay_host.dart';
import 'shell_layout_state.dart';

/// Lean Android workspace shell mounted by `lib/main_android.dart`.
///
/// Shares chat-column layout, banners, toasts, unified Settings, cross-platform
/// chat modals, and critically damped surface transitions with the desktop shell
/// while excluding desktop-only Studio and Command Palette trees from Android AOT.
class FolioMobileShellScreen extends StatefulWidget {
  const FolioMobileShellScreen({super.key, required this.controller});

  final FolioController controller;

  @override
  State<FolioMobileShellScreen> createState() => _FolioMobileShellScreenState();
}

class _FolioMobileShellScreenState extends State<FolioMobileShellScreen> {
  final _composerFocus = FocusNode();
  final _nav = ShellNavigationCoordinator();
  bool Function()? _settingsBackHandler;

  InteractiveSidebarController get _mobileSidebarCtrl => _nav.mobileDrawer;

  @override
  void dispose() {
    _composerFocus.dispose();
    _nav.dispose();
    super.dispose();
  }

  void _handleBackNavigation() {
    if (!mounted) return;
    _nav.handleBack(
      widget.controller,
      isWide: false,
      settingsBackHandler: _settingsBackHandler,
    );
  }

  Widget _buildThumbBar(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final size = MediaQuery.sizeOf(context);
    final kbOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (kbOpen && size.height < BistreBreakpoints.shortViewportHeight) {
      return const SizedBox.shrink();
    }
    final resolvedTitle = resolveThreadDisplayTitle(ctrl.activeThread, l10n);
    final dag = ctrl.dagProjection;
    final hc = theme.reducedEffects;
    return DecoratedBox(
      key: const ValueKey<String>('shell.mobile_thumb_bar'),
      decoration: BoxDecoration(
        color: theme.bgCanvas,
        border: Border(
          top: BorderSide(
            color: hc
                ? theme.borderControl
                : theme.borderHairline.withValues(alpha: 0.65),
          ),
        ),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48.0),
        child: BistreSpacing.xy(8, 2).pad(
          bistreRow([
            ValueListenableBuilder<bool>(
              valueListenable: _mobileSidebarCtrl.openNotifier,
              builder: (_, open, _) => BistreIconButton(
                icon: BistreUiIcon.sidebar,
                dimension: 34,
                color: open ? theme.inkPrimary : theme.inkSecondary,
                expanded: open,
                semanticsLabel: l10n.t(L10nKey.sidebarToggle),
                onPressed: _mobileSidebarCtrl.toggle,
              ),
            ),
            OwnDirection(
              text: resolvedTitle,
              child: InkText.title(resolvedTitle, singleLine: true),
            ).exp,
            if (dag.hasMultipleBranches)
              BistreIconButton(
                key: const ValueKey<String>('mobile_header_branch_switcher'),
                icon: BistreUiIcon.branchTree,
                dimension: 34,
                color: theme.accentBrass,
                semanticsLabel: l10n.t(L10nKey.shellHeaderBranchSwitcher),
                onPressed: () =>
                    unawaited(showMobileBranchSwitcherSheet(context, ctrl)),
              ),
            BistreIconButton(
              icon: BistreUiIcon.plus,
              dimension: 34,
              semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
              onPressed: () => unawaited(ctrl.createNewFolio()),
            ),
            BistreIconButton(
              icon: BistreUiIcon.settings,
              dimension: 34,
              semanticsLabel: l10n.t(L10nKey.settingsTitle),
              onPressed: ctrl.openSettings,
            ),
          ], spacing: 4),
        ),
      ),
    );
  }

  Widget _buildReadyShell(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    void quote(ValueChanged<String> fn, String s) {
      fn(s);
      _composerFocus.requestFocus();
    }

    final feedLeaf = RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.stores.feed,
        builder: (context, _) => FolioMessageFeed(
          controller: ctrl,
          onReplyToPassage: (s) =>
              quote(ctrl.composerDraftController.replyToPassage, s),
          onQuoteSelection: (s) =>
              quote(ctrl.composerDraftController.quoteSelectedText, s),
          onFocusComposer: _composerFocus.requestFocus,
        ),
      ),
    );
    final composerLeaf = RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.stores.composer,
        builder: (context, _) =>
            FolioComposer(controller: ctrl, focusNode: _composerFocus),
      ),
    );
    final workspace = ListenableSelector<bool>(
      listenable: ctrl.stores.workspace,
      selector: () =>
          !ctrl.hasConfiguredProvider &&
          ctrl.visibleBranchNodes.isEmpty &&
          !ctrl.isStreaming,
      builder: (_, hideComposer, _) => buildShellChatColumn(
        hideComposer: hideComposer,
        feed: feedLeaf,
        composer: composerLeaf,
      ),
    );
    final chatBody = BistreScaffold(
      showHeaderDivider: false,
      header: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (ctx, _) => buildFolioShellBanners(theme, l10n, ctrl),
      ),
      body: workspace,
      footer: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (ctx, _) => _buildThumbBar(ctx, theme, l10n, ctrl),
      ),
    );
    final drawerHost = ListenableSelector<(bool, bool)>(
      listenable: ctrl.stores.modal,
      selector: () => (
        !ctrl.settingsOpen && !hasShellModalOverlayOpen(ctrl),
        ctrl.reduceMotionOverride,
      ),
      child: ColoredBox(color: theme.bgCanvas, child: chatBody),
      builder: (_, drawerState, body) => InteractiveSidebarHost(
        controller: _mobileSidebarCtrl,
        gestureEnabled: drawerState.$1,
        reduceMotionOverride: drawerState.$2,
        sidebarBuilder: (context) => ListenableBuilder(
          listenable: ctrl.stores.sidebar,
          builder: (context, _) => FolioSidebar(
            controller: ctrl,
            width: double.infinity,
            onSelectThreadComplete: _mobileSidebarCtrl.close,
            onCloseSidebar: _mobileSidebarCtrl.close,
          ),
        ),
        child: body!,
      ),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        ListenableSelector<(bool, bool)>(
          listenable: ctrl.stores.modal,
          selector: () => (
            ctrl.settingsOpen,
            ctrl.settingsOpen || hasShellModalOverlayOpen(ctrl),
          ),
          child: drawerHost,
          builder: (context, state, base) => FolioSurfaceDeck.overlay(
            base: base!,
            overlayOpen: state.$1,
            excludeBaseSubtree: state.$2,
            reduceMotionOverride: ctrl.reduceMotionOverride,
            overlayBuilder: (_) => ListenableBuilder(
              listenable: ctrl.stores.settings,
              builder: (context, _) => SettingsWorkspace(
                controller: ctrl,
                onRegisterBackHandler: (h) => _settingsBackHandler = h,
              ),
            ),
          ),
        ),
        ...buildSharedChatModalOverlays(
          controller: ctrl,
          onSelectGlobalSearchHit: (hit, _) =>
              unawaited(ctrl.revealNode(hit.threadId, hit.nodeId)),
        ),
        buildFolioToastOverlay(theme, l10n, ctrl),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final ctrl = widget.controller;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBackNavigation();
      },
      child: buildBootStateGate(
        ctrl,
        readyBuilder: (context) => ViewportLayoutScope(
          child: _buildReadyShell(context, theme, l10n, ctrl),
        ),
      ),
    );
  }
}
