import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/controls/resize_divider.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_error_banner.dart';
import '../shared/settings_helpers.dart' show buildSettingsHoverTile;
import '../shared/settings_rows.dart' show buildSettingsSearchField;
import '../shared/settings_search.dart';
import 'settings_mobile.dart';

/// Settings pages in list order (wide nav and phone list): 7 focused pages.
const List<(SettingsTab, L10nKey, BistreUiIcon)> kSettingsTabs =
    <(SettingsTab, L10nKey, BistreUiIcon)>[
      (SettingsTab.general, L10nKey.settingsTabGeneral, BistreUiIcon.sliders),
      (
        SettingsTab.appearance,
        L10nKey.settingsTabAppearance,
        BistreUiIcon.palette,
      ),
      (SettingsTab.providers, L10nKey.settingsTabProviders, BistreUiIcon.key),
      (
        SettingsTab.defaultModels,
        L10nKey.settingsTabDefaultModels,
        BistreUiIcon.think,
      ),
      (SettingsTab.trust, L10nKey.settingsTabTrust, BistreUiIcon.shield),
      (SettingsTab.agent, L10nKey.settingsTabAgent, BistreUiIcon.terminal),
      (SettingsTab.data, L10nKey.settingsTabData, BistreUiIcon.server),
    ];

/// Localized 1-line summary for each top-level Settings tab (shared by desktop nav & phone list).
String settingsTabSummary(
  BistreLocalizationController l10n,
  FolioController ctrl,
  SettingsTab tab,
) => switch (tab) {
  SettingsTab.general => l10n.t(L10nKey.settingsSubGeneral),
  SettingsTab.appearance => l10n.t(L10nKey.settingsSubAppearance),
  SettingsTab.providers => l10n.joinMeta([
    if (ctrl.activeProvider?.name.isNotEmpty ?? false)
      ctrl.activeProvider!.name,
    l10n.t(L10nKey.settingsSubProviders, {'count': ctrl.providers.length}),
  ]),
  SettingsTab.defaultModels => l10n.t(L10nKey.settingsSubDefaultModels),
  SettingsTab.trust => l10n.t(L10nKey.settingsSubTrust),
  SettingsTab.agent => l10n.t(L10nKey.settingsSubAgent),
  SettingsTab.data => l10n.t(L10nKey.settingsSubUpdates),
};

/// Full-window Studio Atelier Settings Workspace replacing the cramped modal popup.
/// Provides generous breathing room for Providers, Appearance/Fonts,
/// Safety & Unlimited Budget, Updates & Local Storage, Language, and Custom Shortcuts.
///
/// At 720 px and wider the page list sits beside the page. Narrower windows (phones, large
/// text) use the compact phone layout (`settings_mobile.dart`): a card list of pages,
/// one page at a time, with Android back and a start-edge swipe stepping back.
class SettingsWorkspace extends StatefulWidget {
  const SettingsWorkspace({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  State<SettingsWorkspace> createState() => _SettingsWorkspaceState();
}

class _SettingsWorkspaceState extends State<SettingsWorkspace>
    with MobileSettingsMixin {
  FolioController get controller => widget.controller;
  bool Function()? _subpageBack;
  SettingsTab? _lastTab;
  double _tabDirection = 1.0;
  double? _customNavWidth;
  final FocusNode _activePaneFocus = FocusNode(
    debugLabel: 'settings_active_pane',
  );

  @override
  void registerSubpageBack(bool Function()? handler) {
    _subpageBack = handler;
  }

  @override
  void initState() {
    super.initState();
    widget.onRegisterBackHandler?.call(handleBack);
    if (controller.settingsProjection.sections.isEmpty) {
      unawaited(controller.refreshSettingsProjection());
    }
  }

  @override
  void didUpdateWidget(covariant SettingsWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onRegisterBackHandler != widget.onRegisterBackHandler) {
      oldWidget.onRegisterBackHandler?.call(null);
      widget.onRegisterBackHandler?.call(handleBack);
    }
  }

  @override
  void dispose() {
    widget.onRegisterBackHandler?.call(null);
    _subpageBack = null;
    _activePaneFocus.dispose();
    disposeMobile();
    super.dispose();
  }

  /// Android back order: active sub-page, mobile search, mobile page, then close Settings.
  @override
  bool handleBack() {
    if (!mounted) return false;
    if (_subpageBack?.call() == true) return true;
    if (stepBack()) return true;
    controller.closeSettings();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final ctrl = controller;

    final activeTab = ctrl.settingsTab;
    if (_lastTab != null && _lastTab != activeTab) {
      final prevIdx = kSettingsTabs.indexWhere((t) => t.$1 == _lastTab);
      final nextIdx = kSettingsTabs.indexWhere((t) => t.$1 == activeTab);
      _tabDirection = nextIdx >= prevIdx ? 1.0 : -1.0;
    }
    _lastTab = activeTab;

    return ColoredBox(
      color: theme.bgCanvas,
      child: FolioFadeSlide(
        beginOffset: const Offset(0, 0.015),
        fade: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isWide =
                constraints.maxWidth >= BistreBreakpoints.inspectorDock ||
                (constraints.maxWidth / textScaleOf(context)) >=
                    BistreBreakpoints.phone;
            wideLayout = isWide;
            if (!isWide) return buildMobile(context);
            final baseNav = (constraints.maxWidth * 0.22).clamp(248.0, 340.0);
            final maxNavWidth = math
                .min(
                  BistreSpacing.settingsNavMaxWidth,
                  math.max(
                    BistreSpacing.settingsNavMinWidth,
                    constraints.maxWidth - 420.0,
                  ),
                )
                .clamp(
                  BistreSpacing.settingsNavMinWidth,
                  BistreSpacing.settingsNavMaxWidth,
                );
            final defaultNavWidth = math
                .min(
                  baseNav * math.min(textScaleOf(context), 1.35),
                  constraints.maxWidth * 0.36,
                )
                .clamp(BistreSpacing.settingsNavMinWidth, maxNavWidth);
            final navWidth = (_customNavWidth ?? defaultNavWidth).clamp(
              BistreSpacing.settingsNavMinWidth,
              maxNavWidth,
            );
            final showSummaries =
                navWidth >= 280.0 && textScaleOf(context) < 1.5;
            return bistreColumn([
              _buildTopBar(theme, l10n, ctrl),
              const FolioDivider(),
              Stack(
                clipBehavior: Clip.none,
                children: [
                  bistreRow(
                    [
                      SizedBox(
                        width: navWidth,
                        child: ColoredBox(
                          color: theme.bgSurface.withValues(
                            alpha: theme.isDark ? 0.55 : 0.65,
                          ),
                          child: BistreSafeArea(
                            top: false,
                            end: false,
                            includeKeyboard: true,
                            child: _SearchableSettingsNav(
                              tabs: kSettingsTabs,
                              selected: ctrl.settingsTab,
                              projection: ctrl.settingsProjection,
                              highlightedAnchorKey: ctrl.highlightedSettingKey,
                              reduceMotionOverride: ctrl.reduceMotionOverride,
                              summaryFor: showSummaries
                                  ? (tab) => settingsTabSummary(l10n, ctrl, tab)
                                  : null,
                              onSelected: (tab, [match]) {
                                ctrl.openSettingsAt(
                                  match?.entry.tab ?? tab,
                                  sectionKey: match?.entry.sectionKey,
                                  settingKey: match?.entry.anchorKey,
                                  anchorKey: match?.entry.anchorKey,
                                  disclosureId: match?.entry.disclosureId,
                                );
                                restoreFocusNextFrame(_activePaneFocus);
                              },
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 1),
                      BistreSafeArea(
                        top: false,
                        start: false,
                        includeKeyboard: true,
                        child: SettingsErrorBanner.wrapPane(
                          ctrl,
                          child: buildAnchorScope(
                            l10n,
                            ctrl,
                            child: Focus(
                              focusNode: _activePaneFocus,
                              skipTraversal: true,
                              child: RepaintBoundary(
                                child: FolioFadeSlide(
                                  key: ValueKey<SettingsTab>(activeTab),
                                  beginOffset: Offset(0, 0.018 * _tabDirection),
                                  fade: true,
                                  duration: BistreMotion.travelling,
                                  reduceMotionOverride:
                                      ctrl.reduceMotionOverride,
                                  child: buildActivePage(ctrl, activeTab),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ).exp,
                    ],
                    max: true,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                  ),
                  PositionedDirectional(
                    start: navWidth,
                    top: 0,
                    bottom: 0,
                    child: ResizeDivider(
                      key: const ValueKey<String>(
                        'settings.nav_resize_divider',
                      ),
                      width: navWidth,
                      defaultWidth: defaultNavWidth,
                      minWidth: BistreSpacing.settingsNavMinWidth,
                      maxWidth: maxNavWidth,
                      paneSide: ResizePaneSide.leading,
                      reduceMotionOverride: ctrl.reduceMotionOverride,
                      semanticsLabel: l10n.t(L10nKey.shellResizeSettingsNav),
                      semanticsHint: l10n.t(L10nKey.shellResizeHint),
                      onChanged: (next) => setState(() {
                        _customNavWidth = (next - defaultNavWidth).abs() < 0.25
                            ? null
                            : next;
                      }),
                    ),
                  ),
                ],
              ).exp,
            ], max: true);
          },
        ),
      ),
    );
  }

  Widget _buildTopBar(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    FolioController ctrl,
  ) => ColoredBox(
    color: theme.reducedEffects
        ? theme.bgCanvas
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.45),
    child: BistreSafeArea(
      bottom: false,
      child: ConstrainedBox(
        key: const ValueKey<String>('settings.top_bar_band'),
        constraints: const BoxConstraints(
          minHeight: BistreSpacing.topBarHeight,
        ),
        child: BistreSpacing.xy(BistreSpacing.s16, 8).pad(
          bistreRow(
            [
              EngravedButton(
                label: l10n.t(L10nKey.settingsBackToChat),
                tonal: true,
                compact: true,
                icon: BistreUiIcon.arrowBack,
                iconSize: 14,
                iconColor: theme.inkPrimary,
                onPressed: ctrl.closeSettings,
              ),
              SizedBox(
                height: 18,
                width: 1,
                child: ColoredBox(color: theme.borderHairline),
              ),
              SettingsPageHeader(
                title: l10n.t(L10nKey.settingsTitle),
                role: InkTextRole.titleMedium,
                fontWeight: FontWeight.w600,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ).exp,
            ],
            spacing: 14,
            max: true,
          ),
        ),
      ),
    ),
  );
}

class _SearchableSettingsNav extends StatefulWidget {
  const _SearchableSettingsNav({
    required this.tabs,
    required this.selected,
    required this.projection,
    required this.onSelected,
    this.summaryFor,
    this.highlightedAnchorKey,
    this.reduceMotionOverride = false,
  });

  final List<(SettingsTab, L10nKey, BistreUiIcon)> tabs;
  final SettingsTab selected;
  final EngineSettingsProjection projection;
  final String Function(SettingsTab tab)? summaryFor;
  final String? highlightedAnchorKey;
  final bool reduceMotionOverride;
  final void Function(SettingsTab tab, [SettingsSearchMatch? match]) onSelected;

  @override
  State<_SearchableSettingsNav> createState() => _SearchableSettingsNavState();
}

class _SearchableSettingsNavState extends State<_SearchableSettingsNav> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();
  final Set<SettingsTab> _expandedTabs = <SettingsTab>{};

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  Widget _buildSubItem(
    BistreThemeData theme, {
    required String label,
    required VoidCallback onPressed,
    bool active = false,
    bool accent = false,
    bool? expanded,
  }) => BistreSpacing.only(s: 30, b: accent ? 4 : 2).pad(
    PressFeedback(
      pressScale: kRowPressScale,
      hoverScale: 1,
      child: PressableArea(
        label: label,
        selected: expanded == null ? active : null,
        expanded: expanded,
        onPressed: onPressed,
        child: bistrePanel(
          active
              ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.2 : 0.14)
              : null,
          radius: BistreRadius.control,
          padding: BistreSpacing.xy(8, accent ? 4 : 5),
          child: InkText(
            label,
            role: active ? InkTextRole.labelStrong : InkTextRole.captionMeta,
            color: accent
                ? theme.accentBrass
                : (active ? theme.inkPrimary : theme.inkSecondary),
            singleLine: true,
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final q = _query.text.trim().toLowerCase();
    final visible = widget.tabs
        .where((t) => settingsTabMatches(l10n, widget.projection, t, q))
        .toList();
    return ScrollEdgeFade(
      fadeColor: theme.bgSurface,
      child: ListView(
        primary: false,
        padding: BistreSpacing.steb(16, 18, 16, 20),
        children: [
          buildSettingsSearchField(
            l10n,
            controller: _query,
            focusNode: _focus,
            placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
            onSubmitted: () {
              if (visible.isEmpty) return;
              final firstTab = visible.first.$1;
              final matches = settingsMatchingEntries(
                l10n,
                widget.projection,
                firstTab,
                q,
              );
              widget.onSelected(
                firstTab,
                matches.isNotEmpty ? matches.first : null,
              );
            },
            onChanged: () => setState(_expandedTabs.clear),
          ),
          const SizedBox(height: BistreSpacing.s12),
          if (visible.isNotEmpty)
            SlidingRubricSelectionRail<SettingsTab>(
              selected: visible.any((t) => t.$1 == widget.selected)
                  ? widget.selected
                  : null,
              itemIds: [for (final t in visible) t.$1],
              reduceMotionOverride: widget.reduceMotionOverride,
              barStartInset: 12,
              builder: (_, keyFor, gliding) => bistreColumn([
                for (final t in visible) ...[
                  KeyedSubtree(
                    key: keyFor(t.$1),
                    child: _buildNavTile(
                      theme,
                      t.$3,
                      l10n.t(t.$2),
                      widget.summaryFor?.call(t.$1),
                      widget.selected == t.$1,
                      () => widget.onSelected(t.$1),
                      suppressActiveChrome: gliding && widget.selected == t.$1,
                    ),
                  ),
                  const SizedBox(height: 4),
                  ...() {
                    final matches = settingsMatchingEntries(
                      l10n,
                      widget.projection,
                      t.$1,
                      q,
                    );
                    final isExpanded = _expandedTabs.contains(t.$1);
                    final hasOverflow =
                        matches.length > kSettingsSearchCollapsedLimit;
                    final shown = isExpanded || !hasOverflow
                        ? matches
                        : matches.take(kSettingsSearchCollapsedLimit);
                    return <Widget>[
                      for (final match in shown)
                        _buildSubItem(
                          theme,
                          label: match.label,
                          onPressed: () =>
                              widget.onSelected(match.entry.tab, match),
                          active:
                              widget.highlightedAnchorKey ==
                              match.entry.anchorKey,
                        ),
                      if (hasOverflow)
                        _buildSubItem(
                          theme,
                          label: settingsSearchOverflowLabel(
                            l10n,
                            matches.length,
                            expanded: isExpanded,
                          ),
                          accent: true,
                          expanded: isExpanded,
                          onPressed: () => setState(() {
                            if (!_expandedTabs.add(t.$1)) {
                              _expandedTabs.remove(t.$1);
                            }
                          }),
                        ),
                    ];
                  }(),
                ],
              ]),
            ),
          if (visible.isEmpty)
            FolioEmptyState.compact(
              icon: BistreUiIcon.search,
              title: l10n.t(L10nKey.settingsSearchEmpty),
              actionLabel: q.isNotEmpty
                  ? l10n.t(L10nKey.settingsClearSearch)
                  : null,
              onAction: q.isNotEmpty
                  ? () {
                      _query.clear();
                      setState(_expandedTabs.clear);
                    }
                  : null,
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              announce: true,
            ),
        ],
      ),
    );
  }

  Widget _buildNavTile(
    BistreThemeData theme,
    BistreUiIcon icon,
    String label,
    String? summary,
    bool selected,
    VoidCallback onTap, {
    bool suppressActiveChrome = false,
  }) {
    final showResting = selected && !suppressActiveChrome;
    final hasSummary = summary != null && summary.isNotEmpty;
    final activeFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgElevated,
          );
    return buildSettingsHoverTile(
      label: label,
      selected: selected,
      borderRadius: BistreRadius.card,
      onTap: onTap,
      builder: (_, hovered) => bistrePanel(
        showResting
            ? activeFill
            : (!selected && hovered ? theme.hoverTint : null),
        radius: BistreRadius.card,
        border: showResting && theme.reducedEffects
            ? theme.borderControl
            : null,
        padding: BistreSpacing.xy(12, hasSummary ? 10 : 9),
        child: bistreRow([
          if (showResting) ...[
            SizedBox(
              key: const ValueKey<String>('settings_nav_active_rubric'),
              width: 2.5,
              height: hasSummary ? 24 : 18,
              child: bistrePanel(theme.accentBrass, radius: BistreRadius.tiny),
            ),
            const SizedBox(width: 9.5),
          ] else if (selected)
            const SizedBox(width: 12),
          icon.glyph(16, selected ? theme.accentBrass : theme.inkSecondary),
          const SizedBox(width: 11),
          bistreColumn(
            [
              InkText(
                label,
                role: selected
                    ? InkTextRole.labelStrong
                    : InkTextRole.bodyCompact,
                color: selected ? theme.inkPrimary : theme.inkSecondary,
                singleLine: true,
              ),
              if (hasSummary)
                InkText.caption(
                  summary,
                  color: selected ? theme.inkSecondary : theme.inkMuted,
                  singleLine: true,
                ),
            ],
            spacing: 1,
            start: true,
          ).exp,
        ], max: true),
      ),
    );
  }
}
