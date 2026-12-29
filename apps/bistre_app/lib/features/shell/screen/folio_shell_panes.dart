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
        controller: ctrl,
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
          final cfg = switch (docked) {
            ShellTrailingSubagent(:final run) => (
              open: true,
              id: 'subagent',
              notifier: _nav.subagentWidth,
              defW: BistreSpacing.subagentDockedWidth,
              minW: BistreSpacing.subagentDockedMinWidth,
              maxW: BistreSpacing.subagentDockedMaxWidth,
              label: l10n.t(L10nKey.shellResizeDrawer),
              build: (BuildContext ctx, double w) => SubagentLiveDrawer(
                key: ValueKey<String>(effectiveSubRunId(run)),
                controller: ctrl,
                run: run,
                docked: true,
                dockedWidth: w,
                onClose: ctrl.closeSubagentDrawer,
                onOpenConflict: (r) => unawaited(
                  SubagentOverlayCoordinator.openConflictSheet(ctx, r),
                ),
              ),
              onDismiss: ctrl.closeSubagentDrawer,
            ),
            ShellTrailingWorkbench() || ShellTrailingNone() => (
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
            ),
          };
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
              activePaneNotifier: _nav.activeResizePane,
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
        textScaledWidth(context, BistreSpacing.sidebarWidth),
        BistreSpacing.sidebarMaxWidth,
      ),
      minWidth: BistreSpacing.sidebarMinWidth,
      maxWidth: BistreSpacing.sidebarMaxWidth,
      paneSide: ResizePaneSide.leading,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      semanticsLabel: l10n.t(L10nKey.shellResizeSidebar),
      semanticsHint: l10n.t(L10nKey.shellResizeHint),
      activePaneNotifier: _nav.activeResizePane,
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
  ) {
    final desktopSidebar = _buildDesktopSidebar(l10n, ctrl);
    return ColoredBox(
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
              dimension: 34,
              color: open ? theme.inkPrimary : theme.inkSecondary,
              expanded: open,
              semanticsLabel: toggleLabel,
              tooltip: isWide
                  ? l10n.t(L10nKey.shellTooltipWithShortcut, {
                      'label': toggleLabel,
                      'shortcut': 'Ctrl+B',
                    })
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
    Widget headerRow(bool stack) => ValueListenableBuilder<bool>(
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
                trailing.align(AlignmentDirectional.centerEnd),
              ], spacing: 4)
            : Row(spacing: gap, children: [leadingRow.exp, trailing]);
      },
    );
    final hPad = tightPhone ? 8.0 : 16.0;
    return bistreColumn([
      ConstrainedBox(
        key: const ValueKey<String>('shell.titlebar_band'),
        constraints: BoxConstraints(
          minHeight: tightPhone ? 46.0 : BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(hPad, tightPhone ? 6.0 : 8.0).pad(
          isWide && scale >= kHeaderStackTextScale
              ? LayoutBuilder(
                  builder: (_, c) => headerRow(c.maxWidth / scale < 600),
                )
              : headerRow(false),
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
