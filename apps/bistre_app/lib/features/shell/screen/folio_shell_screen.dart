import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../app/shell_notifiers.dart';
import '../../../bridge/bistre_engine.dart' show EngineSearchHit;
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/sidebar_drawer_host.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../../chat/composer/folio_composer.dart';
import '../../chat/feed/folio_message_feed.dart';
import '../../settings/shell/settings_workspace.dart';
import '../../sidebar/folio_sidebar.dart';
import '../../studio/chat_inspector_drawer.dart';
import '../../studio/runs_dock_panel.dart';
import '../chrome/chat_tab_strip.dart';
import '../chrome/model_picker_popover.dart';
import '../chrome/shortcut_combo.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_overlays.dart';
import 'folio_shell_parts.dart';
import 'split_secondary_pane.dart';

class _ShellIntent extends Intent {
  const _ShellIntent(this.action);
  final String action;
}

/// Studio Atelier native desktop & mobile workspace:
/// - Workspace Mode: Left `FolioSidebar` (`268px`) + Minimal `44px` Header +
///   `FolioMessageFeed` + `FolioComposer` + collapsible end `ChatInspectorDrawer` (`312px`) under the header
/// - Settings Mode: Full-window `SettingsWorkspace` (`← Back to chat` / `Esc`)
/// - Zero duplicate "Add API Key" header pills when unconfigured
/// - User-customizable global keyboard shortcuts persisted in SQLite
class FolioShellScreen extends StatefulWidget {
  const FolioShellScreen({super.key, required this.controller});

  final FolioController controller;

  @override
  State<FolioShellScreen> createState() => _FolioShellScreenState();
}

class _FolioShellScreenState extends State<FolioShellScreen> {
  static const Duration _kBackExitWindow = Duration(seconds: 2);

  final FocusNode _composerFocus = FocusNode();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final FolioOverlayController _providerPopoverCtrl = FolioOverlayController();
  final LayerLink _providerPillLink = LayerLink();
  final InteractiveSidebarController _mobileSidebarCtrl =
      InteractiveSidebarController();

  /// The model pill, so the picker can keep itself inside the window on a phone.
  final GlobalKey _providerPillKey = GlobalKey();
  bool Function()? _settingsBackHandler;
  DateTime? _lastRootBackAt;
  bool _isWideViewport = true;
  bool _wasInspectorDocked = false;
  String? _cachedShortcutJson;
  Map<ShortcutActivator, Intent>? _cachedShortcutMap;
  late final Map<Type, Action<Intent>> _shellActions;

  @override
  void initState() {
    super.initState();
    _shellActions = <Type, Action<Intent>>{
      _ShellIntent: CallbackAction<_ShellIntent>(
        onInvoke: (intent) {
          switch (intent.action) {
            case 'palette':
              widget.controller.toggleCommandPalette();
            case 'new_chat':
              unawaited(widget.controller.createNewFolio());
            case 'sidebar':
              _toggleSidebarAdaptive();
            case 'settings':
              widget.controller.openSettings();
            case 'shortcuts':
              widget.controller.openSettingsAt(
                SettingsTab.appearance,
                sectionKey: 'shortcuts',
              );
            case 'search':
              _toggleSearch();
            case 'stop_reply':
              if (widget.controller.isStreaming) {
                unawaited(widget.controller.cancelStreaming());
              }
            case 'jump_prompt':
              widget.controller.openSessionTree(onlyUserPrompts: true);
            case 'theme':
              widget.controller.toggleTheme();
            case 'layout':
              widget.controller.toggleLayoutMode();
            case 'escape':
              _handleEscape();
            case 'next_tab':
              unawaited(widget.controller.cycleTab(1));
            case 'prev_tab':
              unawaited(widget.controller.cycleTab(-1));
          }
          return null;
        },
      ),
    };
    widget.controller.stores.windowTitle.addListener(_syncMaskedWindowTitle);
    BistreDesktopHost.attachQuickEntryListener(_onQuickEntry);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMaskedWindowTitle();
  }

  @override
  void didUpdateWidget(covariant FolioShellScreen old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.stores.windowTitle.removeListener(_syncMaskedWindowTitle);
      widget.controller.stores.windowTitle.addListener(_syncMaskedWindowTitle);
      _syncMaskedWindowTitle();
    }
  }

  void _syncMaskedWindowTitle() {
    if (!mounted) return;
    final l10n = context
        .getInheritedWidgetOfExactType<BistreLocalizations>()
        ?.notifier;
    if (l10n != null) {
      widget.controller.syncPrivacyWindowTitle(
        appTitle: l10n.t(L10nKey.appTitle),
      );
    }
  }

  /// The quick entry shortcut: the window is already in front; a new chat (the open one
  /// when it has no messages yet) waits with the composer focused.
  Future<void> _onQuickEntry() async {
    final ctrl = widget.controller;
    ctrl.closeSettings();
    if (ctrl.visibleBranchNodes.isNotEmpty) await ctrl.createNewFolio();
    if (mounted) _composerFocus.requestFocus();
  }

  void _registerSettingsBackHandler(bool Function()? handler) =>
      _settingsBackHandler = handler;

  /// Intercepts system Back (Android 3-button and gesture) via `PopScope(canPop: false)`.
  /// Steps through Settings sub-pages, overlays, and mobile sidebar before requiring a
  /// second press within 2 s on the root chat screen to exit.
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
      _lastRootBackAt = null;
      if (_settingsBackHandler?.call() != true) {
        ctrl.closeSettings();
      }
      return;
    }
    final dismissals = <(bool, VoidCallback)>[
      (ctrl.previewingAttachment != null, ctrl.closeAttachmentPreview),
      (ctrl.inspectingTurnNode != null, ctrl.closeTurnDetails),
      (ctrl.pinnedPanelOpen, ctrl.closePinnedPanel),
      (ctrl.commandPaletteOpen, ctrl.closeCommandPalette),
      (ctrl.tabSwitcherOpen, ctrl.closeTabSwitcher),
      (ctrl.sessionTreeOpen, ctrl.closeSessionTree),
      (_providerPopoverCtrl.isShowing, _providerPopoverCtrl.hide),
      (ctrl.studioPaneOpen, ctrl.toggleStudioPane),
      (ctrl.inspectorOpen, ctrl.toggleInspector),
      (
        ctrl.searchPanelOpen,
        () {
          _searchController.clear();
          ctrl.toggleSearchPanel();
        },
      ),
      (
        !_isWideViewport && _mobileSidebarCtrl.isOpenOrOpening,
        _mobileSidebarCtrl.close,
      ),
    ];
    for (final (open, dismiss) in dismissals) {
      if (open) {
        dismiss();
        _lastRootBackAt = null;
        return;
      }
    }
    final now = DateTime.now();
    final last = _lastRootBackAt;
    if (last != null && now.difference(last) <= _kBackExitWindow) {
      _lastRootBackAt = null;
      unawaited(SystemNavigator.pop());
      return;
    }
    _lastRootBackAt = now;
    ctrl.showToast(L10nKey.toastBackAgainToExit, duration: _kBackExitWindow);
  }

  @override
  void dispose() {
    widget.controller.stores.windowTitle.removeListener(_syncMaskedWindowTitle);
    BistreDesktopHost.detachQuickEntryListener(_onQuickEntry);
    _mobileSidebarCtrl.dispose();
    _composerFocus.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _toggleSidebarAdaptive() => _isWideViewport
      ? widget.controller.toggleSidebar()
      : _mobileSidebarCtrl.toggle();

  void _focusSearchNextFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _openSearchAndFocus() {
    final ctrl = widget.controller;
    if (!ctrl.searchPanelOpen) ctrl.toggleSearchPanel();
    _focusSearchNextFrame();
  }

  void _toggleSearch() {
    final ctrl = widget.controller;
    ctrl.toggleSearchPanel();
    if (ctrl.searchPanelOpen) {
      _focusSearchNextFrame();
    } else {
      _searchController.clear();
    }
  }

  void _handleEscape() {
    if (AnchoredPopoverRegistry.dismissTop()) return;
    final ctrl = widget.controller;
    if (ctrl.settingsOpen && (_settingsBackHandler?.call() ?? false)) return;
    final wasSearch = ctrl.searchPanelOpen;
    ctrl.handleEscape();
    if (wasSearch && !ctrl.searchPanelOpen) _searchController.clear();
  }

  static Map<ShortcutActivator, Intent> _buildShortcutMap(
    FolioController ctrl,
  ) {
    final map = <ShortcutActivator, Intent>{
      const SingleActivator(LogicalKeyboardKey.escape): const _ShellIntent(
        'escape',
      ),
      const SingleActivator(LogicalKeyboardKey.tab, control: true):
          const _ShellIntent('next_tab'),
      const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true):
          const _ShellIntent('prev_tab'),
    };
    for (final actionId in const <String>[
      'palette',
      'new_chat',
      'sidebar',
      'settings',
      'shortcuts',
      'search',
      'theme',
      'layout',
      'jump_prompt',
      'stop_reply',
    ]) {
      final activator = ShortcutCombo.parse(ctrl.shortcutFor(actionId));
      if (activator != null) map[activator] = _ShellIntent(actionId);
    }
    return map;
  }

  Map<ShortcutActivator, Intent> _shortcutsFor(FolioController ctrl) {
    final json = ctrl.settings.customShortcutsJson;
    final cached = _cachedShortcutMap;
    if (cached != null && _cachedShortcutJson == json) return cached;
    _cachedShortcutJson = json;
    return _cachedShortcutMap = _buildShortcutMap(ctrl);
  }

  void _handleReplyToPassage(String content) {
    widget.controller.replyToPassage(content);
    _composerFocus.requestFocus();
  }

  void _handleSelectSearchHit(EngineSearchHit hit) {
    final ctrl = widget.controller;
    _searchController.clear();
    if (ctrl.searchPanelOpen) ctrl.toggleSearchPanel();
    unawaited(ctrl.revealNode(hit.threadId, hit.nodeId));
  }

  bool _isModalOpen(FolioController ctrl, bool canDockInspector) =>
      !ctrl.settingsOpen &&
      ((!canDockInspector && (ctrl.inspectorOpen || ctrl.studioPaneOpen)) ||
          ctrl.commandPaletteOpen ||
          ctrl.tabSwitcherOpen ||
          ctrl.sessionTreeOpen ||
          ctrl.pinnedPanelOpen ||
          ctrl.inspectingTurnNode != null ||
          ctrl.previewingAttachment != null);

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
      child: ListenableSelector<(BootState, String?)>(
        listenable: ctrl.session,
        selector: () => (
          ctrl.bootState,
          ctrl.bootState == BootState.failed ? ctrl.lastDiagnosticKey : null,
        ),
        builder: (context, boot, _) {
          switch (boot.$1) {
            case BootState.loading:
              return ColoredBox(color: theme.bgCanvas);
            case BootState.failed:
              return BootFailedPage(
                diagnosticKey: boot.$2,
                onRetry: () => unawaited(ctrl.retryBootstrap()),
              );
            case BootState.ready:
              break;
          }
          return _buildReadyShell(context, theme, l10n, ctrl);
        },
      ),
    );
  }

  Widget _buildReadyShell(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final size = MediaQuery.sizeOf(context);
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final isWide = size.width >= kPhoneBreakpoint && size.height >= 480;
    const halfBand = BistreBreakpoints.dockHysteresis / 2;
    final canDockInspector = _wasInspectorDocked
        ? size.width >= BistreBreakpoints.inspectorDock - halfBand
        : size.width >= BistreBreakpoints.inspectorDock + halfBand;
    _wasInspectorDocked = canDockInspector;
    _isWideViewport = isWide;

    final feedLeaf = ListenableBuilder(
      listenable: ctrl.stores.feed,
      builder: (context, _) => FolioMessageFeed(
        controller: ctrl,
        onReplyToPassage: _handleReplyToPassage,
        onSelectSearchHit: _handleSelectSearchHit,
      ),
    );
    final composerLeaf = RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.stores.composer,
        builder: (context, _) =>
            FolioComposer(controller: ctrl, focusNode: _composerFocus),
      ),
    );
    final workspace = ListenableSelector<(bool, bool)>(
      listenable: ctrl.stores.workspace,
      selector: () => (
        ctrl.visibleBranchNodes.isEmpty &&
            !ctrl.isStreaming &&
            ctrl.searchQuery.isEmpty &&
            !keyboardOpen &&
            size.height >= 520,
        canDockInspector && ctrl.splitViewOpen,
      ),
      builder: (context, state, _) {
        final (centerEmpty, splitDocked) = state;
        return SidebarDockSlideFollower(
          leadingFactor: splitDocked ? 0.75 : 0.5,
          trailingFactor: splitDocked ? 0.25 : 0.5,
          child: LayoutBuilder(
            builder: (context, constraints) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(flex: centerEmpty ? 2 : 1, child: feedLeaf),
                if (constraints.maxHeight < 220)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: constraints.maxHeight,
                    ),
                    child: SingleChildScrollView(
                      reverse: true,
                      child: composerLeaf,
                    ),
                  )
                else
                  composerLeaf,
                if (centerEmpty) const Spacer(flex: 3),
              ],
            ),
          ),
        );
      },
    );

    final panes = ListenableSelector<(bool, bool, bool, bool)>(
      listenable: ctrl.prefs,
      selector: () => (
        ctrl.studioPaneOpen,
        ctrl.inspectorOpen,
        canDockInspector && ctrl.splitViewOpen,
        ctrl.reduceMotionOverride,
      ),
      child: workspace,
      builder: (context, d, ws) {
        final (studioOpen, inspectorOpen, splitDocked, reduceMotion) = d;
        final chatPanes = Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: ws!),
            if (splitDocked) ...[
              const FolioDivider(vertical: true),
              Expanded(
                child: SidebarDockSlideFollower(
                  leadingFactor: 0.25,
                  trailingFactor: 0.75,
                  child: SplitSecondaryPane(controller: ctrl),
                ),
              ),
            ],
          ],
        );
        if (!canDockInspector) return chatPanes;
        return _trailingDock(
          studioOpen,
          reduceMotion,
          (_) => RunsDockPanel(controller: ctrl),
          ctrl.toggleStudioPane,
          _trailingDock(
            inspectorOpen,
            reduceMotion,
            (_) => ChatInspectorDrawer(controller: ctrl),
            ctrl.toggleInspector,
            chatPanes,
          ),
        );
      },
    );

    final mainArea = BistreScaffold(
      header: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (context, _) {
          final hasCrash = ctrl.pendingCrashReport != null;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(theme, l10n, ctrl, isWide: isWide),
              FolioTopBanner(
                visible: hasCrash,
                icon: BistreUiIcon.info,
                message: l10n.t(L10nKey.shellCrashBanner),
                actionLabel: l10n.t(L10nKey.shellCrashCopy),
                onAction: () => unawaited(ctrl.copyCrashReport()),
                dismissLabel: l10n.t(L10nKey.shellDismiss),
                onDismiss: ctrl.dismissCrashReport,
              ),
              UpdateTopBanner(controller: ctrl, suppressed: hasCrash),
            ],
          );
        },
      ),
      body: panes,
      footer: const SizedBox.shrink(),
    );

    final desktopSidebar = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListenableBuilder(
          listenable: ctrl.stores.sidebar,
          builder: (context, _) =>
              FolioSidebar(controller: ctrl, onSelectThreadComplete: () {}),
        ),
        const FolioDivider(vertical: true),
      ],
    );
    final baseLayout = ColoredBox(
      color: theme.bgCanvas,
      child: isWide
          ? ValueListenableBuilder<bool>(
              valueListenable: ctrl.sidebarOpenNotifier,
              child: mainArea,
              builder: (context, open, child) => SidebarDock(
                open: open,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                minDockedContentWidth: theme.typography.readingWidthPx,
                onDismissOverlay: ctrl.toggleSidebar,
                sidebar: desktopSidebar,
                child: child!,
              ),
            )
          : ListenableSelector<(bool, bool)>(
              listenable: ctrl.stores.modal,
              selector: () => (
                !ctrl.settingsOpen && !_isModalOpen(ctrl, canDockInspector),
                ctrl.reduceMotionOverride,
              ),
              child: ColoredBox(color: theme.bgCanvas, child: mainArea),
              builder: (context, m, body) => InteractiveSidebarHost(
                controller: _mobileSidebarCtrl,
                gestureEnabled: m.$1,
                reduceMotionOverride: m.$2,
                sidebar: ListenableBuilder(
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
            ),
    );

    final shellStack = Stack(
      fit: StackFit.expand,
      children: [
        ListenableSelector<(bool, bool)>(
          listenable: ctrl.stores.modal,
          selector: () =>
              (ctrl.settingsOpen, _isModalOpen(ctrl, canDockInspector)),
          child: baseLayout,
          builder: (context, s, base) => s.$1
              ? ListenableBuilder(
                  listenable: ctrl,
                  builder: (context, _) => SettingsWorkspace(
                    controller: ctrl,
                    onRegisterBackHandler: _registerSettingsBackHandler,
                  ),
                )
              : ExcludeSemantics(
                  excluding: s.$2,
                  child: ExcludeFocus(excluding: s.$2, child: base!),
                ),
        ),
        FolioModalOverlays(
          controller: ctrl,
          isWide: isWide,
          canDockInspector: canDockInspector,
          onTriggerSearch: _openSearchAndFocus,
        ),
        ValueListenableBuilder<ToastMessage?>(
          valueListenable: ctrl.toast,
          builder: (context, toast, _) => toast == null
              ? const SizedBox.shrink()
              : FolioToastBanner(
                  key: ValueKey<Object>(
                    Object.hash(toast.key, toast.args?.length),
                  ),
                  message: l10n.t(
                    toast.key,
                    resolveToastArgs(toast.args, l10n),
                  ),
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
                  dismissLabel: l10n.t(L10nKey.shellDismiss),
                  onDismiss: ctrl.dismissToast,
                ),
        ),
      ],
    );

    return ListenableSelector<String>(
      listenable: ctrl.prefs,
      selector: () => ctrl.settings.customShortcutsJson,
      child: Actions(
        actions: _shellActions,
        child: FocusScope(autofocus: true, child: shellStack),
      ),
      builder: (context, _, child) =>
          Shortcuts(shortcuts: _shortcutsFor(ctrl), child: child!),
    );
  }

  Widget _trailingDock(
    bool open,
    bool reduceMotionOverride,
    WidgetBuilder paneBuilder,
    VoidCallback onDismiss,
    Widget child,
  ) => SidebarDock(
    open: open,
    trailing: true,
    reduceMotionOverride: reduceMotionOverride,
    minDockedContentWidth: 420,
    onDismissOverlay: onDismiss,
    sidebarBuilder: (ctx) => Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const FolioDivider(vertical: true),
        ListenableBuilder(
          listenable: widget.controller,
          builder: (c, _) => paneBuilder(c),
        ),
      ],
    ),
    child: child,
  );

  Widget _buildHeader(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required bool isWide,
  }) {
    final active = ctrl.activeThread;
    final modelDisplay = ctrl.activeProviderModelDisplay;
    final hasProvider = ctrl.hasConfiguredProvider;
    final activeProv = ctrl.activeProvider;

    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: BistreSpacing.s16,
        vertical: 8,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          LayoutBuilder(
            builder: (context, headerConstraints) {
              // At >= 135% text in a narrow effective width (width / text scale < 600 px),
              // secondary actions stack below a full-width title.
              final scale = textScaleOf(context);
              final headerW = headerConstraints.maxWidth;
              final stackActions =
                  scale >= kHeaderStackTextScale && headerW / scale < 600;
              final modelSubtitle = hasProvider && activeProv != null
                  ? l10n.t(L10nKey.shellModelOnProvider, <String, Object?>{
                      'model': l10n.isolate(modelDisplay),
                      'provider': l10n.isolate(activeProv.name),
                    })
                  : null;
              // Single top bar (DESIGN §10): title with the model as an interactive
              // subtitle; trailing new chat, Studio, and settings. Mode, branches, inspector,
              // search, and the palette live in the composer, Ctrl+K, and shortcuts.
              final leading = <Widget>[
                // The one sidebar toggle, always first in the header, open or closed.
                ListenableBuilder(
                  listenable: Listenable.merge(<Listenable>[
                    ctrl.sidebarOpenNotifier,
                    _mobileSidebarCtrl.openNotifier,
                  ]),
                  builder: (_, _) => BistreIconButton(
                    icon: BistreUiIcon.sidebar,
                    color:
                        (isWide
                            ? ctrl.sidebarOpenNotifier.value
                            : _mobileSidebarCtrl.openNotifier.value)
                        ? theme.inkPrimary
                        : theme.inkSecondary,
                    semanticsLabel: l10n.t(L10nKey.sidebarToggle),
                    onPressed: _toggleSidebarAdaptive,
                  ),
                ),
                const SizedBox(width: BistreSpacing.s8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      HeaderTitleRow(active: active, controller: ctrl),
                      // The one model picker: `model on Provider ▾` under the title.
                      if (modelSubtitle != null)
                        FolioOverlay(
                          controller: _providerPopoverCtrl,
                          overlayBuilder: (_) => ModelPickerPopover(
                            controller: ctrl,
                            link: _providerPillLink,
                            anchorKey: _providerPillKey,
                            onDismiss: _providerPopoverCtrl.hide,
                          ),
                          child: CompositedTransformTarget(
                            key: _providerPillKey,
                            link: _providerPillLink,
                            child: HeaderPressable(
                              semanticsLabel: modelSubtitle,
                              onPressed: _providerPopoverCtrl.toggle,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: InkText(
                                      modelSubtitle,
                                      role: InkTextRole.captionMeta,
                                      color: theme.inkSecondary,
                                      maxLines: stackActions || !isWide ? 2 : 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  BistreIcon(
                                    BistreUiIcon.chevronDown,
                                    size: 11,
                                    color: theme.inkMuted,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ];
              final openTabCount = ctrl.openTabs.length;
              final bgStreaming = ctrl.backgroundStreamingCount;
              // Desktop sidebar already houses New chat and Settings when open; keep them in
              // the header only when the sidebar is collapsed. Phone header stays at 3 items
              // (Menu, Title/Model, New chat; Studio and Settings live in the drawer).
              List<Widget> buildTrailing(bool sidebarOpen) => <Widget>[
                if (!isWide && (openTabCount > 1 || bgStreaming > 0)) ...[
                  CompactTabBadge(
                    count: openTabCount,
                    backgroundStreaming: bgStreaming > 0,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                    semanticsLabel: l10n.t(
                      L10nKey.shellTabsCount,
                      <String, Object?>{'count': openTabCount},
                    ),
                    onPressed: ctrl.openTabSwitcher,
                  ),
                  const SizedBox(width: 4),
                ],
                if (!isWide || !sidebarOpen)
                  BistreIconButton(
                    icon: BistreUiIcon.newChat,
                    semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
                    onPressed: () => unawaited(ctrl.createNewFolio()),
                  ),
                if (isWide)
                  BistreIconButton(
                    icon: BistreUiIcon.server,
                    active: ctrl.studioPaneOpen,
                    semanticsLabel: l10n.t(L10nKey.studioTitle),
                    onPressed: ctrl.toggleStudioPane,
                  ),
                if (isWide && !sidebarOpen)
                  BistreIconButton(
                    icon: BistreUiIcon.settings,
                    semanticsLabel: l10n.t(L10nKey.sidebarSettings),
                    onPressed: ctrl.openSettings,
                  ),
              ];
              return ValueListenableBuilder<bool>(
                valueListenable: ctrl.sidebarOpenNotifier,
                builder: (context, sidebarOpen, _) {
                  final trailing = buildTrailing(sidebarOpen);
                  final leadingRow = SidebarDockSlideFollower(
                    leadingFactor: 1.0,
                    child: Row(children: leading),
                  );
                  if (stackActions) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        leadingRow,
                        const SizedBox(height: BistreSpacing.s4),
                        // Wrap (not Row) so very large text never overflows; flex wrappers
                        // only matter inside the single-row layout.
                        Wrap(
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          runSpacing: BistreSpacing.s4,
                          children: <Widget>[
                            for (final w in trailing)
                              w is Flexible ? w.child : w,
                          ],
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: leadingRow),
                      const SizedBox(width: BistreSpacing.s8),
                      ...trailing,
                    ],
                  );
                },
              );
            },
          ),
          if (isWide) ...[
            const SizedBox(height: BistreSpacing.s4),
            ChatTabStrip(controller: ctrl),
          ],
          if (ctrl.searchPanelOpen)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s8),
              child: FolioFadeSlide(
                beginOffset: const Offset(0, -0.15),
                reduceMotionOverride: ctrl.reduceMotionOverride,
                child: ListenableBuilder(
                  // Search keystrokes and results rebuild only this bar (and the feed).
                  listenable: ctrl.search,
                  builder: (context, _) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              minWidth: 180,
                              maxWidth: (MediaQuery.sizeOf(context).width - 64)
                                  .clamp(180.0, 420.0),
                            ),
                            child: QuillInput(
                              controller: _searchController,
                              focusNode: _searchFocus,
                              placeholder: l10n.t(
                                L10nKey.shellSearchPlaceholder,
                              ),
                              maxLines: 1,
                              submitOnEnter: false,
                              onSubmitted: () {},
                              onChanged: (q) => unawaited(ctrl.updateSearch(q)),
                            ),
                          ),
                          InkChip(
                            label: l10n.t(L10nKey.chatSearchThreadScope),
                            selected: !ctrl.searchAllThreads,
                            onSelected: () => ctrl.setSearchAllThreads(false),
                          ),
                          InkChip(
                            label: l10n.t(L10nKey.chatSearchAllScope),
                            selected: ctrl.searchAllThreads,
                            onSelected: () => ctrl.setSearchAllThreads(true),
                          ),
                          BistreIconButton(
                            icon: BistreUiIcon.close,
                            size: 14,
                            dimension: 30,
                            semanticsLabel: l10n.t(L10nKey.shellClose),
                            onPressed: _toggleSearch,
                          ),
                        ],
                      ),
                      if (ctrl.searchQuery.isNotEmpty)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(top: 6),
                          child: InkText(
                            l10n.t(
                              L10nKey.shellSearchResults,
                              <String, Object?>{
                                'count': ctrl.searchHits.length,
                              },
                            ),
                            role: InkTextRole.captionMeta,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
