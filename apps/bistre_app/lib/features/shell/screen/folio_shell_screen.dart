import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineSearchHit;
import '../../../design/controls/resize_divider.dart';
import '../../../design/layout/label_control_layout.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/sidebar_drawer_host.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../chat/composer/folio_composer.dart';
import '../../chat/feed/folio_message_feed.dart';
import '../../settings/shell/settings_workspace.dart';
import '../../sidebar/folio_sidebar.dart';
import '../../sidebar/folio_sidebar_branch_tree.dart';
import '../../studio/runs_dock_panel.dart';
import '../chrome/chat_header_actions.dart';
import '../chrome/shortcut_combo.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_overlays.dart';
import 'folio_shell_parts.dart';
import 'shell_layout_state.dart';

part 'folio_shell_panes.dart';

typedef _ShortcutMaps = ({
  Map<ShortcutActivator, Intent> global,
  Map<ShortcutActivator, Intent> chat,
});

/// Studio Atelier native desktop and mobile workspace shell.
class FolioShellScreen extends StatefulWidget {
  const FolioShellScreen({super.key, required this.controller});

  final FolioController controller;

  @override
  State<FolioShellScreen> createState() => _FolioShellScreenState();
}

class _FolioShellScreenState extends State<FolioShellScreen> {
  final _chatFocusScope = FocusScopeNode(debugLabel: 'folio_chat_scope');
  final _composerFocus = FocusNode();
  final _inlineFind = LazyInlineFindController();
  final _nav = ShellNavigationCoordinator();
  final _chatHeaderDepth = ValueNotifier<double>(0.0);

  bool Function()? _settingsBackHandler;
  bool _hadConfiguredProvider = false,
      _wasSettingsOpen = false,
      _branchesRailDismissed = false,
      _modalOverlaysMounted = false;
  String? _branchesRailThreadId;
  String _globalSearchInitialQuery = '';

  void _dismissBranchesRail() {
    if (!_branchesRailDismissed && mounted) {
      setState(() => _branchesRailDismissed = true);
    }
  }

  void _setChatHeaderDepth(double next) {
    if (_chatHeaderDepth.value == next) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _chatHeaderDepth.value != next) {
          _chatHeaderDepth.value = next;
        }
      });
      return;
    }
    _chatHeaderDepth.value = next;
  }

  String? _cachedShortcutJson;
  _ShortcutMaps? _cachedShortcutMaps;
  VoidCallback? _detachHostListeners;

  late final _shellActions = <Type, Action<Intent>>{
    ShellIntent: CallbackAction<ShellIntent>(
      onInvoke: (i) => _invokeShellAction(i.action),
    ),
  };
  late final _chatActions = <Type, Action<Intent>>{
    ChatIntent: CallbackAction<ChatIntent>(
      onInvoke: (i) => _invokeChatAction(i.action),
    ),
  };

  Object? _invokeShellAction(String action) {
    final c = widget.controller, sc = c.settingsController;
    switch (action) {
      case 'palette':
        sc.toggleCommandPalette();
      case 'settings':
        sc.openSettings();
      case 'shortcuts':
        sc.toggleShortcutsOverlay();
      case 'theme':
        c.toggleTheme();
      case 'escape':
        _handleEscape();
    }
    return null;
  }

  Object? _invokeChatAction(String action) {
    final c = widget.controller;
    if (c.settingsOpen) return null;
    switch (action) {
      case 'new_chat':
        unawaited(c.threadController.createNewFolio());
      case 'sidebar':
        _nav.toggleSidebar(c);
      case 'find_in_chat':
        _openSearchFocused();
      case 'search':
        _toggleGlobalSearch();
      case 'stop_reply':
        if (c.isStreaming)
          unawaited(c.composerDraftController.cancelStreaming());
      case 'toggle_plan_mode':
        final next = c.activeThreadMode == 'plan' ? 'act' : 'plan';
        unawaited(c.threadController.setActiveThreadMode(next));
      case 'jump_prompt':
        c.branchCompareController.jumpToPreviousUserPrompt();
    }
    return null;
  }

  late Listenable _modalGateListenable;
  late Listenable _desktopDockListenable;

  static Listenable _buildModalGateListenable(FolioController c) =>
      c.stores.modal;

  static Listenable _buildDesktopDockListenable(FolioController c) =>
      Listenable.merge(<Listenable>[c.sidebarOpenNotifier, c.stores.workspace]);

  @override
  void initState() {
    super.initState();
    _modalGateListenable = _buildModalGateListenable(widget.controller);
    _desktopDockListenable = _buildDesktopDockListenable(widget.controller);
    _setControllerListeners(widget.controller, attach: true);
    _hadConfiguredProvider = widget.controller.hasConfiguredProvider;
    _detachHostListeners = attachShellHostListeners(
      widget.controller,
      _composerFocus,
      () => mounted,
    );
  }

  void _setControllerListeners(FolioController c, {required bool attach}) {
    if (attach) {
      c.stores.windowTitle.addListener(_syncMaskedWindowTitle);
      c.catalog.composerRevision.addListener(_onProviderReadinessChanged);
    } else {
      c.stores.windowTitle.removeListener(_syncMaskedWindowTitle);
      c.catalog.composerRevision.removeListener(_onProviderReadinessChanged);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMaskedWindowTitle();
  }

  @override
  void didUpdateWidget(covariant FolioShellScreen old) {
    super.didUpdateWidget(old);
    if (old.controller == widget.controller) return;
    _modalGateListenable = _buildModalGateListenable(widget.controller);
    _desktopDockListenable = _buildDesktopDockListenable(widget.controller);
    _setControllerListeners(old.controller, attach: false);
    _setControllerListeners(widget.controller, attach: true);
    _hadConfiguredProvider = widget.controller.hasConfiguredProvider;
    _syncMaskedWindowTitle();
  }

  @override
  void dispose() {
    _setControllerListeners(widget.controller, attach: false);
    _detachHostListeners?.call();
    _nav.dispose();
    _chatFocusScope.dispose();
    _composerFocus.dispose();
    _inlineFind.dispose();
    _chatHeaderDepth.dispose();
    super.dispose();
  }

  void _onProviderReadinessChanged() {
    final c = widget.controller;
    final becameReady = !_hadConfiguredProvider && c.hasConfiguredProvider;
    _hadConfiguredProvider = c.hasConfiguredProvider;
    if (!becameReady || c.settingsOpen) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !c.settingsOpen && c.hasConfiguredProvider) {
        _composerFocus.requestFocus();
      }
    });
  }

  void _syncMaskedWindowTitle() {
    if (!mounted) return;
    final l10n = context
        .getInheritedWidgetOfExactType<BistreLocalizations>()
        ?.notifier;
    if (l10n != null) {
      widget.controller.settingsController.syncPrivacyWindowTitle(
        appTitle: l10n.t(L10nKey.appTitle),
      );
    }
  }

  void _handleEscape() {
    final ctrl = widget.controller;
    final action = resolveShellEscapeAction(
      hasAnchoredPopover: AnchoredPopoverRegistry.dismissTop(),
      settingsOpen: ctrl.settingsOpen,
      hasSettingsSubpage:
          ctrl.settingsOpen && (_settingsBackHandler?.call() ?? false),
      hasActiveModal: hasShellModalOverlayOpen(ctrl),
      mobileDrawerOpen: !_nav.isWide && _nav.mobileDrawer.isOpenOrOpening,
    );
    if (action == ShellBackAction.dismissPopover ||
        action == ShellBackAction.settingsSubpage) {
      return;
    }
    if (action == ShellBackAction.closeMobileDrawer) {
      _nav.mobileDrawer.close();
      return;
    }
    final wasSearch = ctrl.searchPanelOpen;
    ctrl.settingsController.handleEscape();
    if (wasSearch && !ctrl.searchPanelOpen) _inlineFind.clear();
  }

  void _focusSearchNextFrame() => WidgetsBinding.instance.addPostFrameCallback(
    (_) => mounted ? _inlineFind.requestFocus() : null,
  );

  void _dismissInlineFind() {
    if (mounted && !widget.controller.searchPanelOpen) _inlineFind.dispose();
  }

  void _openSearchFocused() {
    final ctrl = widget.controller, sc = ctrl.settingsController;
    _inlineFind.ensure(animate: !ctrl.searchPanelOpen);
    ctrl.searchPanelOpen ? sc.closeSettings() : sc.toggleSearchPanel();
    _focusSearchNextFrame();
  }

  void _toggleSearch() {
    final ctrl = widget.controller;
    if (!ctrl.searchPanelOpen) _inlineFind.ensure(animate: true);
    ctrl.settingsController.toggleSearchPanel();
    ctrl.searchPanelOpen ? _focusSearchNextFrame() : _inlineFind.clear();
  }

  void _toggleGlobalSearch() {
    _globalSearchInitialQuery = '';
    widget.controller.settingsController.toggleGlobalSearch();
  }

  void _openGlobalSearchFromInlineFind() {
    final ctrl = widget.controller, sc = ctrl.settingsController;
    _globalSearchInitialQuery = _inlineFind.controller?.text.trim() ?? '';
    _inlineFind.clear();
    if (ctrl.searchPanelOpen) sc.toggleSearchPanel();
    sc.openGlobalSearch();
  }

  _ShortcutMaps _shortcutMapsFor(FolioController ctrl) {
    final json = ctrl.settings.customShortcutsJson;
    if (_cachedShortcutMaps != null && _cachedShortcutJson == json) {
      return _cachedShortcutMaps!;
    }
    _cachedShortcutJson = json;
    return _cachedShortcutMaps = buildShellShortcutMaps(ctrl);
  }

  void _handleSelectGlobalSearchHit(EngineSearchHit hit, String query) {
    _globalSearchInitialQuery = '';
    final searchCtrl = _inlineFind.ensure(animate: true);
    searchCtrl.text = query;
    searchCtrl.selection = TextSelection.collapsed(offset: query.length);
    unawaited(
      widget.controller.threadSearchController.seedInlineFindFromGlobalHit(
        query: query,
        threadId: hit.threadId,
        nodeId: hit.nodeId,
      ),
    );
  }

  Widget _shortcutsScope(
    FolioController ctrl, {
    required bool global,
    required Widget child,
  }) => ListenableSelector<String>(
    listenable: ctrl.prefs,
    selector: () => ctrl.settings.customShortcutsJson,
    child: child,
    builder: (_, _, c) {
      final maps = _shortcutMapsFor(ctrl);
      return Shortcuts(shortcuts: global ? maps.global : maps.chat, child: c!);
    },
  );

  ShellLayoutSnapshot _resolveSnap(
    FolioController ctrl, {
    bool? isWide,
    bool? canDock,
  }) => ShellLayoutSnapshot.resolve(
    controller: ctrl,
    isWide: isWide ?? _nav.isWide,
    canDockInspector: canDock ?? _nav.canDockInspector,
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final ctrl = widget.controller;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && mounted) {
          _nav.handleBack(
            ctrl,
            settingsBackHandler: _settingsBackHandler,
            onCloseSearch: _toggleSearch,
            includeDesktopPanels: true,
          );
        }
      },
      child: buildBootStateGate(
        ctrl,
        readyBuilder: (context) => ViewportLayoutScope(
          child: Builder(
            builder: (scopedContext) =>
                _buildReadyShell(scopedContext, theme, l10n, ctrl),
          ),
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
    final workspace = _buildWorkspaceColumn(ctrl);
    final mainArea = BistreScaffold(
      showHeaderDivider: false,
      header: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (context, _) => bistreColumn([
          _buildShellHeader(context, theme, l10n, ctrl),
          buildFolioShellBanners(theme, l10n, ctrl),
        ]),
      ),
      body: Column(
        children: [
          ListenableBuilder(
            listenable: ctrl.stores.header,
            builder: (context, _) =>
                buildFloatingUpdatePillOverlay(theme, l10n, ctrl),
          ),
          Expanded(child: workspace),
        ],
      ),
      footer: const SizedBox.shrink(),
    );
    final baseLayout = _buildBaseLayout(theme, l10n, ctrl, mainArea);
    final chatScoped = _shortcutsScope(
      ctrl,
      global: false,
      child: Actions(
        actions: _chatActions,
        child: FocusScope(
          node: _chatFocusScope,
          autofocus: true,
          child: baseLayout,
        ),
      ),
    );
    final shellStack = Stack(
      fit: StackFit.expand,
      children: [
        _buildSurfaceSwitch(ctrl, chatScoped),
        Builder(
          builder: (context) {
            final canDock = ViewportLayoutScope.canDockInspectorOf(context);
            return ListenableSelector<bool>(
              listenable: _modalGateListenable,
              selector: () {
                if (!_modalOverlaysMounted &&
                    (hasShellModalOverlayOpen(ctrl) ||
                        (!canDock && ctrl.settingsController.workbenchOpen))) {
                  _modalOverlaysMounted = true;
                }
                return _modalOverlaysMounted;
              },
              builder: (_, mountedOverlays, _) => mountedOverlays
                  ? buildFolioModalOverlays(
                      controller: ctrl,
                      canDockInspector: canDock,
                      onTriggerFindInChat: _openSearchFocused,
                      onTriggerSearch: _toggleGlobalSearch,
                      onToggleSidebar: () => _nav.toggleSidebar(ctrl),
                      onSelectGlobalSearchHit: _handleSelectGlobalSearchHit,
                      globalSearchInitialQuery: _globalSearchInitialQuery,
                    )
                  : const SizedBox.shrink(),
            );
          },
        ),
        buildFolioToastOverlay(theme, l10n, ctrl),
      ],
    );
    return _shortcutsScope(
      ctrl,
      global: true,
      child: Actions(
        actions: _shellActions,
        child: FocusScope(autofocus: true, child: shellStack),
      ),
    );
  }

  Widget _buildSurfaceSwitch(FolioController ctrl, Widget chatScoped) =>
      Builder(
        builder: (context) {
          final canDock = ViewportLayoutScope.canDockInspectorOf(context);
          _nav.syncCanDockInspector(canDock);
          return ListenableSelector<(bool, bool)>(
            listenable: ctrl.stores.modal,
            selector: () {
              final snap = _resolveSnap(ctrl, canDock: canDock);
              return (snap.isSettingsOpen, snap.excludeWorkspaceSubtree);
            },
            child: chatScoped,
            builder: (_, state, base) {
              final (settingsOpen, excludeWorkspace) = state;
              if (!_wasSettingsOpen && settingsOpen) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && widget.controller.settingsOpen) {
                    while (AnchoredPopoverRegistry.dismissTop()) {}
                  }
                });
              }
              if (_wasSettingsOpen && !excludeWorkspace) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted &&
                      !_chatFocusScope.hasFocus &&
                      !_resolveSnap(widget.controller)
                          .excludeWorkspaceSubtree) {
                    _chatFocusScope.requestFocus();
                  }
                });
              }
              _wasSettingsOpen = settingsOpen;
              return FolioSurfaceDeck.overlay(
                base: base!,
                overlayOpen: settingsOpen,
                excludeBaseSubtree: excludeWorkspace,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                overlayBuilder: (_) => ListenableBuilder(
                  listenable: ctrl.stores.settings,
                  builder: (_, _) => SettingsWorkspace(
                    controller: ctrl,
                    onRegisterBackHandler: (h) => _settingsBackHandler = h,
                  ),
                ),
              );
            },
          );
        },
      );
}
