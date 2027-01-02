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
    final act = ShortcutCombo.parse(
      ctrl.settingsController.shortcutFor(spec.id),
    );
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
  static bool _isFirstRun(FolioController ctrl) =>
      !ctrl.hasConfiguredProvider &&
      ctrl.visibleBranchNodes.isEmpty &&
      !ctrl.isStreaming;

  Widget _buildWorkspaceColumn(FolioController ctrl) {
    void quote(ValueChanged<String> fn, String s) {
      fn(s);
      _composerFocus.requestFocus();
    }

    final feed = NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
          final topExtent = n.metrics.axisDirection == AxisDirection.up
              ? n.metrics.extentAfter
              : n.metrics.extentBefore;
          final raw = (topExtent / 16.0).clamp(0.0, 1.0);
          final next = (raw * 20.0).round() / 20.0;
          _setChatHeaderDepth(next);
        }
        return false;
      },
      child: RepaintBoundary(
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
      selector: () => _isFirstRun(ctrl),
      builder: (_, hideComposer, _) => buildShellChatColumn(
        hideComposer: hideComposer,
        feed: feed,
        composer: composer,
      ),
    );
  }

  Widget _buildTrailingInspectorHost(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    Widget mainArea, {
    required bool firstRun,
    required Animation<double> leadingProgress,
  }) => Builder(
    builder: (context) {
      final canDock = ViewportLayoutScope.canDockInspectorOf(context);
      return ListenableBuilder(
        listenable: Listenable.merge([ctrl.stores.panes, ctrl.threadStore]),
        builder: (_, _) {
          final tid = ctrl.activeThread?.id;
          if (_branchesRailThreadId != tid) {
            _branchesRailThreadId = tid;
            _branchesRailDismissed = false;
          }
          final snap = _resolveSnap(ctrl, isWide: true, canDock: canDock);
          final docked = snap.trailingPanel.isDocked
              ? snap.trailingPanel
              : const ShellTrailingNone();
          final workbenchOpen = docked is ShellTrailingWorkbench;
          final showBranchesRail =
              canDock &&
              !workbenchOpen &&
              !firstRun &&
              !snap.isSettingsOpen &&
              !_branchesRailDismissed &&
              textScaleOf(context) < kHeaderStackTextScale &&
              ctrl.threadStore.dagProjection.hasMultipleBranches;
          final trailingOpen = workbenchOpen || showBranchesRail;
          final floatingSheet =
              !firstRun &&
              MediaQuery.sizeOf(context).width >= BistreBreakpoints.expanded;
          return SidebarDock(
            open: trailingOpen,
            trailing: true,
            reduceMotionOverride: snap.reduceMotion,
            minDockedContentWidth: 420,
            onDismissOverlay: workbenchOpen
                ? ctrl.settingsController.closeWorkbench
                : _dismissBranchesRail,
            sidebarBuilder: (_) => workbenchOpen
                ? ShellSplitPane(
                    paneId: 'workbench',
                    widthNotifier: _nav.workbenchWidth,
                    defaultWidth: BistreSpacing.workbenchWidth,
                    minWidth: BistreSpacing.workbenchMinWidth,
                    maxWidth: BistreSpacing.workbenchMaxWidth,
                    paneSide: ResizePaneSide.trailing,
                    hideIdleLine: true,
                    reduceMotionOverride: snap.reduceMotion,
                    semanticsLabel: l10n.t(L10nKey.shellResizeWorkbench),
                    semanticsHint: l10n.t(L10nKey.shellResizeHint),
                    paneBuilder: (BuildContext _, double w) =>
                        RunsDockPanel(controller: ctrl, width: w),
                  )
                : SizedBox(
                    width: 234,
                    child: ColoredBox(
                      color: theme.bgSurface,
                      child: SingleChildScrollView(
                        child: SidebarActiveBranchTree(
                          controller: ctrl,
                          onSelectBranchComplete: () {},
                          onDismissRail: _dismissBranchesRail,
                        ),
                      ),
                    ),
                  ),
            childBuilder: (_, trailingProgress) => floatingSheet
                ? AnimatedBuilder(
                    animation: Listenable.merge([
                      leadingProgress,
                      trailingProgress,
                    ]),
                    child: mainArea,
                    builder: (_, inner) => folioFloatingSheet(
                      theme,
                      padding: EdgeInsetsDirectional.fromSTEB(
                        12.0 * (1.0 - leadingProgress.value),
                        10.0,
                        12.0 * (1.0 - trailingProgress.value),
                        0.0,
                      ),
                      child: inner!,
                    ),
                  )
                : mainArea,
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
      hideIdleLine: true,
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
  ) => Builder(
    builder: (context) {
      final isWide = ViewportLayoutScope.isWideOf(context);
      _nav.syncIsWide(isWide);
      if (isWide) {
        Widget? cachedSidebar;
        return BistrePaperAtmosphere(
          baseColor: theme.bgSurface,
          child: ListenableBuilder(
            listenable: Listenable.merge([
              ctrl.sidebarOpenNotifier,
              ctrl.stores.workspace,
            ]),
            child: mainArea,
            builder: (context, child) {
              final firstRun = _isFirstRun(ctrl);
              final sidebarVisible =
                  ctrl.sidebarOpenNotifier.value && !firstRun;
              return SidebarDock(
                open: sidebarVisible,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                minDockedContentWidth: 560.0,
                onDismissOverlay: ctrl.settingsController.dismissSidebarOverlay,
                sidebarBuilder: (_) =>
                    cachedSidebar ??= _buildDesktopSidebar(l10n, ctrl),
                childBuilder: (_, leadingProgress) =>
                    _buildTrailingInspectorHost(
                      theme,
                      l10n,
                      ctrl,
                      child!,
                      firstRun: firstRun,
                      leadingProgress: leadingProgress,
                    ),
              );
            },
          ),
        );
      }
      return ColoredBox(
        color: theme.bgCanvas,
        child: ListenableSelector<(bool, bool)>(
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
            fullScreen: true,
            sidebarBuilder: (_) => ListenableBuilder(
              listenable: ctrl.stores.sidebar,
              builder: (_, _) => FolioSidebar(
                controller: ctrl,
                width: double.infinity,
                mobileHub: true,
                onSelectThreadComplete: _nav.mobileDrawer.close,
                onCloseSidebar: _nav.mobileDrawer.close,
              ),
            ),
            child: body!,
          ),
        ),
      );
    },
  );

  Widget _buildShellHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final isWide = ViewportLayoutScope.isWideOf(context);
    if (isWide && _isFirstRun(ctrl)) return const SizedBox.shrink();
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
              color: open ? theme.inkPrimary : theme.inkSecondary,
              expanded: open,
              semanticsLabel: toggleLabel,
              tooltip: isWide
                  ? formatHeaderTooltip(
                      l10n,
                      toggleLabel,
                      ctrl.settingsController.shortcutFor('sidebar'),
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
    final hPad = tightPhone ? 8.0 : (isWide ? 16.0 : 14.0);
    final headerRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final headerBg = isWide
        ? theme.bgCanvas
        : (theme.reducedEffects
              ? theme.bgCanvas
              : Color.lerp(
                  theme.bgCanvas,
                  theme.bgElevated,
                  theme.isDark ? 0.24 : 0.42,
                )!);
    final headerBand = ConstrainedBox(
      key: const ValueKey<String>('shell.titlebar_band'),
      constraints: BoxConstraints(
        minHeight: tightPhone
            ? 46.0
            : (isWide ? 52.0 : BistreSpacing.topBarHeight),
      ),
      child: BistreSpacing.xy(
        hPad,
        tightPhone ? 4.0 : (isWide ? 6.0 : 7.0),
      ).pad(headerContent),
    );
    return bistreColumn([
      ValueListenableBuilder<double>(
        valueListenable: _chatHeaderDepth,
        child: headerBand,
        builder: (_, depth, child) => DecoratedBox(
          decoration: BoxDecoration(
            color: headerBg,
            border: Border(bottom: BorderSide(color: headerRule)),
            boxShadow: folioScrollHeaderCastShadows(
              theme,
              isWide ? depth : math.max(depth, 0.35),
            ),
          ),
          child: child,
        ),
      ),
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
