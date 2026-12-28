import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart'
    show EngineAgentRun, EngineSearchHit;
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

class _ShellIntent extends Intent {
  const _ShellIntent(this.action);
  final String action;
}

class _ChatIntent extends Intent {
  const _ChatIntent(this.action);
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

  static const Set<String> _globalShortcutIds = {
    'palette',
    'settings',
    'shortcuts',
    'theme',
  };

  final _chatFocusScope = FocusScopeNode(debugLabel: 'folio_chat_scope');
  final _composerFocus = FocusNode(), _searchFocus = FocusNode();
  final _searchController = TextEditingController();
  final _mobileSidebarCtrl = InteractiveSidebarController();
  final _sidebarWidthNotifier = ValueNotifier<double?>(null);
  final _workbenchWidthNotifier = ValueNotifier<double?>(null);
  final _subagentWidthNotifier = ValueNotifier<double?>(null);
  bool Function()? _settingsBackHandler;
  DateTime? _lastRootBackAt;
  BuildContext? _scopedContext;
  bool _hadConfiguredProvider = false, _wasSettingsOpen = false;

  bool get _isWideViewport =>
      (_scopedContext != null && _scopedContext!.mounted
          ? ViewportLayoutScope.readOf(_scopedContext!)?.isWide
          : null) ??
      true;

  bool get _canDockInspectorNow =>
      (_scopedContext != null && _scopedContext!.mounted
          ? ViewportLayoutScope.readOf(_scopedContext!)?.canDockInspector
          : null) ??
      false;
  String _globalSearchInitialQuery = '';
  String? _cachedShortcutJson;
  ({
    Map<ShortcutActivator, Intent> global,
    Map<ShortcutActivator, Intent> chat,
  })?
  _cachedShortcutMaps;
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
  VoidCallback? _detachHostListeners;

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
      'sidebar': _toggleSidebarAdaptive,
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
    bool dismissStep() {
      if (AnchoredPopoverRegistry.dismissTop()) return true;
      if (ctrl.settingsOpen) {
        if (_settingsBackHandler?.call() != true) ctrl.closeSettings();
        return true;
      }
      if (ctrl.dismissActiveModal()) return true;
      for (final (open, dismiss) in [
        (ctrl.inspectedSubagentRun != null, ctrl.closeSubagentDrawer),
        (ctrl.workbenchOpen, ctrl.closeWorkbench),
        (ctrl.searchPanelOpen, _toggleSearch),
        if (!_isWideViewport && _mobileSidebarCtrl.isOpenOrOpening)
          (true, _mobileSidebarCtrl.close),
      ]) {
        if (open) {
          dismiss();
          return true;
        }
      }
      return false;
    }

    if (dismissStep()) {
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

  @override
  void dispose() {
    _detachController(widget.controller);
    _detachHostListeners?.call();
    _mobileSidebarCtrl.dispose();
    _sidebarWidthNotifier.dispose();
    _workbenchWidthNotifier.dispose();
    _subagentWidthNotifier.dispose();
    _chatFocusScope.dispose();
    _composerFocus.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _toggleSidebarAdaptive() {
    if (_isWideViewport) {
      widget.controller.toggleSidebar();
      return;
    }
    widget.controller.closeSettings();
    _mobileSidebarCtrl.toggle();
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

  void _handleEscape() {
    if (AnchoredPopoverRegistry.dismissTop()) return;
    final ctrl = widget.controller;
    if (ctrl.settingsOpen && (_settingsBackHandler?.call() ?? false)) return;
    final wasSearch = ctrl.searchPanelOpen;
    ctrl.handleEscape();
    if (wasSearch && !ctrl.searchPanelOpen) _searchController.clear();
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

  void _handleQuoteSelection(String content) => _focusQuote(
    widget.controller.composerDraftController.quoteSelectedText,
    content,
  );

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

  bool _isModalOpen(FolioController ctrl, bool canDockInspector) =>
      !ctrl.settingsOpen &&
      ((!canDockInspector &&
              (ctrl.workbenchOpen || ctrl.inspectedSubagentRun != null)) ||
          hasFolioModalOverlayOpen(ctrl));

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
            builder: (scopedContext) {
              _scopedContext = scopedContext;
              return _buildReadyShell(scopedContext, theme, l10n, ctrl);
            },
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
    final feedLeaf = ListenableBuilder(
      listenable: ctrl.stores.feed,
      builder: (context, _) => FolioMessageFeed(
        controller: ctrl,
        onReplyToPassage: (s) =>
            _focusQuote(ctrl.composerDraftController.replyToPassage, s),
        onQuoteSelection: _handleQuoteSelection,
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
    final workspace = Builder(
      builder: (context) {
        final keyboardOpen = ViewportLayoutScope.keyboardOpenOf(context);
        final tallEnough = ViewportLayoutScope.tallEnoughToCenterEmptyOf(
          context,
        );
        return ListenableSelector<(bool, bool)>(
          listenable: ctrl.stores.workspace,
          selector: () {
            final empty = ctrl.visibleBranchNodes.isEmpty && !ctrl.isStreaming;
            final hide = !ctrl.hasConfiguredProvider && empty;
            return (empty && !hide && !keyboardOpen && tallEnough, hide);
          },
          builder: (context, state, _) => buildShellChatColumn(
            centerEmpty: state.$1,
            hideComposer: state.$2,
            feed: feedLeaf,
            composer: composerLeaf,
            textScale: textScaleOf(context),
            controller: ctrl,
          ),
        );
      },
    );

    final panes = Builder(
      builder: (context) {
        final canDockInspector = ViewportLayoutScope.canDockInspectorOf(
          context,
        );
        return ListenableSelector<(bool, EngineAgentRun?, bool)>(
          listenable: ctrl.stores.panes,
          selector: () => (
            canDockInspector && ctrl.workbenchOpen,
            canDockInspector ? ctrl.inspectedSubagentRun : null,
            ctrl.reduceMotionOverride,
          ),
          child: workspace,
          builder: (context, d, ws) {
            final (dockedWorkbenchOpen, dockedSubagent, reduceMotion) = d;
            final open = dockedSubagent != null || dockedWorkbenchOpen;
            return _trailingDock(
              open: open,
              reduceMotionOverride: reduceMotion,
              widthNotifier: dockedSubagent != null
                  ? _subagentWidthNotifier
                  : _workbenchWidthNotifier,
              defaultWidth: dockedSubagent != null
                  ? BistreSpacing.subagentDockedWidth
                  : BistreSpacing.workbenchWidth,
              minWidth: dockedSubagent != null
                  ? BistreSpacing.subagentDockedMinWidth
                  : BistreSpacing.workbenchMinWidth,
              maxWidth: dockedSubagent != null
                  ? BistreSpacing.subagentDockedMaxWidth
                  : BistreSpacing.workbenchMaxWidth,
              dividerKey: ValueKey<String>(
                dockedSubagent != null
                    ? 'shell.subagent_resize_divider'
                    : 'shell.workbench_resize_divider',
              ),
              semanticsLabel: l10n.t(
                dockedSubagent != null
                    ? L10nKey.shellResizeDrawer
                    : L10nKey.shellResizeWorkbench,
              ),
              semanticsHint: l10n.t(L10nKey.shellResizeHint),
              paneBuilder: dockedSubagent != null
                  ? (ctx, w) => SubagentLiveDrawer(
                      key: ValueKey<String>(effectiveSubRunId(dockedSubagent)),
                      controller: ctrl,
                      run: dockedSubagent,
                      docked: true,
                      dockedWidth: w,
                      onClose: ctrl.closeSubagentDrawer,
                      onOpenConflict: (liveRun) => unawaited(
                        SubagentOverlayCoordinator.openConflictSheet(
                          ctx,
                          liveRun,
                        ),
                      ),
                    )
                  : (_, w) => RunsDockPanel(controller: ctrl, width: w),
              onDismiss: dockedSubagent != null
                  ? ctrl.closeSubagentDrawer
                  : ctrl.closeWorkbench,
              child: ws!,
            );
          },
        );
      },
    );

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

    final desktopSidebar = ValueListenableBuilder<double?>(
      valueListenable: _sidebarWidthNotifier,
      builder: (context, customWidth, _) {
        final defaultWidth = textScaledWidth(
          context,
          BistreSpacing.sidebarWidth,
        );
        final effectiveWidth = (customWidth ?? defaultWidth).clamp(
          BistreSpacing.sidebarMinWidth,
          BistreSpacing.sidebarMaxWidth,
        );
        final sidebarPane = ListenableBuilder(
          listenable: ctrl.stores.sidebar,
          builder: (context, _) => FolioSidebar(
            controller: ctrl,
            width: double.infinity,
            onSelectThreadComplete: () {},
          ),
        );
        return LayoutBuilder(
          builder: (context, constraints) {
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
                onChanged: (next) => _sidebarWidthNotifier.value =
                    (next - defaultWidth).abs() < 0.25 ? null : next,
              ),
            ], crossAxisAlignment: CrossAxisAlignment.stretch);
          },
        );
      },
    );
    final baseLayout = ColoredBox(
      color: theme.bgCanvas,
      child: Builder(
        builder: (context) {
          final isWide = ViewportLayoutScope.isWideOf(context);
          if (isWide) {
            return ValueListenableBuilder(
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
          return Builder(
            builder: (context) {
              final canDockInspector = ViewportLayoutScope.canDockInspectorOf(
                context,
              );
              return ListenableSelector<(bool, bool)>(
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
            },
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
      builder: (context, _, child) =>
          Shortcuts(shortcuts: _shortcutMapsFor(ctrl).chat, child: child!),
    );

    final shellStack = Stack(
      fit: StackFit.expand,
      children: [
        Builder(
          builder: (context) {
            final canDockInspector = ViewportLayoutScope.canDockInspectorOf(
              context,
            );
            return ListenableSelector<(bool, bool)>(
              listenable: ctrl.stores.modal,
              selector: () =>
                  (ctrl.settingsOpen, _isModalOpen(ctrl, canDockInspector)),
              child: chatScoped,
              builder: (context, s, base) {
                if (_wasSettingsOpen && !s.$1 && !s.$2) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted &&
                        !widget.controller.settingsOpen &&
                        !_isModalOpen(
                          widget.controller,
                          _canDockInspectorNow,
                        ) &&
                        !_chatFocusScope.hasFocus) {
                      _chatFocusScope.requestFocus();
                    }
                  });
                }
                _wasSettingsOpen = s.$1;
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    Offstage(
                      offstage: s.$1,
                      child: TickerMode(
                        enabled: !s.$1,
                        child: excludeInertSubtree(
                          excluding: s.$1 || s.$2,
                          child: FolioSwitchTransition(
                            transitionKey: s.$1,
                            beginOffset: const Offset(0, -0.012),
                            beginOpacity: 0.15,
                            duration: BistreMotion.arriving,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                            child: base!,
                          ),
                        ),
                      ),
                    ),
                    if (s.$1)
                      ListenableBuilder(
                        listenable: ctrl.stores.settings,
                        builder: (context, _) => SettingsWorkspace(
                          controller: ctrl,
                          onRegisterBackHandler: (h) =>
                              _settingsBackHandler = h,
                        ),
                      ),
                  ],
                );
              },
            );
          },
        ),
        Builder(
          builder: (context) => buildFolioModalOverlays(
            controller: ctrl,
            canDockInspector: ViewportLayoutScope.canDockInspectorOf(context),
            onTriggerFindInChat: _openSearchAndFocus,
            onTriggerSearch: _toggleGlobalSearch,
            onToggleSidebar: _toggleSidebarAdaptive,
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
      builder: (context, _, child) =>
          Shortcuts(shortcuts: _shortcutMapsFor(ctrl).global, child: child!),
    );
  }

  Widget _trailingDock({
    required bool open,
    required bool reduceMotionOverride,
    required ValueNotifier<double?> widthNotifier,
    required double defaultWidth,
    required double minWidth,
    required double maxWidth,
    required Key dividerKey,
    required String semanticsLabel,
    required String semanticsHint,
    required Widget Function(BuildContext context, double width) paneBuilder,
    required VoidCallback onDismiss,
    required Widget child,
  }) => SidebarDock(
    open: open,
    trailing: true,
    reduceMotionOverride: reduceMotionOverride,
    minDockedContentWidth: 420,
    onDismissOverlay: onDismiss,
    sidebarBuilder: (ctx) => ValueListenableBuilder<double?>(
      valueListenable: widthNotifier,
      builder: (context, customWidth, _) {
        final effectiveWidth = (customWidth ?? defaultWidth).clamp(
          minWidth,
          maxWidth,
        );
        return Stack(
          clipBehavior: Clip.none,
          children: [
            bistreRow([
              const SizedBox(width: 1),
              paneBuilder(context, effectiveWidth),
            ], crossAxisAlignment: CrossAxisAlignment.stretch),
            PositionedDirectional(
              start: 0,
              top: 0,
              bottom: 0,
              child: ResizeDivider(
                key: dividerKey,
                width: effectiveWidth,
                defaultWidth: defaultWidth,
                minWidth: minWidth,
                maxWidth: maxWidth,
                paneSide: ResizePaneSide.trailing,
                reduceMotionOverride: reduceMotionOverride,
                semanticsLabel: semanticsLabel,
                semanticsHint: semanticsHint,
                onChanged: (next) => widthNotifier.value =
                    (next - defaultWidth).abs() < 0.25 ? null : next,
              ),
            ),
          ],
        );
      },
    ),
    child: child,
  );

  Widget _buildHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final isWide = ViewportLayoutScope.isWideOf(context);
    final active = ctrl.activeThread;
    final sidebarBtn = ValueListenableBuilder<bool>(
      valueListenable: isWide
          ? ctrl.sidebarOpenNotifier
          : _mobileSidebarCtrl.openNotifier,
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
        onPressed: _toggleSidebarAdaptive,
      ),
    );
    final scale = textScaleOf(context);
    final tightPhone =
        !isWide &&
        (ViewportLayoutScope.isTightPhoneOf(context) || scale >= 1.5);
    final headerSpacing = tightPhone ? (scale >= 1.5 ? 2.0 : 4.0) : 6.0;
    final leadingRow = SidebarDockSlideFollower(
      leadingFactor: 1.0,
      child: bistreRow(
        [sidebarBtn, HeaderTitleRow(active: active, controller: ctrl).exp],
        spacing: headerSpacing,
        max: true,
      ),
    );
    Widget buildHeaderRow(bool stack) => ValueListenableBuilder(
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
