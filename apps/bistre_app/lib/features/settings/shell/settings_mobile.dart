import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../agent/agent_tools_settings_view.dart';
import '../appearance/appearance_settings_view.dart';
import '../appearance/shortcuts_settings_view.dart';
import '../general/general_settings_view.dart';
import '../providers/budget_safety_settings_view.dart';
import '../providers/default_models_settings_view.dart';
import '../providers/providers_settings_view.dart';
import '../shared/settings_error_banner.dart';
import '../shared/settings_helpers.dart' show disposeNotifiers;
import '../shared/settings_rows.dart' show buildSettingsSearchField;
import '../shared/settings_search.dart';
import 'settings_mobile_card.dart';
import 'settings_nav_rail.dart';
import 'settings_workspace.dart';
import 'updates_storage_settings_view.dart';

/// Compact phone Settings layout:
/// - one compact header: Settings and a quiet Chat button at the root; on a page, a
///   Settings back button, the page icon, and its name;
/// - the root is a search field and a vertical list of page cards (tinted icon box, name, a
///   one-line summary, chevron), never a sideways tab strip;
/// - Android back and a start-edge swipe step back: search, then page, then close;
/// - root and pages cross-fade, keeping matching setting labels under each card while searching.
mixin MobileSettingsMixin on State<SettingsWorkspace> {
  final TextEditingController _mobileQuery = TextEditingController();
  final FocusNode _mobileQueryFocus = FocusNode();
  final FocusNode _mobileRootHeaderFocus = FocusNode(
    debugLabel: 'settings_mobile_root_header',
  );
  final FocusNode _mobilePageHeaderFocus = FocusNode(
    debugLabel: 'settings_mobile_page_header',
  );
  late final Map<SettingsTab, FocusNode> _mobileCardFocusNodes =
      <SettingsTab, FocusNode>{
        for (final t in kSettingsTabs)
          t.$1: FocusNode(debugLabel: 'settings_mobile_card_${t.$1.name}'),
      };
  SettingsTab? _lastOpenedMobileTab;
  final Set<SettingsTab> _expandedMobileSearchTabs = <SettingsTab>{};

  /// The open page, or null at the root list. A general "open Settings" lands on the list;
  /// an explicit link to a specific page (including Providers) opens that page directly.
  late SettingsTab? _mobilePage = widget.controller.settingsOpenedExplicitly
      ? widget.controller.settingsTab
      : null;
  double _dragDx = 0;
  bool _backSwipeAllowed = false;
  static const double _backSwipeBezelPx = 32.0;

  /// Registered by the active Settings page (e.g. Provider sub-pages) for back stepping.
  void registerSubpageBack(bool Function()? handler);

  /// Full back step delegated to `_SettingsWorkspaceState`.
  bool handleBack();

  /// Set by the workspace on every layout; back steps only apply to the phone layout.
  bool wideLayout = true;

  void disposeMobile() => disposeNotifiers(<ChangeNotifier>[
    _mobileQuery,
    _mobileQueryFocus,
    _mobileRootHeaderFocus,
    _mobilePageHeaderFocus,
    ..._mobileCardFocusNodes.values,
  ]);

  void _closeMobilePage() {
    final returnTab = _lastOpenedMobileTab ?? _mobilePage;
    setState(() {
      _mobilePage = null;
    });
    final target = returnTab != null ? _mobileCardFocusNodes[returnTab] : null;
    restoreFocusNextFrame(target ?? _mobileRootHeaderFocus);
  }

  /// One step back (search, then page); false when already at the root.
  bool stepBack() {
    if (wideLayout) return false;
    if (_mobileQuery.text.isNotEmpty) {
      setState(() {
        _mobileQuery.clear();
        _expandedMobileSearchTabs.clear();
      });
      return true;
    }
    if (_mobilePage != null) {
      _closeMobilePage();
      return true;
    }
    return false;
  }

  void _openMobilePage(SettingsTab tab, [SettingsSearchMatch? match]) {
    _lastOpenedMobileTab = tab;
    widget.controller.openSettingsAt(
      tab,
      sectionKey: match?.entry.sectionKey,
      settingKey: match?.entry.anchorKey,
      anchorKey: match?.entry.anchorKey,
      disclosureId: match?.entry.disclosureId,
    );
    setState(() {
      _mobilePage = tab;
      _mobileQuery.clear();
      _expandedMobileSearchTabs.clear();
    });
    restoreFocusNextFrame(_mobilePageHeaderFocus);
  }

  void _openMobileMatch(SettingsSearchMatch match) =>
      _openMobilePage(match.entry.tab, match);

  String _summary(BistreLocalizationController l10n, SettingsTab tab) =>
      settingsTabSummary(l10n, widget.controller, tab);

  Widget buildMobile(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    if ((ctrl.pendingSettingsSectionKey != null ||
            ctrl.prefs.pendingSettingsAnchorKey != null) &&
        _mobilePage != ctrl.settingsTab) {
      _mobilePage = ctrl.settingsTab;
    }
    final page = _mobilePage;
    final q = _mobileQuery.text.trim().toLowerCase();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    // At large text scales the page name gets its own row instead of ellipsizing beside buttons.
    final stackTitle = textScaleOf(context) >= 1.3;
    final pageEntry = page == null
        ? null
        : kSettingsTabs.firstWhere((t) => t.$1 == page);

    final backButton = EngravedButton(
      label: l10n.t(L10nKey.settingsTitle),
      compact: true,
      icon: BistreUiIcon.chevronStart,
      onPressed: _closeMobilePage,
    );
    final chatButton = EngravedButton(
      label: l10n.t(L10nKey.settingsChat),
      compact: true,
      onPressed: ctrl.closeSettings,
    );
    final rootHeading = bistreRow(
      [
        const BistreIcon.accent(BistreUiIcon.settings, size: 17),
        SettingsPageHeader(
          title: l10n.t(L10nKey.settingsTitle),
          role: InkTextRole.titleMedium,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          focusNode: _mobileRootHeaderFocus,
        ).flexible,
      ],
      spacing: BistreSpacing.s8,
      max: !stackTitle,
    );

    final header = ColoredBox(
      color: theme.bgSurface,
      child: BistreSafeArea(
        bottom: false,
        child: BistreSpacing.xy(BistreSpacing.s12, 10).pad(
          bistreColumn([
            if (stackTitle)
              bistreWrap(
                [
                  if (pageEntry != null) backButton else rootHeading,
                  chatButton,
                ],
                spacing: BistreSpacing.s8,
                alignment: WrapAlignment.spaceBetween,
                center: true,
              )
            else
              bistreRow([
                if (pageEntry != null) ...[
                  backButton,
                  const SizedBox(width: BistreSpacing.s8),
                  _pageTitle(theme, l10n, pageEntry).exp,
                ] else
                  rootHeading.exp,
                const SizedBox(width: BistreSpacing.s8),
                chatButton,
              ], max: true),
            if (pageEntry != null && stackTitle)
              _pageTitle(theme, l10n, pageEntry),
            if (page == null)
              buildSettingsSearchField(
                l10n,
                controller: _mobileQuery,
                focusNode: _mobileQueryFocus,
                placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
                onChanged: () => setState(_expandedMobileSearchTabs.clear),
              ),
          ], spacing: BistreSpacing.s8),
        ),
      ),
    );

    final Widget body;
    if (page != null) {
      body = BistreSafeArea(
        top: false,
        includeKeyboard: true,
        child: buildAnchorScope(l10n, ctrl, child: buildActivePage(ctrl, page)),
      );
    } else {
      final safeBody = bistreDirectionalSafePadding(
        context,
        top: false,
        includeKeyboard: true,
      );
      final listPad = BistreSpacing.steb(
        BistreSpacing.s12 + safeBody.start,
        BistreSpacing.s12,
        BistreSpacing.s12 + safeBody.end,
        BistreSpacing.s12 + safeBody.bottom,
      );
      final visible = [
        for (final t in kSettingsTabs)
          if (settingsTabMatches(l10n, ctrl.settingsProjection, t, q)) t,
      ];
      body = visible.isEmpty
          ? FolioEmptyState(
              icon: BistreUiIcon.search,
              title: l10n.t(L10nKey.settingsSearchEmpty),
              actionLabel: q.isNotEmpty
                  ? l10n.t(L10nKey.settingsClearSearch)
                  : null,
              onAction: q.isNotEmpty
                  ? () {
                      _mobileQuery.clear();
                      setState(_expandedMobileSearchTabs.clear);
                    }
                  : null,
              padding: listPad,
              announce: true,
            )
          : ScrollEdgeFade(
              fadeColor: theme.bgCanvas,
              child: ListView(
                primary: false,
                padding: listPad,
                children: () {
                  final rows = <Widget>[];
                  SettingsNavGroup? prevGroup;
                  for (var i = 0; i < visible.length; i++) {
                    final t = visible[i];
                    final group = settingsNavGroupFor(t.$1);
                    if (group != prevGroup) {
                      rows.add(
                        buildSettingsNavGroupHeader(
                          theme,
                          settingsNavGroupLabel(l10n, group),
                          showTopDivider: prevGroup != null,
                          padding: EdgeInsetsDirectional.fromSTEB(
                            6,
                            prevGroup != null ? 10 : 2,
                            6,
                            4,
                          ),
                        ),
                      );
                      prevGroup = group;
                    } else {
                      rows.add(const FolioDivider());
                    }
                    final matches = settingsMatchingEntries(
                      l10n,
                      ctrl.settingsProjection,
                      t.$1,
                      q,
                    );
                    rows.add(
                      MobileSettingsCard(
                        icon: t.$3,
                        label: l10n.t(t.$2),
                        summary: _summary(l10n, t.$1),
                        matches: matches,
                        selected: _lastOpenedMobileTab == t.$1,
                        focusNode: _mobileCardFocusNodes[t.$1],
                        expanded: _expandedMobileSearchTabs.contains(t.$1),
                        onToggleExpanded: () => setState(() {
                          if (!_expandedMobileSearchTabs.add(t.$1)) {
                            _expandedMobileSearchTabs.remove(t.$1);
                          }
                        }),
                        onMatchTap: _openMobileMatch,
                        onTap: () => _openMobilePage(t.$1),
                      ),
                    );
                  }
                  return rows;
                }(),
              ),
            );
    }

    return bistreColumn([
      header,
      const FolioDivider(),
      SettingsErrorBanner.padded(
        ctrl,
        horizontal: BistreSpacing.s12,
        safeArea: true,
      ),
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
              if (_backSwipeAllowed && _dragDx > 72) handleBack();
              _resetDrag();
            },
            onHorizontalDragCancel: _resetDrag,
            child: RepaintBoundary(
              child: FolioSwitchTransition(
                transitionKey: page,
                beginOffset: Offset(page != null ? 0.035 : -0.035, 0),
                beginOpacity: 0.15,
                duration: BistreMotion.travelling,
                reduceMotionOverride: ctrl.reduceMotionOverride,
                child: body,
              ),
            ),
          ),
        ),
      ),
    ], max: true);
  }

  void _resetDrag() {
    _dragDx = 0;
    _backSwipeAllowed = false;
  }

  Widget _pageTitle(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    (SettingsTab, L10nKey, BistreUiIcon) entry,
  ) => bistreRow(
    [
      SizedBox(
        key: const ValueKey<String>('settings_mobile_header_rubric'),
        width: 2.5,
        height: 18,
        child: bistrePanel(theme.accentBrass, radius: BistreRadius.tiny),
      ),
      BistreIcon(entry.$3, size: 17, color: theme.accentBrass),
      SettingsPageHeader(
        title: l10n.t(entry.$2),
        role: InkTextRole.labelStrong,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        focusNode: _mobilePageHeaderFocus,
      ).exp,
    ],
    spacing: BistreSpacing.s8,
    max: true,
  );

  Widget buildAnchorScope(
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required Widget child,
  }) => SettingsAnchorScope(
    pendingAnchorKey: ctrl.prefs.pendingSettingsAnchorKey,
    navigationSeq: ctrl.prefs.settingsNavigationSeq,
    reduceMotionOverride: ctrl.reduceMotionOverride,
    onAnchorConsumed: ctrl.prefs.clearSettingsTarget,
    onHighlightCleared: ctrl.clearHighlightedSetting,
    announcementForAnchor: (anchorKey) {
      final entry = settingsSearchEntryByAnchor(
        ctrl.settingsProjection,
        anchorKey,
      );
      return entry == null
          ? null
          : l10n.t(L10nKey.settingsSearchRevealed, {
              'label': settingsSearchEntryLabel(l10n, entry),
            });
    },
    child: child,
  );

  Widget buildActivePage(FolioController ctrl, SettingsTab tab) =>
      switch (tab) {
        SettingsTab.general => GeneralSettingsView(
          controller: ctrl,
          onRegisterBackHandler: registerSubpageBack,
          shortcutsBuilder: (c) =>
              ShortcutsSettingsView(controller: c, embedded: true),
        ),
        SettingsTab.appearance => AppearanceSettingsView(
          controller: ctrl,
          onRegisterBackHandler: registerSubpageBack,
        ),
        SettingsTab.providers => ProvidersSettingsView(
          controller: ctrl,
          onRegisterBackHandler: registerSubpageBack,
        ),
        SettingsTab.defaultModels => DefaultModelsSettingsView(
          controller: ctrl,
        ),
        SettingsTab.trust => BudgetSafetySettingsView(controller: ctrl),
        SettingsTab.agent => AgentToolsSettingsView(
          controller: ctrl,
          onRegisterBackHandler: registerSubpageBack,
        ),
        SettingsTab.data => UpdatesStorageSettingsView(
          controller: ctrl,
          onRegisterBackHandler: registerSubpageBack,
        ),
      };
}
