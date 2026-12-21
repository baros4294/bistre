import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../agent/agent_tools_settings_view.dart';
import '../appearance/appearance_settings_view.dart';
import '../library/assistants_settings_view.dart';
import '../library/projects_settings_view.dart';
import '../providers/budget_safety_settings_view.dart';
import '../providers/providers_settings_view.dart';
import 'diagnostic_log_card.dart' show MobileSettingsCard;
import 'settings_error_banner.dart';
import 'settings_helpers.dart' show disposeNotifiers;
import 'settings_rows.dart' show SettingsSearchField;
import 'settings_search_registry.dart';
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
  /// an explicit link to a specific page (including Providers & Keys) opens that page directly.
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
    setState(() => _mobilePage = null);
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
    if ((ctrl.pendingSettingsSectionKey != null ||
            ctrl.prefs.pendingSettingsAnchorKey != null) &&
        _mobilePage != ctrl.settingsTab) {
      _mobilePage = ctrl.settingsTab;
    }
    final page = _mobilePage;
    final q = _mobileQuery.text.trim().toLowerCase();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    // At large text scales the page name gets its own row instead of ellipsizing beside buttons.
    final stackTitle = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    final pageEntry = page == null
        ? null
        : kSettingsTabs.firstWhere((t) => t.$1 == page);

    final backButton = EngravedButton(
      label: l10n.t(L10nKey.settingsTitle),
      compact: true,
      leading: BistreIcon(
        BistreUiIcon.chevronStart,
        size: 13,
        color: theme.inkSecondary,
      ),
      onPressed: _closeMobilePage,
    );
    final chatButton = EngravedButton(
      label: l10n.t(L10nKey.settingsChat),
      compact: true,
      onPressed: ctrl.closeSettings,
    );
    final rootHeading = Row(
      mainAxisSize: stackTitle ? MainAxisSize.min : MainAxisSize.max,
      children: [
        BistreIcon(BistreUiIcon.settings, size: 17, color: theme.accentBrass),
        const SizedBox(width: BistreSpacing.s8),
        Flexible(
          child: SettingsPageHeader(
            title: l10n.t(L10nKey.settingsTitle),
            role: InkTextRole.titleMedium,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            focusNode: _mobileRootHeaderFocus,
          ),
        ),
      ],
    );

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
                    if (pageEntry != null) backButton else rootHeading,
                    chatButton,
                  ],
                )
              else
                Row(
                  children: [
                    if (pageEntry != null) ...[
                      backButton,
                      const SizedBox(width: BistreSpacing.s8),
                      Expanded(child: _pageTitle(theme, l10n, pageEntry)),
                    ] else
                      Expanded(child: rootHeading),
                    const SizedBox(width: BistreSpacing.s8),
                    chatButton,
                  ],
                ),
              if (pageEntry != null && stackTitle) ...[
                const SizedBox(height: BistreSpacing.s8),
                _pageTitle(theme, l10n, pageEntry),
              ],
              if (page == null) ...[
                const SizedBox(height: BistreSpacing.s8),
                SettingsSearchField(
                  controller: _mobileQuery,
                  focusNode: _mobileQueryFocus,
                  placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
                  onChanged: () => setState(_expandedMobileSearchTabs.clear),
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
        child: buildAnchorScope(l10n, ctrl, child: buildActivePage(ctrl, page)),
      );
    } else {
      final safeBody = bistreDirectionalSafePadding(
        context,
        top: false,
        includeKeyboard: true,
      );
      final listPad = EdgeInsetsDirectional.fromSTEB(
        BistreSpacing.s12 + safeBody.start,
        BistreSpacing.s12,
        BistreSpacing.s12 + safeBody.end,
        BistreSpacing.s12 + safeBody.bottom,
      );
      final visible = [
        for (final t in kSettingsTabs)
          if (settingsTabMatches(l10n, t, q)) t,
      ];
      body = visible.isEmpty
          ? BistreLiveStatus.text(
              l10n.t(L10nKey.settingsSearchEmpty),
              color: theme.inkMuted,
              padding: listPad,
              debounce: BistreLiveStatus.defaultDebounce,
            )
          : ScrollEdgeFade(
              fadeColor: theme.bgCanvas,
              child: ListView.separated(
                primary: false,
                padding: listPad,
                itemCount: visible.length,
                separatorBuilder: (_, _) => const SizedBox(height: 10),
                itemBuilder: (_, i) {
                  final t = visible[i];
                  final matches = settingsMatchingEntries(l10n, t.$1, q);
                  return MobileSettingsCard(
                    icon: t.$3,
                    label: l10n.t(t.$2),
                    summary: _summary(l10n, t.$1),
                    matches: matches,
                    focusNode: _mobileCardFocusNodes[t.$1],
                    expanded: _expandedMobileSearchTabs.contains(t.$1),
                    onToggleExpanded: () => setState(() {
                      if (!_expandedMobileSearchTabs.add(t.$1)) {
                        _expandedMobileSearchTabs.remove(t.$1);
                      }
                    }),
                    onMatchTap: _openMobileMatch,
                    onTap: () => _openMobilePage(t.$1),
                  );
                },
              ),
            );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
        child: SettingsPageHeader(
          title: l10n.t(entry.$2),
          role: InkTextRole.labelStrong,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          focusNode: _mobilePageHeaderFocus,
        ),
      ),
    ],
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
      final entry = settingsSearchEntryByAnchor(anchorKey);
      return entry == null
          ? null
          : l10n.t(L10nKey.settingsSearchRevealed, <String, Object?>{
              'label': l10n.t(entry.labelKey),
            });
    },
    child: child,
  );

  Widget buildActivePage(FolioController ctrl, SettingsTab tab) {
    return switch (tab) {
      SettingsTab.providers => ProvidersSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registerSubpageBack,
      ),
      SettingsTab.assistants => AssistantsSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registerSubpageBack,
      ),
      SettingsTab.projects => ProjectsSettingsView(
        controller: ctrl,
        onRegisterBackHandler: registerSubpageBack,
      ),
      SettingsTab.appearance => AppearanceSettingsView(controller: ctrl),
      SettingsTab.trust => BudgetSafetySettingsView(controller: ctrl),
      SettingsTab.agent => AgentToolsSettingsView(controller: ctrl),
      SettingsTab.updates => UpdatesStorageSettingsView(controller: ctrl),
    };
  }
}
