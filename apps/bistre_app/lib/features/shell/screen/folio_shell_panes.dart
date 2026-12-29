part of 'folio_shell_screen.dart';

/// Intent dispatched by global shell keyboard shortcuts.
class ShellIntent extends Intent {
  const ShellIntent(this.action);
  final String action;
}

/// Intent dispatched by chat-scoped keyboard shortcuts.
class ChatIntent extends Intent {
  const ChatIntent(this.action);
  final String action;
}

const Set<String> _kGlobalShortcutIds = {
  'palette',
  'settings',
  'shortcuts',
  'theme',
};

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

void _setResizedWidth(ValueNotifier<double?> n, double def, double next) =>
    n.value = (next - def).abs() < 0.25 ? null : next;

extension _FolioShellPanes on _FolioShellScreenState {
  Widget _buildWorkspaceColumn(FolioController ctrl) {
    void focusQuote(ValueChanged<String> quote, String content) {
      quote(content);
      _composerFocus.requestFocus();
    }

    final feedLeaf = ListenableBuilder(
      listenable: ctrl.stores.feed,
      builder: (_, _) => FolioMessageFeed(
        controller: ctrl,
        onReplyToPassage: (s) =>
            focusQuote(ctrl.composerDraftController.replyToPassage, s),
        onQuoteSelection: (s) =>
            focusQuote(ctrl.composerDraftController.quoteSelectedText, s),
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
                        onChanged: (n) =>
                            _setResizedWidth(widthNotifier, defaultW, n),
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
              onChanged: (n) =>
                  _setResizedWidth(_nav.sidebarWidth, defaultWidth, n),
            ),
          ], crossAxisAlignment: CrossAxisAlignment.stretch);
        },
      );
    },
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
    final sidebarBtn = ValueListenableBuilder<bool>(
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
    return bistreColumn([
      ConstrainedBox(
        key: const ValueKey<String>('shell.titlebar_band'),
        constraints: BoxConstraints(
          minHeight: tightPhone ? 46.0 : BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(hPad, tightPhone ? 6.0 : 8.0).pad(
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
