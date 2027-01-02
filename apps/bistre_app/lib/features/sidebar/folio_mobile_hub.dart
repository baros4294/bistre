part of 'folio_sidebar.dart';

extension _FolioMobileHub on _FolioSidebarState {
  Widget _buildMobileHubBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final compactScale = textScaleOf(context) >= 1.5;
    return bistreColumn([
      _buildMobileHubHeader(context, theme, l10n, ctrl),
      BistreSpacing.xy(4, 6).pad(
        _buildSidebarSearch(context, theme, l10n, ctrl, showScopeButton: false),
      ),
      if (ctrl.sidebarTab != SidebarTab.assistant)
        _buildMobileHubFilters(theme, l10n, ctrl),
      Stack(
        fit: StackFit.expand,
        children: [
          _buildSidebarTabDeck(theme, l10n, ctrl, bottomPad: 72),
          if (ctrl.sidebarTab != SidebarTab.assistant)
            _buildMobileHubNewChatStamp(
              theme,
              l10n,
              ctrl,
              iconOnly: compactScale,
            ),
        ],
      ).exp,
      _buildBulkActionBar(ctrl),
      _buildMobileHubBottomDock(theme, l10n, ctrl, showLabels: !compactScale),
    ], max: true);
  }

  Widget _buildMobileHubHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final tabTitle = switch (ctrl.sidebarTab) {
      SidebarTab.assistant => l10n.t(L10nKey.sidebarTabAssistant),
      SidebarTab.chat => l10n.t(L10nKey.appTitle),
      SidebarTab.pinned => l10n.t(L10nKey.sidebarTabPinned),
    };
    return BistreSafeArea(
      bottom: false,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: BistreSpacing.steb(16, 10, 8, 6).pad(
          bistreRow(
            [
              bistreRow([
                BistreBrandMark(
                  semanticsLabel: l10n.t(L10nKey.appTitle),
                  size: 28 * iconScaleOf(context),
                ),
                InkText(
                  tabTitle,
                  role: InkTextRole.titleLarge,
                  color: theme.inkPrimary,
                  singleLine: true,
                ).flexible,
              ], spacing: 10).exp,
              BistreIconButton(
                icon: theme.isDark ? BistreUiIcon.sun : BistreUiIcon.moon,
                morphIcon: true,
                size: 16,
                dimension: 44,
                color: theme.inkSecondary,
                semanticsLabel: l10n.t(
                  ctrl.isDark ? L10nKey.shellThemeDay : L10nKey.shellThemeNight,
                ),
                onPressed: ctrl.toggleTheme,
              ),
              if (widget.onCloseSidebar != null)
                BistreIconButton(
                  icon: BistreUiIcon.close,
                  size: 16,
                  dimension: 44,
                  color: theme.inkSecondary,
                  semanticsLabel: l10n.t(L10nKey.sidebarToggle),
                  onPressed: widget.onCloseSidebar,
                ),
            ],
            spacing: 2,
            max: true,
          ),
        ),
      ),
    );
  }

  Widget _buildMobileHubFilters(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) {
    final sc = ctrl.settingsController;
    final activeScope = ctrl.sidebarTab == SidebarTab.pinned
        ? 'pinned'
        : (sc.sidebarThreadScope == SidebarThreadScope.archived
              ? 'archived'
              : 'chat');
    return BistreSpacing.steb(16, 0, 16, 8).pad(
      BistreSegmentedControl<String>(
        expand: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        semanticsLabel: l10n.t(L10nKey.sidebarScopeLabel),
        selected: activeScope,
        onSelected: (value) {
          switch (value) {
            case 'pinned':
              sc.setSidebarTab(SidebarTab.pinned);
            case 'archived':
              sc
                ..setSidebarTab(SidebarTab.chat)
                ..setSidebarThreadScope(SidebarThreadScope.archived);
            default:
              sc
                ..setSidebarTab(SidebarTab.chat)
                ..setSidebarThreadScope(SidebarThreadScope.active);
          }
        },
        options: [
          BistreSegmentedOption(
            value: 'chat',
            label: l10n.t(L10nKey.sidebarTabChat),
          ),
          BistreSegmentedOption(
            value: 'pinned',
            label: l10n.t(L10nKey.sidebarTabPinned),
          ),
          BistreSegmentedOption(
            value: 'archived',
            label: l10n.t(L10nKey.sidebarScopeArchived),
          ),
        ],
      ),
    );
  }

  /// Sculpted metallic brushed-bronze capsule New Chat pill with fountain-pen nib icon.
  Widget _buildMobileHubNewChatStamp(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required bool iconOnly,
  }) => PositionedDirectional(
    end: 16,
    bottom: 14,
    child: EngravedButton(
      key: const ValueKey<String>('mobile_hub_new_chat'),
      label: iconOnly ? '' : l10n.t(L10nKey.sidebarNewFolio),
      semanticsLabel: l10n.t(L10nKey.sidebarNewFolio),
      icon: BistreUiIcon.newChat,
      iconSize: 16,
      primary: true,
      pill: true,
      padding: BistreSpacing.xy(iconOnly ? 16 : 20, 12),
      onPressed: () {
        ctrl.settingsController.setSidebarTab(SidebarTab.chat);
        unawaited(ctrl.threadController.createNewFolio());
        widget.onSelectThreadComplete();
      },
    ),
  );

  /// Architectural bottom dock with precision top-rule active indicator (zero M3 pills).
  Widget _buildMobileHubBottomDock(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required bool showLabels,
  }) {
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final activeBar = theme.reducedEffects ? theme.inkPrimary : theme.accentWax;
    Widget navTab({
      required Key key,
      required BistreUiIcon icon,
      required String label,
      required bool active,
      required VoidCallback onTap,
    }) {
      final ink = active ? activeBar : theme.inkMuted;
      return Expanded(
        child: BistreInteractive(
          key: key,
          semanticsLabel: label,
          selected: active,
          focusBorderRadius: BistreRadius.r6,
          onTap: onTap,
          builder: (_, hovered, _) => SizedBox(
            width: double.infinity,
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: hovered ? theme.hoverTint : null,
                    gradient: active && !theme.reducedEffects
                        ? LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: <Color>[
                              theme.accentBrass.withValues(
                                alpha: theme.isDark ? 0.14 : 0.08,
                              ),
                              theme.accentBrass.withValues(alpha: 0),
                            ],
                            stops: const <double>[0.0, 0.55],
                          )
                        : null,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 54),
                    child: BistreSpacing.xy(4, 8).pad(
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        spacing: 4,
                        children: [
                          icon.glyph(18, ink),
                          if (showLabels)
                            InkText.caption(
                              label,
                              color: active ? theme.inkPrimary : theme.inkMuted,
                              fontWeight: active
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              singleLine: true,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (active)
                  PositionedDirectional(
                    top: 0,
                    start: 16,
                    end: 16,
                    height: 3.0,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.reducedEffects ? activeBar : null,
                          gradient: theme.reducedEffects
                              ? null
                              : satinBronzeGradient(theme),
                          borderRadius: const BorderRadius.vertical(
                            bottom: Radius.circular(3),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      key: const ValueKey<String>('mobile_hub_bottom_nav'),
      decoration: BoxDecoration(
        color: theme.isDark ? theme.bgElevated : theme.bgCanvas,
        border: Border(top: BorderSide(color: hairline)),
        boxShadow: theme.reducedEffects
            ? null
            : <BoxShadow>[
                BoxShadow(
                  color: (theme.isDark ? theme.scrim : theme.inkPrimary)
                      .withValues(alpha: theme.isDark ? 0.30 : 0.065),
                  blurRadius: 12,
                  offset: const Offset(0, -3),
                ),
              ],
      ),
      child: folioTopRimOverlay(
        theme,
        inset: 16,
        child: BistreSafeArea(
          top: false,
          child: Row(
            children: [
              navTab(
                key: const ValueKey<String>('mobile_nav_chats'),
                icon: BistreUiIcon.chat,
                label: l10n.t(L10nKey.sidebarTabChat),
                active: ctrl.sidebarTab != SidebarTab.assistant,
                onTap: () =>
                    ctrl.settingsController.setSidebarTab(SidebarTab.chat),
              ),
              navTab(
                key: const ValueKey<String>('mobile_nav_assistants'),
                icon: BistreUiIcon.assistant,
                label: l10n.t(L10nKey.sidebarTabAssistant),
                active: ctrl.sidebarTab == SidebarTab.assistant,
                onTap: () =>
                    ctrl.settingsController.setSidebarTab(SidebarTab.assistant),
              ),
              navTab(
                key: const ValueKey<String>('mobile_nav_settings'),
                icon: BistreUiIcon.settings,
                label: l10n.t(L10nKey.sidebarSettings),
                active: false,
                onTap: () => _closeThen(ctrl.settingsController.openSettings),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
