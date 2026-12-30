import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../app/listenable_selector.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/motion/sidebar_drawer_host.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/folio_composer.dart';
import '../../chat/feed/folio_message_feed.dart';
import '../../settings/mobile/mobile_settings_screen.dart';
import '../../sidebar/folio_sidebar.dart';
import '../chrome/header_branch_switcher.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_parts.dart';
import 'folio_toast_overlay_host.dart';
import 'shell_layout_state.dart';
import 'shell_overlay_host.dart';

/// Lean Android workspace shell mounted by `lib/main_android.dart`.
///
/// Shares chat-column layout, banners, toasts, and critically damped surface
/// transitions with the desktop shell while excluding desktop-only Studio,
/// Command Palette, and desktop Settings trees from the Android AOT snapshot.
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

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final title = ctrl.activeThread?.title.trim();
    final resolvedTitle = title != null && title.isNotEmpty
        ? title
        : l10n.t(L10nKey.sidebarNewFolio);
    final dag = ctrl.dagProjection;
    return bistreColumn([
      ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(10, 6).pad(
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
      const FolioDivider(),
      buildFolioShellBanners(theme, l10n, ctrl),
    ]);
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
        controller: ctrl,
      ),
    );
    final chatBody = BistreScaffold(
      showHeaderDivider: false,
      header: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (ctx, _) => _buildHeader(ctx, theme, l10n, ctrl),
      ),
      body: workspace,
      footer: const SizedBox.shrink(),
    );
    final drawerHost = InteractiveSidebarHost(
      controller: _mobileSidebarCtrl,
      gestureEnabled: !ctrl.settingsOpen,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      sidebarBuilder: (context) => ListenableBuilder(
        listenable: ctrl.stores.sidebar,
        builder: (context, _) => FolioSidebar(
          controller: ctrl,
          width: double.infinity,
          onSelectThreadComplete: _mobileSidebarCtrl.close,
          onCloseSidebar: _mobileSidebarCtrl.close,
        ),
      ),
      child: ColoredBox(color: theme.bgCanvas, child: chatBody),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        ListenableSelector<bool>(
          listenable: ctrl.stores.modal,
          selector: () => ctrl.settingsOpen,
          child: drawerHost,
          builder: (context, settingsOpen, base) => Stack(
            fit: StackFit.expand,
            children: [
              Offstage(
                offstage: settingsOpen,
                child: TickerMode(enabled: !settingsOpen, child: base!),
              ),
              PaletteOverlayHost(
                listenable: ctrl.stores.modal,
                isOpen: () => ctrl.settingsOpen,
                reduceMotionOverride: () => ctrl.reduceMotionOverride,
                builder: (visible, onExitComplete) => ShellSurfaceTransition(
                  visible: visible,
                  onExitComplete: onExitComplete,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  child: ListenableBuilder(
                    listenable: ctrl.stores.settings,
                    builder: (context, _) => MobileSettingsScreen(
                      controller: ctrl,
                      onRegisterBackHandler: (h) => _settingsBackHandler = h,
                    ),
                  ),
                ),
              ),
            ],
          ),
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
      child: ListenableBuilder(
        listenable: ctrl.session,
        builder: (context, _) => switch (ctrl.bootState) {
          BootState.loading => ColoredBox(color: theme.bgCanvas),
          BootState.failed => BootFailedPage(
            onRetry: () => unawaited(ctrl.lifecycleController.retryBootstrap()),
            diagnosticKey: ctrl.lastDiagnosticKey,
            diagnosticDetail: ctrl.lastDiagnosticDetail,
            bootDataDir: ctrl.session.bootDataDir,
            reduceMotionOverride: ctrl.reduceMotionOverride,
          ),
          BootState.ready => ViewportLayoutScope(
            child: _buildReadyShell(context, theme, l10n, ctrl),
          ),
        },
      ),
    );
  }
}
