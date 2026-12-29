import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineSearchHit;
import '../../../design/controls/resize_divider.dart';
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
import '../../studio/runs_dock_panel.dart';
import '../../subagents/subagent_live_drawer.dart';
import '../../subagents/subagent_overlay_coordinator.dart';
import '../chrome/chat_header_actions.dart';
import '../chrome/inline_find_bar.dart';
import '../chrome/shortcut_combo.dart';
import '../controller/folio_controller.dart';
import 'folio_shell_overlays.dart';
import 'folio_shell_parts.dart';
import 'shell_layout_state.dart';

class _ShellIntent extends Intent {
  const _ShellIntent(this.action);
  final String action;
}

class _ChatIntent extends Intent {
  const _ChatIntent(this.action);
  final String action;
}

/// Studio Atelier native desktop and mobile workspace driven by
/// [ShellLayoutSnapshot] and [ShellNavigationCoordinator].
class FolioShellScreen extends StatefulWidget {
  const FolioShellScreen({super.key, required this.controller});

  final FolioController controller;

  @override
  State<FolioShellScreen> createState() => _FolioShellScreenState();
}

class _FolioShellScreenState extends State<FolioShellScreen> {
  static const Set<String> _globalShortcutIds = {
    'palette',
    'settings',
    'shortcuts',
    'theme',
  };

  final _chatFocusScope = FocusScopeNode(debugLabel: 'folio_chat_scope');
  final _composerFocus = FocusNode();
  final _searchFocus = FocusNode();
  final _searchController = TextEditingController();
  final _nav = ShellNavigationCoordinator();

  bool Function()? _settingsBackHandler;
  bool _hadConfiguredProvider = false;
  bool _wasSettingsOpen = false;
  String _globalSearchInitialQuery = '';
  String? _cachedShortcutJson;
  ({
    Map<ShortcutActivator, Intent> global,
    Map<ShortcutActivator, Intent> chat,
  })?
  _cachedShortcutMaps;
  VoidCallback? _detachHostListeners;

  late final _shellActions = <Type, Action<Intent>>{
    _ShellIntent: CallbackAction<_ShellIntent>(
      onInvoke: (i) => _invokeShellAction(i.action),
    ),
  };
  late final _chatActions = <Type, Action<Intent>>{
    _ChatIntent: CallbackAction<_ChatIntent>(
      onInvoke: (i) => _invokeChatAction(i.action),
    ),
  };

  Object? _invokeShellAction(String action) {
    final c = widget.controller;
    (<String, VoidCallback>{
      'palette': c.toggleCommandPalette,
      'settings': c.openSettings,
      'shortcuts': c.toggleShortcutsOverlay,
      'theme': c.toggleTheme,
      'escape': _handleEscape,
    })[action]?.call();
    return null;
  }

  Object? _invokeChatAction(String action) {
    final c = widget.controller;
    if (c.settingsOpen) return null;
    (<String, VoidCallback>{
      'new_chat': () => unawaited(c.createNewFolio()),
      'sidebar': () => _nav.toggleSidebar(c),
      'find_in_chat': _openSearchAndFocus,
      'search': _toggleGlobalSearch,
      'stop_reply': () => c.isStreaming
          ? unawaited(c.composerDraftController.cancelStreaming())
          : null,
      'toggle_plan_mode': () => unawaited(
        c.threadController.setActiveThreadMode(
          c.activeThreadMode == 'plan' ? 'act' : 'plan',
        ),
      ),
      'jump_prompt': c.jumpToPreviousUserPrompt,
    })[action]?.call();
    return null;
  }

  @override
  void initState() {
    super.initState();
    _attachController(widget.controller);
    _detachHostListeners = attachShellHostListeners(
      widget.controller,
      _composerFocus,
      () => mounted,
    );
  }

  void _attachController(FolioController c) {
    c.stores.windowTitle.addListener(_syncMaskedWindowTitle);
    c.catalog.composerRevision.addListener(_onProviderReadinessChanged);
    _hadConfiguredProvider = c.hasConfiguredProvider;
  }

  void _detachController(FolioController c) {
    c.stores.windowTitle.removeListener(_syncMaskedWindowTitle);
    c.catalog.composerRevision.removeListener(_onProviderReadinessChanged);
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
      _detachController(old.controller);
      _attachController(widget.controller);
      _syncMaskedWindowTitle();
    }
  }

  @override
  void dispose() {
    _detachController(widget.controller);
    _detachHostListeners?.call();
    _nav.dispose();
    _chatFocusScope.dispose();
    _composerFocus.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onProviderReadinessChanged() {
    final hasProvider = widget.controller.hasConfiguredProvider;
    final becameReady = !_hadConfiguredProvider && hasProvider;
    _hadConfiguredProvider = hasProvider;
    if (!becameReady || widget.controller.settingsOpen) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          !widget.controller.settingsOpen &&
          widget.controller.hasConfiguredProvider) {
        _composerFocus.requestFocus();
      }
    });
  }

  void _syncMaskedWindowTitle() {
    final l10n = mounted
        ? context.getInheritedWidgetOfExactType<BistreLocalizations>()?.notifier
        : null;
    if (l10n != null) {
      widget.controller.syncPrivacyWindowTitle(
        appTitle: l10n.t(L10nKey.appTitle),
      );
    }
  }

  void _handleBackNavigation() {
    if (!mounted) return;
    _nav.handleBack(
      widget.controller,
      settingsBackHandler: _settingsBackHandler,
      onCloseSearch: _toggleSearch,
      includeDesktopPanels: true,
    );
  }

  void _handleEscape() {
    final ctrl = widget.controller;
    final action = resolveShellEscapeAction(
      hasAnchoredPopover: AnchoredPopoverRegistry.dismissTop(),
      settingsOpen: ctrl.settingsOpen,
      hasSettingsSubpage:
          ctrl.settingsOpen && (_settingsBackHandler?.call() ?? false),
      mobileDrawerOpen: !_nav.isWide && _nav.mobileDrawer.isOpenOrOpening,
    );
    switch (action) {
      case ShellBackAction.dismissPopover:
      case ShellBackAction.settingsSubpage:
        return;
      case ShellBackAction.closeMobileDrawer:
        _nav.mobileDrawer.close();
        return;
      case _:
        final wasSearch = ctrl.searchPanelOpen;
        ctrl.handleEscape();
        if (wasSearch && !ctrl.searchPanelOpen) _searchController.clear();
    }
  }

  void _focusSearchNextFrame() => WidgetsBinding.instance.addPostFrameCallback(
    (_) => mounted ? _searchFocus.requestFocus() : null,
  );

  void _openSearchAndFocus() {
    final ctrl = widget.controller;
    if (!ctrl.searchPanelOpen) {
      ctrl.toggleSearchPanel();
    } else {
      ctrl.closeSettings();
    }
    _focusSearchNextFrame();
  }

  void _toggleSearch() {
    final ctrl = widget.controller..toggleSearchPanel();
    ctrl.searchPanelOpen ? _focusSearchNextFrame() : _searchController.clear();
  }

  void _toggleGlobalSearch() {
    _globalSearchInitialQuery = '';
    widget.controller.toggleGlobalSearch();
  }

  void _openGlobalSearchFromInlineFind() {
    final ctrl = widget.controller;
    _globalSearchInitialQuery = _searchController.text.trim();
    _searchController.clear();
    if (ctrl.searchPanelOpen) ctrl.toggleSearchPanel();
    ctrl.openGlobalSearch();
  }

  static ({
    Map<ShortcutActivator, Intent> global,
    Map<ShortcutActivator, Intent> chat,
  })
  _buildShortcutMaps(FolioController ctrl) {
    final global = <ShortcutActivator, Intent>{
      const SingleActivator(LogicalKeyboardKey.escape): const _ShellIntent(
        'escape',
      ),
    };
    final chat = <ShortcutActivator, Intent>{};
    for (final spec in ShortcutActionSpec.defaults) {
      final act = ShortcutCombo.parse(ctrl.shortcutFor(spec.id));
      if (act == null) continue;
      if (_globalShortcutIds.contains(spec.id)) {
        global[act] = _ShellIntent(spec.id);
      } else {
        chat[act] = _ChatIntent(spec.id);
      }
    }
    return (global: global, chat: chat);
  }

  ({Map<ShortcutActivator, Intent> global, Map<ShortcutActivator, Intent> chat})
  _shortcutMapsFor(FolioController ctrl) {
    final json = ctrl.settings.customShortcutsJson;
    if (_cachedShortcutMaps != null && _cachedShortcutJson == json) {
      return _cachedShortcutMaps!;
    }
    _cachedShortcutJson = json;
    return _cachedShortcutMaps = _buildShortcutMaps(ctrl);
  }

  void _focusQuote(ValueChanged<String> quote, String content) {
    quote(content);
    _composerFocus.requestFocus();
  }

  void _handleSelectGlobalSearchHit(EngineSearchHit hit, String query) {
    _globalSearchInitialQuery = '';
    _searchController.text = query;
    _searchController.selection = TextSelection.collapsed(offset: query.length);
    unawaited(
      widget.controller.threadSearchController.seedInlineFindFromGlobalHit(
        query: query,
        threadId: hit.threadId,
        nodeId: hit.nodeId,
      ),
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
    final panes = _buildTrailingInspectorHost(l10n, ctrl, workspace);
    final mainArea = BistreScaffold(
      showHeaderDivider: false,
      header: ListenableBuilder(
        listenable: ctrl.stores.header,
        builder: (context, _) => bistreColumn([
          _buildHeader(context, theme, l10n, ctrl),
          buildFolioShellBanners(theme, l10n, ctrl),
        ]),
      ),
      body: panes,
      footer: const SizedBox.shrink(),
    );

    final desktopSidebar = _buildDesktopSidebar(l10n, ctrl);
    final baseLayout = ColoredBox(
      color: theme.bgCanvas,
      child: Builder(
        builder: (context) {
          final isWide = ViewportLayoutScope.isWideOf(context);
          _nav.syncIsWide(isWide);
          if (isWide) {
            return ValueListenableBuilder<bool>(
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
            );
          }
          return ListenableSelector<(bool, bool)>(
            listenable: ctrl.stores.modal,
            selector: () {
              final snap = ShellLayoutSnapshot.resolve(
                controller: ctrl,
                isWide: false,
                canDockInspector: _nav.canDockInspector,
              );
              return (!snap.excludeWorkspaceSubtree, snap.reduceMotion);
            },
            child: ColoredBox(color: theme.bgCanvas, child: mainArea),
            builder: (context, m, body) => InteractiveSidebarHost(
              controller: _nav.mobileDrawer,
              gestureEnabled: m.$1,
              reduceMotionOverride: m.$2,
              sidebarBuilder: (_) => ListenableBuilder(
                listenable: ctrl.stores.sidebar,
                builder: (_, _) => FolioSidebar(
                  controller: ctrl,
                  width: double.infinity,
                  onSelectThreadComplete: _nav.mobileDrawer.close,
                  onCloseSidebar: _nav.mobileDrawer.close,
                ),
              ),
              child: body!,
            ),
          );
        },
      ),
    );

    final chatScoped = ListenableSelector<String>(
      listenable: ctrl.prefs,
      selector: () => ctrl.settings.customShortcutsJson,
      child: Actions(
        actions: _chatActions,
        child: FocusScope(
          node: _chatFocusScope,
          autofocus: true,
          child: baseLayout,
        ),
      ),
      builder: (_, _, child) =>
          Shortcuts(shortcuts: _shortcutMapsFor(ctrl).chat, child: child!),
    );

    final shellStack = Stack(
      fit: StackFit.expand,
      children: [
        _buildSurfaceSwitch(ctrl, chatScoped),
        Builder(
          builder: (context) => buildFolioModalOverlays(
            controller: ctrl,
            canDockInspector: ViewportLayoutScope.canDockInspectorOf(context),
            onTriggerFindInChat: _openSearchAndFocus,
            onTriggerSearch: _toggleGlobalSearch,
            onToggleSidebar: () => _nav.toggleSidebar(ctrl),
            onSelectGlobalSearchHit: _handleSelectGlobalSearchHit,
            globalSearchInitialQuery: _globalSearchInitialQuery,
          ),
        ),
        buildFolioToastOverlay(theme, l10n, ctrl),
      ],
    );

    return ListenableSelector<String>(
      listenable: ctrl.prefs,
      selector: () => ctrl.settings.customShortcutsJson,
      child: SubagentOverlayHost(
        controller: ctrl,
        hostDrawerFallback: false,
        child: Actions(
          actions: _shellActions,
          child: FocusScope(autofocus: true, child: shellStack),
        ),
      ),
      builder: (_, _, child) =>
          Shortcuts(shortcuts: _shortcutMapsFor(ctrl).global, child: child!),
    );
  }

  Widget _buildWorkspaceColumn(FolioController ctrl) {
    final feedLeaf = ListenableBuilder(
      listenable: ctrl.stores.feed,
      builder: (_, _) => FolioMessageFeed(
        controller: ctrl,
        onReplyToPassage: (s) =>
            _focusQuote(ctrl.composerDraftController.replyToPassage, s),
        onQuoteSelection: (s) =>
            _focusQuote(ctrl.composerDraftController.quoteSelectedText, s),
        onFocusComposer: _composerFocus.requestFocus,
      ),
    );
    final composerLeaf = RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.stores.composer,
        builder: (_, _) =>
            FolioComposer(controller: ctrl, focusNode: _composerFocus),
      ),
    );
    return ListenableSelector<bool>(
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
  }

  Widget _buildSurfaceSwitch(FolioController ctrl, Widget chatScoped) =>
      Builder(
        builder: (context) {
          final canDock = ViewportLayoutScope.canDockInspectorOf(context);
          _nav.syncCanDockInspector(canDock);
          return ListenableSelector<(bool, bool)>(
            listenable: ctrl.stores.modal,
            selector: () {
              final snap = ShellLayoutSnapshot.resolve(
                controller: ctrl,
                isWide: _nav.isWide,
                canDockInspector: canDock,
              );
              return (snap.isSettingsOpen, snap.excludeWorkspaceSubtree);
            },
            child: chatScoped,
            builder: (_, state, base) {
              final (settingsOpen, excludeWorkspace) = state;
              if (_wasSettingsOpen && !excludeWorkspace) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted || _chatFocusScope.hasFocus) return;
                  final current = ShellLayoutSnapshot.resolve(
                    controller: widget.controller,
                    isWide: _nav.isWide,
                    canDockInspector: _nav.canDockInspector,
                  );
                  if (!current.excludeWorkspaceSubtree) {
                    _chatFocusScope.requestFocus();
                  }
                });
              }
              _wasSettingsOpen = settingsOpen;
              return Stack(
                fit: StackFit.expand,
                children: [
                  Offstage(
                    offstage: settingsOpen,
                    child: TickerMode(
                      enabled: !settingsOpen,
                      child: excludeInertSubtree(
                        excluding: excludeWorkspace,
                        child: FolioSwitchTransition(
                          transitionKey: settingsOpen,
                          beginOffset: const Offset(0, -0.012),
                          beginOpacity: 0.15,
                          duration: BistreMotion.arriving,
                          reduceMotionOverride: ctrl.reduceMotionOverride,
                          child: base!,
                        ),
                      ),
                    ),
                  ),
                  if (settingsOpen)
                    ListenableBuilder(
                      listenable: ctrl.stores.settings,
                      builder: (_, _) => SettingsWorkspace(
                        controller: ctrl,
                        onRegisterBackHandler: (h) => _settingsBackHandler = h,
                      ),
                    ),
                ],
              );
            },
          );
        },
      );

  Widget _buildTrailingInspectorHost(
    BistreLocalizationController l10n,
    FolioController ctrl,
    Widget workspace,
  ) => Builder(
    builder: (context) {
      final canDock = ViewportLayoutScope.canDockInspectorOf(context);
      return ListenableSelector<(ShellTrailingPanel, bool)>(
        listenable: ctrl.stores.panes,
        selector: () {
          final snap = ShellLayoutSnapshot.resolve(
            controller: ctrl,
            isWide: true,
            canDockInspector: canDock,
          );
          return (snap.trailingPanel, snap.reduceMotion);
        },
        child: workspace,
        builder: (_, state, ws) {
          final (panel, reduceMotion) = state;
          final docked = panel.isDocked ? panel : const ShellTrailingNone();
          final (
            open,
            widthNotifier,
            defaultW,
            minW,
            maxW,
            dividerKey,
            label,
            paneBuilder,
            onDismiss,
          ) = switch (docked) {
            ShellTrailingSubagent(:final run) => (
              true,
              _nav.subagentWidth,
              BistreSpacing.subagentDockedWidth,
              BistreSpacing.subagentDockedMinWidth,
              BistreSpacing.subagentDockedMaxWidth,
              const ValueKey<String>('shell.subagent_resize_divider'),
              l10n.t(L10nKey.shellResizeDrawer),
              (BuildContext ctx, double w) => SubagentLiveDrawer(
                key: ValueKey<String>(effectiveSubRunId(run)),
                controller: ctrl,
                run: run,
                docked: true,
                dockedWidth: w,
                onClose: ctrl.closeSubagentDrawer,
                onOpenConflict: (liveRun) => unawaited(
                  SubagentOverlayCoordinator.openConflictSheet(ctx, liveRun),
                ),
              ),
              ctrl.closeSubagentDrawer,
            ),
            ShellTrailingWorkbench() || ShellTrailingNone() => (
              docked is ShellTrailingWorkbench,
              _nav.workbenchWidth,
              BistreSpacing.workbenchWidth,
              BistreSpacing.workbenchMinWidth,
              BistreSpacing.workbenchMaxWidth,
              const ValueKey<String>('shell.workbench_resize_divider'),
              l10n.t(L10nKey.shellResizeWorkbench),
              (BuildContext _, double w) =>
                  RunsDockPanel(controller: ctrl, width: w),
              ctrl.closeWorkbench,
            ),
          };
          return SidebarDock(
            open: open,
            trailing: true,
            reduceMotionOverride: reduceMotion,
            minDockedContentWidth: 420,
            onDismissOverlay: onDismiss,
            sidebarBuilder: (_) => ValueListenableBuilder<double?>(
              valueListenable: widthNotifier,
              builder: (ctx, customW, _) {
                final w = (customW ?? defaultW).clamp(minW, maxW);
                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    bistreRow([
                      const SizedBox(width: 1),
                      paneBuilder(ctx, w),
                    ], crossAxisAlignment: CrossAxisAlignment.stretch),
                    PositionedDirectional(
                      start: 0,
                      top: 0,
                      bottom: 0,
                      child: ResizeDivider(
                        key: dividerKey,
                        width: w,
                        defaultWidth: defaultW,
                        minWidth: minW,
                        maxWidth: maxW,
                        paneSide: ResizePaneSide.trailing,
                        reduceMotionOverride: reduceMotion,
                        semanticsLabel: label,
                        semanticsHint: l10n.t(L10nKey.shellResizeHint),
                        onChanged: (next) => widthNotifier.value =
                            (next - defaultW).abs() < 0.25 ? null : next,
                      ),
                    ),
                  ],
                );
              },
            ),
            child: ws!,
          );
        },
      );
    },
  );

  Widget _buildDesktopSidebar(
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ValueListenableBuilder<double?>(
    valueListenable: _nav.sidebarWidth,
    builder: (context, customWidth, _) {
      final defaultWidth = textScaledWidth(context, BistreSpacing.sidebarWidth);
      final effectiveWidth = (customWidth ?? defaultWidth).clamp(
        BistreSpacing.sidebarMinWidth,
        BistreSpacing.sidebarMaxWidth,
      );
      final sidebarPane = ListenableBuilder(
        listenable: ctrl.stores.sidebar,
        builder: (_, _) => FolioSidebar(
          controller: ctrl,
          width: double.infinity,
          onSelectThreadComplete: () {},
        ),
      );
      return LayoutBuilder(
        builder: (_, constraints) {
          final maxFit = constraints.hasBoundedWidth
              ? math.max(0.0, constraints.maxWidth - 1.0)
              : BistreSpacing.sidebarMaxWidth;
          final fitWidth = math.min(effectiveWidth, maxFit);
          return bistreRow([
            SizedBox(width: fitWidth, child: sidebarPane),
            ResizeDivider(
              key: const ValueKey<String>('shell.sidebar_resize_divider'),
              width: fitWidth,
              defaultWidth: defaultWidth,
              minWidth: BistreSpacing.sidebarMinWidth,
              maxWidth: math.min(BistreSpacing.sidebarMaxWidth, maxFit),
              paneSide: ResizePaneSide.leading,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              semanticsLabel: l10n.t(L10nKey.shellResizeSidebar),
              semanticsHint: l10n.t(L10nKey.shellResizeHint),
              onChanged: (next) => _nav.sidebarWidth.value =
                  (next - defaultWidth).abs() < 0.25 ? null : next,
            ),
          ], crossAxisAlignment: CrossAxisAlignment.stretch);
        },
      );
    },
  );

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final isWide = ViewportLayoutScope.isWideOf(context);
    final sidebarBtn = ValueListenableBuilder<bool>(
      valueListenable: _nav.sidebarOpenListenable(ctrl, isWide: isWide),
      builder: (_, open, _) => BistreIconButton(
        icon: BistreUiIcon.sidebar,
        dimension: 34,
        color: open ? theme.inkPrimary : theme.inkSecondary,
        expanded: open,
        semanticsLabel: l10n.t(L10nKey.sidebarToggle),
        tooltip: isWide
            ? l10n.t(L10nKey.shellTooltipWithShortcut, {
                'label': l10n.t(L10nKey.sidebarToggle),
                'shortcut': 'Ctrl+B',
              })
            : l10n.t(L10nKey.sidebarToggle),
        onPressed: () => _nav.toggleSidebar(ctrl, isWide: isWide),
      ),
    );
    final scale = textScaleOf(context);
    final tightPhone =
        !isWide &&
        (ViewportLayoutScope.isTightPhoneOf(context) || scale >= 1.5);
    final headerSpacing = tightPhone ? (scale >= 1.5 ? 2.0 : 4.0) : 6.0;
    final leadingRow = RepaintBoundary(
      child: bistreRow(
        [
          sidebarBtn,
          HeaderTitleRow(active: ctrl.activeThread, controller: ctrl).exp,
        ],
        spacing: headerSpacing,
        max: true,
      ),
    );
    Widget buildHeaderRow(bool stack) => ValueListenableBuilder<bool>(
      valueListenable: ctrl.sidebarOpenNotifier,
      builder: (_, sidebarOpen, _) {
        final trailing = ChatHeaderActions(
          controller: ctrl,
          isWide: isWide,
          sidebarOpen: sidebarOpen,
          onToggleSearch: _toggleSearch,
        );
        return stack
            ? bistreColumn([
                leadingRow,
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: trailing,
                ),
              ], spacing: 4)
            : Row(spacing: headerSpacing, children: [leadingRow.exp, trailing]);
      },
    );

    final hPad = tightPhone ? 8.0 : 16.0;
    final vPad = tightPhone ? 6.0 : 8.0;
    return bistreColumn([
      ConstrainedBox(
        key: const ValueKey<String>('shell.titlebar_band'),
        constraints: BoxConstraints(
          minHeight: tightPhone ? 46.0 : BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(hPad, vPad).pad(
          isWide && scale >= kHeaderStackTextScale
              ? LayoutBuilder(
                  builder: (_, c) => buildHeaderRow(c.maxWidth / scale < 600),
                )
              : buildHeaderRow(false),
        ),
      ),
      const FolioDivider(),
      BistreSpacing.sym(hPad).pad(
        InlineFindBarHost(
          visible: ctrl.searchPanelOpen,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          controller: ctrl,
          textController: _searchController,
          focusNode: _searchFocus,
          onClose: _toggleSearch,
          onOpenGlobalSearch: _openGlobalSearchFromInlineFind,
        ),
      ),
    ]);
  }
}
