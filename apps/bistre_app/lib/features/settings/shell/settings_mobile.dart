import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_controls.dart';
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
import '../shared/settings_helpers.dart' show disposeNotifiers;
import '../shared/settings_layout_surface.dart' show SettingsErrorBanner;
import '../shared/settings_search.dart';
import 'settings_mobile_card.dart';
import 'settings_nav_rail.dart';
import 'settings_workspace.dart';
import 'updates_storage_settings_view.dart';

/// Compact phone Settings drill-down layout shared by Desktop narrow viewports
/// and Android: one header, searchable vertical card list, RTL-aware swipe back,
/// and solid zero-flash transitions.
mixin MobileSettingsMixin on State<SettingsWorkspace> {
  TextEditingController? _mobileQuery;
  FocusNode? _mobileQueryFocus, _mobileRootHeaderFocus, _mobilePageHeaderFocus;
  Map<SettingsTab, FocusNode>? _mobileCardFocusNodes;
  SettingsTab? _lastOpenedMobileTab;
  final Set<SettingsTab> _expandedMobileSearchTabs = <SettingsTab>{};

  TextEditingController _ensureMobileQuery() =>
      _mobileQuery ??= TextEditingController();
  FocusNode _ensureMobileQueryFocus() => _mobileQueryFocus ??= FocusNode();
  FocusNode _ensureMobileRootHeaderFocus() => _mobileRootHeaderFocus ??=
      FocusNode(debugLabel: 'settings_mobile_root_header');
  FocusNode _ensureMobilePageHeaderFocus() => _mobilePageHeaderFocus ??=
      FocusNode(debugLabel: 'settings_mobile_page_header');
  Map<SettingsTab, FocusNode> _ensureMobileCardFocusNodes() =>
      _mobileCardFocusNodes ??= <SettingsTab, FocusNode>{
        for (final t in kSettingsTabs)
          t.$1: FocusNode(debugLabel: 'settings_mobile_card_${t.$1.name}'),
      };

  late SettingsTab? _mobilePage = widget.controller.settingsOpenedExplicitly
      ? widget.controller.settingsTab
      : null;
  double _dragDx = 0;
  bool _backSwipeAllowed = false;
  static const double _backSwipeBezelPx = 32.0;

  /// Per-tab back handler registrar implemented by `_SettingsWorkspaceState`.
  void Function(bool Function()? handler) backRegistrarFor(SettingsTab tab);

  /// Full back step delegated to `_SettingsWorkspaceState`.
  bool handleBack();

  /// Set by the workspace on every layout; back steps only apply to phone layout.
  bool wideLayout = true;

  void disposeMobile() => disposeNotifiers(<ChangeNotifier>[
    ?_mobileQuery,
    ?_mobileQueryFocus,
    ?_mobileRootHeaderFocus,
    ?_mobilePageHeaderFocus,
    ...?_mobileCardFocusNodes?.values,
  ]);

  void _closeMobilePage() {
    final returnTab = _lastOpenedMobileTab ?? _mobilePage;
    setState(() => _mobilePage = null);
    final target = returnTab == null ? null : _mobileCardFocusNodes?[returnTab];
    restoreFocusNextFrame(target ?? _ensureMobileRootHeaderFocus());
  }

  void _clearMobileQuery() {
    _mobileQuery?.clear();
    setState(_expandedMobileSearchTabs.clear);
  }

  /// One step back (search, then page); false when already at the root.
  bool stepBack() {
    if (wideLayout) return false;
    if (_mobileQuery?.text.isNotEmpty ?? false) {
      _clearMobileQuery();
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
    widget.controller.settingsController.openSettingsAt(
      tab,
      sectionKey: match?.entry.sectionKey,
      settingKey: match?.entry.anchorKey,
      anchorKey: match?.entry.anchorKey,
      disclosureId: match?.entry.disclosureId,
    );
    setState(() {
      _mobilePage = tab;
      _mobileQuery?.clear();
      _expandedMobileSearchTabs.clear();
    });
    restoreFocusNextFrame(_ensureMobilePageHeaderFocus());
  }

  Widget _quietHeaderBtn(
    String label,
    VoidCallback onPressed, {
    BistreUiIcon? icon,
  }) => EngravedButton(
    label: label,
    quiet: true,
    compact: true,
    icon: icon,
    onPressed: onPressed,
  );

  Widget _buildMobileHeader(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    (SettingsTab, L10nKey, BistreUiIcon)? pageEntry,
    TextEditingController queryCtrl,
  ) {
    final stackTitle = textScaleOf(context) >= 1.3;
    final backBtn = _quietHeaderBtn(
      l10n.t(L10nKey.settingsTitle),
      _closeMobilePage,
      icon: BistreUiIcon.chevronStart,
    );
    final chatBtn = _quietHeaderBtn(
      l10n.t(L10nKey.settingsChat),
      ctrl.settingsController.closeSettings,
    );
    final rootHeading = bistreRow(
      [
        const BistreIcon.accent(BistreUiIcon.settings, size: 17),
        SettingsPageHeader(
          title: l10n.t(L10nKey.settingsTitle),
          role: InkTextRole.titleMedium,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          focusNode: _ensureMobileRootHeaderFocus(),
        ).flexible,
      ],
      spacing: BistreSpacing.s8,
      max: !stackTitle,
    );
    final topRow = stackTitle
        ? bistreWrap(
            [if (pageEntry != null) backBtn else rootHeading, chatBtn],
            spacing: BistreSpacing.s8,
            runSpacing: BistreSpacing.s8,
            alignment: WrapAlignment.spaceBetween,
            center: true,
          )
        : bistreRow([
            if (pageEntry != null) ...[
              backBtn,
              const SizedBox(width: BistreSpacing.s8),
              _pageTitle(theme, l10n, pageEntry).exp,
            ] else
              rootHeading.exp,
            const SizedBox(width: BistreSpacing.s8),
            chatBtn,
          ], max: true);
    return FocusTraversalGroup(
      child: ColoredBox(
        color: theme.bgSurface,
        child: BistreSafeArea(
          bottom: false,
          child: BistreSpacing.xy(BistreSpacing.s12, 10).pad(
            bistreColumn([
              topRow,
              if (pageEntry != null && stackTitle)
                _pageTitle(theme, l10n, pageEntry),
              if (pageEntry == null)
                BistreSearchField(
                  controller: queryCtrl,
                  focusNode: _ensureMobileQueryFocus(),
                  placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
                  semanticsLabel: l10n.t(L10nKey.settingsSearchPlaceholder),
                  clearSemanticsLabel: l10n.t(L10nKey.settingsClearSearch),
                  compact: true,
                  onChanged: (_) => setState(_expandedMobileSearchTabs.clear),
                  onClear: _clearMobileQuery,
                ),
            ], spacing: BistreSpacing.s8),
          ),
        ),
      ),
    );
  }

  Widget _buildMobileBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    SettingsTab? page,
    String q,
  ) {
    if (page != null) {
      return BistreSafeArea(
        top: false,
        includeKeyboard: true,
        child: buildAnchorScope(l10n, ctrl, child: buildActivePage(ctrl, page)),
      );
    }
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
        if (settingsTabMatches(
          l10n,
          ctrl.settingsController.settingsProjection,
          t,
          q,
        ))
          t,
    ];
    if (visible.isEmpty) {
      return FolioEmptyState(
        icon: BistreUiIcon.search,
        title: l10n.t(L10nKey.settingsSearchEmpty),
        actionLabel: q.isNotEmpty ? l10n.t(L10nKey.settingsClearSearch) : null,
        onAction: q.isNotEmpty ? _clearMobileQuery : null,
        padding: listPad,
        announce: true,
      );
    }
    return ScrollEdgeFade(
      fadeColor: theme.bgCanvas,
      child: ListView(
        primary: false,
        padding: listPad,
        children: _buildMobileRootRows(theme, l10n, ctrl, visible, q),
      ),
    );
  }

  void _resetSwipe() {
    _dragDx = 0;
    _backSwipeAllowed = false;
  }

  Widget buildMobile(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final ctrl = widget.controller;
    if ((ctrl.settingsController.pendingSettingsSectionKey != null ||
            ctrl.prefs.pendingSettingsAnchorKey != null) &&
        _mobilePage != ctrl.settingsTab) {
      _mobilePage = ctrl.settingsTab;
    }
    final page = _mobilePage, queryCtrl = _ensureMobileQuery();
    final q = queryCtrl.text.trim().toLowerCase();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final pageEntry = page == null
        ? null
        : kSettingsTabs.firstWhere((t) => t.$1 == page);
    return bistreColumn([
      _buildMobileHeader(context, theme, l10n, ctrl, pageEntry, queryCtrl),
      const FolioDivider(),
      SettingsErrorBanner.padded(
        ctrl,
        horizontal: BistreSpacing.s12,
        safeArea: true,
      ),
      Expanded(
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
            onHorizontalDragUpdate: (d) {
              if (_backSwipeAllowed) _dragDx += rtl ? -d.delta.dx : d.delta.dx;
            },
            onHorizontalDragEnd: (_) {
              if (_backSwipeAllowed && _dragDx > 72) handleBack();
              _resetSwipe();
            },
            onHorizontalDragCancel: _resetSwipe,
            child: FocusTraversalGroup(
              child: RepaintBoundary(
                child: FolioSwitchTransition(
                  transitionKey: page,
                  beginOffset: Offset(page != null ? 0.035 : -0.035, 0),
                  duration: BistreMotion.travelling,
                  reduceMotionOverride: ctrl.reduceMotionOverride,
                  child: _buildMobileBody(context, theme, l10n, ctrl, page, q),
                ),
              ),
            ),
          ),
        ),
      ),
    ], max: true);
  }

  List<Widget> _buildMobileRootRows(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
    List<(SettingsTab, L10nKey, BistreUiIcon)> visible,
    String query,
  ) {
    final rows = <Widget>[];
    SettingsNavGroup? prevGroup;
    for (final t in visible) {
      final group = settingsNavGroupFor(t.$1);
      if (group != prevGroup) {
        rows.add(
          buildSettingsNavGroupHeader(
            theme,
            settingsNavGroupLabel(l10n, group),
            showTopDivider: prevGroup != null,
            padding: BistreSpacing.steb(6, prevGroup != null ? 10 : 2, 6, 4),
          ),
        );
        prevGroup = group;
      } else {
        rows.add(const FolioDivider());
      }
      rows.add(
        MobileSettingsCard(
          icon: t.$3,
          label: l10n.t(t.$2),
          summary: settingsTabSummary(l10n, ctrl, t.$1),
          matches: settingsMatchingEntries(
            l10n,
            ctrl.settingsController.settingsProjection,
            t.$1,
            query,
          ),
          selected: _lastOpenedMobileTab == t.$1,
          focusNode: _ensureMobileCardFocusNodes()[t.$1],
          expanded: _expandedMobileSearchTabs.contains(t.$1),
          onToggleExpanded: () => setState(() {
            if (!_expandedMobileSearchTabs.add(t.$1)) {
              _expandedMobileSearchTabs.remove(t.$1);
            }
          }),
          onMatchTap: (m) => _openMobilePage(m.entry.tab, m),
          onTap: () => _openMobilePage(t.$1),
        ),
      );
    }
    return rows;
  }

  Widget _pageTitle(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    (SettingsTab, L10nKey, BistreUiIcon) entry,
  ) => bistreRow(
    [
      BistreIcon(entry.$3, size: 17, color: theme.accentBrass),
      SettingsPageHeader(
        title: l10n.t(entry.$2),
        role: InkTextRole.labelStrong,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        focusNode: _ensureMobilePageHeaderFocus(),
      ).exp,
    ],
    spacing: BistreSpacing.s8,
    max: true,
  );

  Widget buildAnchorScope(
    BistreLocalizationController l10n,
    FolioController ctrl, {
    required Widget child,
    bool active = true,
  }) {
    final sc = ctrl.settingsController;
    return SettingsAnchorScope(
      pendingAnchorKey: active ? ctrl.prefs.pendingSettingsAnchorKey : null,
      navigationSeq: ctrl.prefs.settingsNavigationSeq,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      onAnchorConsumed: ctrl.prefs.clearSettingsTarget,
      onHighlightCleared: sc.clearHighlightedSetting,
      announcementForAnchor: (anchorKey) {
        final entry = settingsSearchEntryByAnchor(
          sc.settingsProjection,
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
  }

  Widget buildActivePage(FolioController ctrl, SettingsTab tab) {
    final registrar = backRegistrarFor(tab);
    return switch (tab) {
      SettingsTab.general => GeneralSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registrar,
        shortcutsBuilder: (c) =>
            ShortcutsSettingsView(controller: c, embedded: true),
      ),
      SettingsTab.appearance => AppearanceSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registrar,
      ),
      SettingsTab.providers => ProvidersSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registrar,
      ),
      SettingsTab.defaultModels => DefaultModelsSettingsView(controller: ctrl),
      SettingsTab.trust => BudgetSafetySettingsView(controller: ctrl),
      SettingsTab.agent => AgentToolsSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registrar,
      ),
      SettingsTab.data => UpdatesStorageSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registrar,
      ),
    };
  }
}
