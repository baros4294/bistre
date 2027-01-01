part of 'folio_shell_screen.dart';

const _kGlobalShortcutIds = {'palette', 'settings', 'shortcuts', 'theme'};

/// Builds the global and chat-scoped shortcut activator maps for [ctrl].
_ShortcutMaps buildShellShortcutMaps(FolioController ctrl) {
  final global = <ShortcutActivator, Intent>{
    const SingleActivator(LogicalKeyboardKey.escape): const ShellIntent(
      'escape',
    ),
  };
  final chat = <ShortcutActivator, Intent>{};
  for (final spec in ShortcutActionSpec.defaults) {
    final act = ShortcutCombo.parse(ctrl.shortcutFor(spec.id));
    if (act == null) continue;
    if (_kGlobalShortcutIds.contains(spec.id)) {
      global[act] = ShellIntent(spec.id);
    } else {
      chat[act] = ChatIntent(spec.id);
    }
  }
  return (global: global, chat: chat);
}

extension _FolioShellPanes on _FolioShellScreenState {
  Widget _buildWorkspaceColumn(FolioController ctrl) {
    void quote(ValueChanged<String> fn, String s) {
      fn(s);
      _composerFocus.requestFocus();
    }

    final feed = RepaintBoundary(
      child: ListenableBuilder(
        listenable: ctrl.stores.feed,
        builder: (_, _) => FolioMessageFeed(
          controller: ctrl,
          onReplyToPassage: (s) =>
              quote(ctrl.composerDraftController.replyToPassage, s),
          onQuoteSelection: (s) =>
              quote(ctrl.composerDraftController.quoteSelectedText, s),
          onFocusComposer: _composerFocus.requestFocus,
          onReadingScrollChanged: _onReadingScrollChanged,
        ),
      ),
    );
    final composer = RepaintBoundary(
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
        feed: feed,
        composer: composer,
      ),
    );
  }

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
          final snap = _resolveSnap(ctrl, isWide: true, canDock: canDock);
          return (snap.trailingPanel, snap.reduceMotion);
        },
        child: workspace,
        builder: (_, state, ws) {
          final (panel, reduceMotion) = state;
          final docked = panel.isDocked ? panel : const ShellTrailingNone();
          final cfg = (
            open: docked is ShellTrailingWorkbench,
            id: 'workbench',
            notifier: _nav.workbenchWidth,
            defW: BistreSpacing.workbenchWidth,
            minW: BistreSpacing.workbenchMinWidth,
            maxW: BistreSpacing.workbenchMaxWidth,
            label: l10n.t(L10nKey.shellResizeWorkbench),
            build: (BuildContext _, double w) =>
                RunsDockPanel(controller: ctrl, width: w),
            onDismiss: ctrl.closeWorkbench,
          );
          return SidebarDock(
            open: cfg.open,
            trailing: true,
            reduceMotionOverride: reduceMotion,
            minDockedContentWidth: 420,
            onDismissOverlay: cfg.onDismiss,
            sidebarBuilder: (_) => ShellSplitPane(
              paneId: cfg.id,
              widthNotifier: cfg.notifier,
              defaultWidth: cfg.defW,
              minWidth: cfg.minW,
              maxWidth: cfg.maxW,
              paneSide: ResizePaneSide.trailing,
              reduceMotionOverride: reduceMotion,
              semanticsLabel: cfg.label,
              semanticsHint: l10n.t(L10nKey.shellResizeHint),
              paneBuilder: cfg.build,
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
  ) => Builder(
    builder: (context) => ShellSplitPane(
      paneId: 'sidebar',
      widthNotifier: _nav.sidebarWidth,
      defaultWidth: math.min(
        textScaledWidth(
          context,
          BistreSpacing.sidebarDefaultWidthFor(
            MediaQuery.sizeOf(context).width,
          ),
        ),
        BistreSpacing.sidebarMaxWidth,
      ),
      minWidth: BistreSpacing.sidebarMinWidth,
      maxWidth: BistreSpacing.sidebarMaxWidth,
      paneSide: ResizePaneSide.leading,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      semanticsLabel: l10n.t(L10nKey.shellResizeSidebar),
      semanticsHint: l10n.t(L10nKey.shellResizeHint),
      paneBuilder: (_, _) => ListenableBuilder(
        listenable: ctrl.stores.sidebar,
        builder: (_, _) => FolioSidebar(
          controller: ctrl,
          width: double.infinity,
          onSelectThreadComplete: () {},
        ),
      ),
    ),
  );

  Widget _buildBaseLayout(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    Widget mainArea,
  ) => ColoredBox(
    color: theme.bgCanvas,
    child: Builder(
      builder: (context) {
        final isWide = ViewportLayoutScope.isWideOf(context);
        _nav.syncIsWide(isWide);
        if (isWide) {
          Widget? cachedSidebar;
          return ValueListenableBuilder<bool>(
            valueListenable: ctrl.sidebarOpenNotifier,
            child: mainArea,
            builder: (context, open, child) => SidebarDock(
              open: open,
              reduceMotionOverride: ctrl.reduceMotionOverride,
              minDockedContentWidth: 560.0,
              onDismissOverlay: ctrl.dismissSidebarOverlay,
              sidebarBuilder: (_) =>
                  cachedSidebar ??= _buildDesktopSidebar(l10n, ctrl),
              child: child!,
            ),
          );
        }
        return ListenableSelector<(bool, bool)>(
          listenable: ctrl.stores.modal,
          selector: () {
            final snap = _resolveSnap(ctrl, isWide: false);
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

  Widget _buildRecedingDesktopHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final header = _buildShellHeader(context, theme, l10n, ctrl);
    if (theme.reducedEffects) return header;
    return ValueListenableBuilder<bool>(
      valueListenable: _readingReceded,
      builder: (_, receded, child) => _RecedingFolioHeader(
        receded:
            receded &&
            !ctrl.searchPanelOpen &&
            ctrl.visibleBranchNodes.isNotEmpty,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: child!,
      ),
      child: header,
    );
  }

  Widget _buildPhoneTopFindSlot(BuildContext context, FolioController ctrl) {
    final scale = textScaleOf(context);
    final tightPhone =
        ViewportLayoutScope.isTightPhoneOf(context) || scale >= 1.5;
    final hPad = tightPhone ? 8.0 : 12.0;
    return _inlineFind.buildSlot(
          hPad: hPad,
          ctrl: ctrl,
          onClose: _toggleSearch,
          onOpenGlobalSearch: _openGlobalSearchFromInlineFind,
          onDismissed: _dismissInlineFind,
        ) ??
        const SizedBox.shrink();
  }

  Widget _buildMobileThumbBar(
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
    final toggleLabel = l10n.t(L10nKey.sidebarToggle);
    final scale = textScaleOf(context);
    final tightPhone =
        ViewportLayoutScope.isTightPhoneOf(context) || scale >= 1.5;
    final gap = tightPhone ? 2.0 : 4.0;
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
        child: BistreSpacing.xy(tightPhone ? 6.0 : 10.0, 2.0).pad(
          bistreRow(
            [
              ValueListenableBuilder<bool>(
                valueListenable: _nav.sidebarOpenListenable(
                  ctrl,
                  isWide: false,
                ),
                builder: (_, open, _) => BistreIconButton(
                  icon: BistreUiIcon.sidebar,
                  dimension: tightPhone ? 30.0 : 34.0,
                  color: open ? theme.inkPrimary : theme.inkSecondary,
                  expanded: open,
                  semanticsLabel: toggleLabel,
                  tooltip: toggleLabel,
                  onPressed: () => _nav.toggleSidebar(ctrl, isWide: false),
                ),
              ),
              HeaderTitleRow(active: ctrl.activeThread, controller: ctrl).exp,
              ChatHeaderActions(
                controller: ctrl,
                isWide: false,
                sidebarOpen: false,
                onToggleSearch: _toggleSearch,
              ),
            ],
            spacing: gap,
            max: true,
          ),
        ),
      ),
    );
  }

  Widget _buildShellHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final isWide = ViewportLayoutScope.isWideOf(context);
    final toggleLabel = l10n.t(L10nKey.sidebarToggle);
    final scale = textScaleOf(context);
    final tightPhone =
        !isWide &&
        (ViewportLayoutScope.isTightPhoneOf(context) || scale >= 1.5);
    final gap = tightPhone ? (scale >= 1.5 ? 2.0 : 4.0) : 6.0;
    final leadingRow = RepaintBoundary(
      child: bistreRow(
        [
          ValueListenableBuilder<bool>(
            valueListenable: _nav.sidebarOpenListenable(ctrl, isWide: isWide),
            builder: (_, open, _) => BistreIconButton(
              icon: BistreUiIcon.sidebar,
              dimension: tightPhone ? 30.0 : 34.0,
              color: open ? theme.inkSecondary : theme.inkMuted,
              expanded: open,
              semanticsLabel: toggleLabel,
              tooltip: isWide
                  ? formatHeaderTooltip(
                      l10n,
                      toggleLabel,
                      ctrl.shortcutFor('sidebar'),
                    )
                  : toggleLabel,
              onPressed: () => _nav.toggleSidebar(ctrl, isWide: isWide),
            ),
          ),
          HeaderTitleRow(active: ctrl.activeThread, controller: ctrl).exp,
        ],
        spacing: gap,
        max: true,
      ),
    );
    final headerContent = ValueListenableBuilder<bool>(
      valueListenable: ctrl.sidebarOpenNotifier,
      builder: (_, sidebarOpen, _) => LabelControlLayout(
        label: leadingRow,
        control: ChatHeaderActions(
          controller: ctrl,
          isWide: isWide,
          sidebarOpen: sidebarOpen,
          onToggleSearch: _toggleSearch,
        ),
        gap: gap,
        stackGap: 4,
        minLabelWidth: isWide ? 220 : 120,
        alignStackedControlEnd: true,
        forceStacked: scale >= kHeaderStackTextScale ? null : false,
      ),
    );
    final hPad = tightPhone ? 8.0 : 16.0;
    return bistreColumn([
      ConstrainedBox(
        key: const ValueKey<String>('shell.titlebar_band'),
        constraints: BoxConstraints(
          minHeight: tightPhone ? 46.0 : BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(
          hPad,
          tightPhone ? 4.0 : 8.0,
        ).pad(headerContent),
      ),
      if (theme.reducedEffects) const FolioDivider(),
      ?_inlineFind.buildSlot(
        hPad: hPad,
        ctrl: ctrl,
        onClose: _toggleSearch,
        onOpenGlobalSearch: _openGlobalSearchFromInlineFind,
        onDismissed: _dismissInlineFind,
      ),
    ]);
  }
}

/// GPU-composited (`FadeTransition`) wrapper that lets desktop typographic
/// navigation recede completely during active reading and reveal smoothly on
/// hover, keyboard focus, or returning to top.
class _RecedingFolioHeader extends StatefulWidget {
  const _RecedingFolioHeader({
    required this.receded,
    required this.reduceMotionOverride,
    required this.child,
  });

  final bool receded, reduceMotionOverride;
  final Widget child;

  @override
  State<_RecedingFolioHeader> createState() => _RecedingFolioHeaderState();
}

class _RecedingFolioHeaderState extends State<_RecedingFolioHeader>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;
  bool _hovered = false, _focused = false;

  bool get _shouldRecede => widget.receded && !_hovered && !_focused;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      value: _shouldRecede ? 0.0 : 1.0,
      duration: BistreMotion.arriving,
    );
  }

  void _syncAnimation() {
    final target = _shouldRecede ? 0.0 : 1.0;
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      _anim.value = target;
      return;
    }
    unawaited(_anim.animateTo(target, curve: BistreMotion.easeOut));
  }

  @override
  void didUpdateWidget(covariant _RecedingFolioHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.receded != widget.receded) _syncAnimation();
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) {
      if (!_hovered) {
        _hovered = true;
        _syncAnimation();
      }
    },
    onExit: (_) {
      if (_hovered) {
        _hovered = false;
        _syncAnimation();
      }
    },
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (v) {
        if (_focused != v) {
          _focused = v;
          _syncAnimation();
        }
      },
      child: FadeTransition(opacity: _anim, child: widget.child),
    ),
  );
}
