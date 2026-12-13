part of 'settings_workspace.dart';

/// Compact phone Settings layout:
/// - one compact header: Settings and a quiet Chat button at the root; on a page, a
///   Settings back button, the page icon, and its name;
/// - the root is a search field and a vertical list of page cards (tinted icon box, name, a
///   one-line summary, chevron), never a sideways tab strip;
/// - Android back and a start-edge swipe step back: search, then page, then close;
/// - root and pages cross-fade, keeping matching setting labels under each card while searching.
mixin _MobileSettings on State<SettingsWorkspace> {
  final TextEditingController _mobileQuery = TextEditingController();
  final FocusNode _mobileQueryFocus = FocusNode();

  /// The open page, or null at the root list. A general "open Settings" lands on the list;
  /// an explicit link to a specific page (including Providers & Keys) opens that page directly.
  late SettingsTab? _mobilePage = widget.controller.settingsOpenedExplicitly
      ? widget.controller.settingsTab
      : null;
  double _dragDx = 0;
  bool _backSwipeAllowed = false;
  static const double _backSwipeBezelPx = 32.0;

  /// Registered by the active Settings page (e.g. Provider sub-pages) for back stepping.
  void _registerSubpageBack(bool Function()? handler);

  /// Full back step delegated to `_SettingsWorkspaceState`.
  bool _handleBack();

  /// Set by the workspace on every layout; back steps only apply to the phone layout.
  bool wideLayout = true;

  void disposeMobile() {
    _mobileQuery.dispose();
    _mobileQueryFocus.dispose();
  }

  /// One step back (search, then page); false when already at the root.
  bool stepBack() {
    if (wideLayout) return false;
    if (_mobileQuery.text.isNotEmpty) {
      setState(_mobileQuery.clear);
      return true;
    }
    if (_mobilePage != null) {
      setState(() => _mobilePage = null);
      return true;
    }
    return false;
  }

  void _openMobilePage(SettingsTab tab, [String? matchLabel]) {
    widget.controller.openSettingsAt(tab, matchLabel);
    setState(() {
      _mobilePage = tab;
      _mobileQuery.clear();
    });
  }

  String _summary(BistreLocalizationController l10n, SettingsTab tab) {
    final ctrl = widget.controller;
    return switch (tab) {
      SettingsTab.providers => l10n.joinMeta(<String>[
        if (ctrl.activeProvider?.name.isNotEmpty ?? false)
          ctrl.activeProvider!.name,
        l10n.t(L10nKey.settingsSubProviders, <String, Object?>{
          'count': ctrl.providers.length,
        }),
      ]),
      SettingsTab.assistants => l10n.t(
        L10nKey.settingsSubAssistants,
        <String, Object?>{'count': ctrl.assistants.length},
      ),
      SettingsTab.projects => l10n.t(
        L10nKey.settingsSubProjects,
        <String, Object?>{'count': ctrl.projects.length},
      ),
      SettingsTab.appearance => l10n.t(L10nKey.settingsSubAppearance),
      SettingsTab.trust => l10n.t(L10nKey.settingsSubTrust),
      SettingsTab.agent => l10n.t(L10nKey.settingsSubAgent),
      SettingsTab.updates => l10n.t(L10nKey.settingsSubUpdates),
    };
  }

  Widget buildMobile(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    final page = _mobilePage;
    final q = _mobileQuery.text.trim().toLowerCase();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    // At large text scales the page name gets its own row instead of ellipsizing beside buttons.
    final stackTitle = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    final pageEntry = page == null
        ? null
        : _kSettingsTabs.firstWhere((t) => t.$1 == page);

    final header = ColoredBox(
      color: theme.bgSurface,
      child: BistreSafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: BistreSpacing.s12,
            vertical: 10,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (stackTitle)
                Wrap(
                  spacing: BistreSpacing.s8,
                  runSpacing: BistreSpacing.s8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (pageEntry != null)
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsTitle),
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.chevronStart,
                          size: 13,
                          color: theme.inkSecondary,
                        ),
                        onPressed: () => setState(() => _mobilePage = null),
                      )
                    else
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          BistreIcon(
                            BistreUiIcon.settings,
                            size: 17,
                            color: theme.accentBrass,
                          ),
                          const SizedBox(width: BistreSpacing.s8),
                          Flexible(
                            child: InkText(
                              l10n.t(L10nKey.settingsTitle),
                              role: InkTextRole.titleMedium,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsChat),
                      compact: true,
                      onPressed: ctrl.closeSettings,
                    ),
                  ],
                )
              else
                Row(
                  children: [
                    if (pageEntry != null) ...[
                      EngravedButton(
                        label: l10n.t(L10nKey.settingsTitle),
                        compact: true,
                        leading: BistreIcon(
                          BistreUiIcon.chevronStart,
                          size: 13,
                          color: theme.inkSecondary,
                        ),
                        onPressed: () => setState(() => _mobilePage = null),
                      ),
                      const SizedBox(width: BistreSpacing.s8),
                      Expanded(child: _pageTitle(theme, l10n, pageEntry)),
                    ] else ...[
                      BistreIcon(
                        BistreUiIcon.settings,
                        size: 17,
                        color: theme.accentBrass,
                      ),
                      const SizedBox(width: BistreSpacing.s8),
                      Expanded(
                        child: InkText(
                          l10n.t(L10nKey.settingsTitle),
                          role: InkTextRole.titleMedium,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    const SizedBox(width: BistreSpacing.s8),
                    EngravedButton(
                      label: l10n.t(L10nKey.settingsChat),
                      compact: true,
                      onPressed: ctrl.closeSettings,
                    ),
                  ],
                ),
              if (pageEntry != null && stackTitle) ...[
                const SizedBox(height: BistreSpacing.s8),
                _pageTitle(theme, l10n, pageEntry),
              ],
              if (page == null) ...[
                const SizedBox(height: BistreSpacing.s8),
                Row(
                  children: [
                    Expanded(
                      child: QuillInput(
                        controller: _mobileQuery,
                        focusNode: _mobileQueryFocus,
                        placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
                        maxLines: 1,
                        compact: true,
                        submitOnEnter: false,
                        onSubmitted: () {},
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    if (_mobileQuery.text.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        semanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                        onPressed: () => setState(_mobileQuery.clear),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );

    final Widget body;
    if (page != null) {
      body = BistreSafeArea(
        top: false,
        includeKeyboard: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (ctrl.highlightedSettingKey != null &&
                ctrl.highlightedSettingKey!.isNotEmpty)
              _HighlightedSettingBanner(
                label: ctrl.highlightedSettingKey!,
                onDismiss: ctrl.clearHighlightedSetting,
              ),
            Expanded(child: _buildActivePage(ctrl, page)),
          ],
        ),
      );
    } else {
      final safeBody = bistreDirectionalSafePadding(
        context,
        top: false,
        includeKeyboard: true,
      );
      final visible = [
        for (final t in _kSettingsTabs)
          if (_tabMatches(l10n, t, q)) t,
      ];
      body = visible.isEmpty
          ? Padding(
              padding: EdgeInsetsDirectional.fromSTEB(
                BistreSpacing.s12 + safeBody.start,
                BistreSpacing.s12,
                BistreSpacing.s12 + safeBody.end,
                BistreSpacing.s12 + safeBody.bottom,
              ),
              child: InkText(
                l10n.t(L10nKey.settingsSearchEmpty),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            )
          : ListView.separated(
              primary: false,
              padding: EdgeInsetsDirectional.fromSTEB(
                BistreSpacing.s12 + safeBody.start,
                BistreSpacing.s12,
                BistreSpacing.s12 + safeBody.end,
                BistreSpacing.s12 + safeBody.bottom,
              ),
              itemCount: visible.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (_, i) {
                final t = visible[i];
                return _MobileSettingsCard(
                  icon: t.$3,
                  label: l10n.t(t.$2),
                  summary: _summary(l10n, t.$1),
                  matches: _matchingLabels(l10n, t.$1, q),
                  onTap: () {
                    final m = _matchingLabels(l10n, t.$1, q);
                    _openMobilePage(t.$1, m.isEmpty ? null : m.first);
                  },
                );
              },
            );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        const FolioDivider(),
        Expanded(
          // A 72 dp swipe starting within the 32 dp start-edge bezel steps back
          // without stealing horizontal drags from sliders inside Settings pages.
          child: LayoutBuilder(
            builder: (context, constraints) => GestureDetector(
              behavior: HitTestBehavior.translucent,
              onHorizontalDragDown: (d) {
                _dragDx = 0;
                final fromStart = rtl
                    ? constraints.maxWidth - d.localPosition.dx
                    : d.localPosition.dx;
                _backSwipeAllowed = fromStart <= _backSwipeBezelPx;
              },
              onHorizontalDragStart: (_) => _dragDx = 0,
              onHorizontalDragUpdate: (d) {
                if (!_backSwipeAllowed) return;
                _dragDx += rtl ? -d.delta.dx : d.delta.dx;
              },
              onHorizontalDragEnd: (_) {
                if (_backSwipeAllowed && _dragDx > 72) _handleBack();
                _dragDx = 0;
                _backSwipeAllowed = false;
              },
              onHorizontalDragCancel: () {
                _dragDx = 0;
                _backSwipeAllowed = false;
              },
              child: FolioFadeSlide(
                key: ValueKey<SettingsTab?>(page),
                beginOffset: Offset.zero,
                fade: false,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                child: body,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _pageTitle(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    (SettingsTab, L10nKey, BistreUiIcon) entry,
  ) => Row(
    children: [
      BistreIcon(entry.$3, size: 17, color: theme.accentBrass),
      const SizedBox(width: BistreSpacing.s8),
      Expanded(
        child: InkText(
          l10n.t(entry.$2),
          role: InkTextRole.labelStrong,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );

  Widget _buildActivePage(FolioController ctrl, SettingsTab tab) {
    return switch (tab) {
      SettingsTab.providers => ProvidersSettingsView(
        controller: ctrl,
        onRegisterBackHandler: _registerSubpageBack,
      ),
      SettingsTab.assistants => AssistantsSettingsView(
        controller: ctrl,
        onRegisterBackHandler: _registerSubpageBack,
      ),
      SettingsTab.projects => ProjectsSettingsView(
        controller: ctrl,
        onRegisterBackHandler: _registerSubpageBack,
      ),
      SettingsTab.appearance => AppearanceSettingsView(controller: ctrl),
      SettingsTab.trust => BudgetSafetySettingsView(controller: ctrl),
      SettingsTab.agent => AgentToolsSettingsView(controller: ctrl),
      SettingsTab.updates => UpdatesStorageSettingsView(controller: ctrl),
    };
  }
}

/// One page in the phone list: tinted icon box, name, summary, chevron.
class _MobileSettingsCard extends StatelessWidget {
  const _MobileSettingsCard({
    required this.icon,
    required this.label,
    required this.summary,
    required this.matches,
    required this.onTap,
  });

  final BistreUiIcon icon;
  final String label;
  final String summary;
  final List<String> matches;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return Semantics(
      button: true,
      label: label,
      hint: summary,
      excludeSemantics: true,
      child: FocusableActionDetector(
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              onTap();
              return null;
            },
          ),
        },
        mouseCursor: SystemMouseCursors.click,
        child: PressFeedback(
          pressScale: kRowPressScale,
          hoverScale: 1,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: theme.bgElevated,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: theme.borderHairline),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: 14,
                  vertical: 13,
                ),
                child: Row(
                  children: [
                    SizedBox.square(
                      dimension: 36,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.accentBrass.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: theme.accentBrass.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Center(
                          child: BistreIcon(
                            icon,
                            size: 18,
                            color: theme.accentBrass,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: BistreSpacing.s12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          InkText(label, role: InkTextRole.labelStrong),
                          const SizedBox(height: 2),
                          InkText(
                            summary,
                            role: InkTextRole.captionMeta,
                            color: theme.inkSecondary,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          for (final m in matches)
                            InkText(
                              m,
                              role: InkTextRole.captionMeta,
                              color: theme.accentBrass,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    BistreIcon(
                      BistreUiIcon.chevronEnd,
                      size: 16,
                      color: theme.inkMuted,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
