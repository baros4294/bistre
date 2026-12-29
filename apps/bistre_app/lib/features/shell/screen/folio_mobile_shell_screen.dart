import 'dart:async';

import 'package:flutter/services.dart' show SystemNavigator;
import 'package:flutter/widgets.dart';

import '../../../design/motion/sidebar_drawer_host.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/folio_composer.dart';
import '../../chat/feed/folio_message_feed.dart';
import '../../settings/mobile/mobile_settings_screen.dart';
import '../../sidebar/folio_sidebar.dart';
import '../controller/folio_controller.dart';
import 'boot_failed_page.dart';

/// Lean Android workspace shell mounted by `lib/main_android.dart`.
///
/// Excludes desktop-only `features/shell/chrome`, `features/studio`,
/// `features/settings/shell`, and `features/settings/agent` from the Android AOT
/// snapshot while keeping sidebar drawer, chat feed, composer, toast feedback,
/// lean mobile settings, and Android system Back navigation intact.
class FolioMobileShellScreen extends StatefulWidget {
  const FolioMobileShellScreen({super.key, required this.controller});

  final FolioController controller;

  @override
  State<FolioMobileShellScreen> createState() => _FolioMobileShellScreenState();
}

class _FolioMobileShellScreenState extends State<FolioMobileShellScreen> {
  static const Duration _kBackExitWindow = Duration(seconds: 2);

  final _composerFocus = FocusNode();
  final _mobileSidebarCtrl = InteractiveSidebarController();
  bool Function()? _settingsBackHandler;
  DateTime? _lastRootBackAt;

  @override
  void dispose() {
    _composerFocus.dispose();
    _mobileSidebarCtrl.dispose();
    super.dispose();
  }

  void _handleBackNavigation() {
    if (!mounted) return;
    final ctrl = widget.controller;
    if (ctrl.bootState != BootState.ready) {
      unawaited(SystemNavigator.pop());
      return;
    }
    if (AnchoredPopoverRegistry.dismissTop()) {
      _lastRootBackAt = null;
      return;
    }
    if (ctrl.settingsOpen) {
      if (_settingsBackHandler?.call() != true) ctrl.closeSettings();
      _lastRootBackAt = null;
      return;
    }
    if (ctrl.dismissActiveModal()) {
      _lastRootBackAt = null;
      return;
    }
    if (_mobileSidebarCtrl.isOpenOrOpening) {
      _mobileSidebarCtrl.close();
      _lastRootBackAt = null;
      return;
    }
    final now = DateTime.now();
    if (_lastRootBackAt != null &&
        now.difference(_lastRootBackAt!) <= _kBackExitWindow) {
      _lastRootBackAt = null;
      unawaited(SystemNavigator.pop());
      return;
    }
    _lastRootBackAt = now;
    ctrl.showToast(L10nKey.toastBackAgainToExit, duration: _kBackExitWindow);
  }

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final title = ctrl.activeThread?.title.trim();
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: theme.borderHairline)),
      ),
      child: BistreSpacing.xy(10, 6).pad(
        bistreRow([
          ValueListenableBuilder<bool>(
            valueListenable: _mobileSidebarCtrl.openNotifier,
            builder: (_, open, _) => BistreIconButton(
              icon: BistreUiIcon.sidebar,
              color: open ? theme.inkPrimary : theme.inkSecondary,
              expanded: open,
              semanticsLabel: l10n.t(L10nKey.sidebarToggle),
              onPressed: _mobileSidebarCtrl.toggle,
            ),
          ),
          InkText.title(
            title != null && title.isNotEmpty
                ? title
                : l10n.t(L10nKey.sidebarNewFolio),
            singleLine: true,
          ).exp,
          BistreIconButton(
            icon: BistreUiIcon.plus,
            semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
            onPressed: () => unawaited(ctrl.createNewFolio()),
          ),
          BistreIconButton(
            icon: BistreUiIcon.settings,
            semanticsLabel: l10n.t(L10nKey.settingsTitle),
            onPressed: ctrl.openSettings,
          ),
        ], spacing: 6),
      ),
    );
  }

  Widget _buildToast(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ListenableBuilder(
    listenable: ctrl.toast,
    builder: (context, _) {
      final stack = ctrl.toast.stack;
      if (stack.isEmpty) return const SizedBox.shrink();
      final toast = stack.last;
      final base = l10n.t(toast.key, toast.args ?? const <String, Object?>{});
      final detail = toast.detail?.trim();
      final text = detail != null && detail.isNotEmpty
          ? '$base ($detail)'
          : base;
      if (text.isEmpty) return const SizedBox.shrink();
      return PositionedDirectional(
        start: 16,
        end: 16,
        bottom: 18,
        child: Center(
          child: bistrePanel(
            theme.bgElevated,
            border: theme.borderHairline,
            radius: BistreRadius.chip,
            padding: BistreSpacing.xy(14, 9),
            child: InkText.label(text, color: theme.inkPrimary),
          ),
        ),
      );
    },
  );

  Widget _buildReadyShell(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final feedLeaf = ListenableBuilder(
      listenable: ctrl.stores.feed,
      builder: (context, _) => FolioMessageFeed(
        controller: ctrl,
        onReplyToPassage: (s) {
          ctrl.composerDraftController.replyToPassage(s);
          _composerFocus.requestFocus();
        },
        onQuoteSelection: (quote) {
          ctrl.composerDraftController.insertDraftText(quote);
          _composerFocus.requestFocus();
        },
        onFocusComposer: _composerFocus.requestFocus,
      ),
    );
    final composerLeaf = RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.stores.composer,
        builder: (context, _) =>
            FolioComposer(controller: ctrl, focusNode: _composerFocus),
      ),
    );
    final chatBody = BistreScaffold(
      showHeaderDivider: false,
      header: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (context, _) => _buildHeader(theme, l10n, ctrl),
      ),
      body: bistreColumn([feedLeaf.exp, composerLeaf]),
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
        ListenableBuilder(
          listenable: ctrl.stores.modal,
          child: drawerHost,
          builder: (context, base) {
            final settingsOpen = ctrl.settingsOpen;
            return Stack(
              fit: StackFit.expand,
              children: [
                Offstage(
                  offstage: settingsOpen,
                  child: TickerMode(enabled: !settingsOpen, child: base!),
                ),
                if (settingsOpen)
                  ListenableBuilder(
                    listenable: ctrl.stores.settings,
                    builder: (context, _) => MobileSettingsScreen(
                      controller: ctrl,
                      onRegisterBackHandler: (h) => _settingsBackHandler = h,
                    ),
                  ),
              ],
            );
          },
        ),
        _buildToast(theme, l10n, ctrl),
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
