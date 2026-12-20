import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_settings_anchor.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/bistre_safe_area.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_helpers.dart' show SettingsHoverTile;
import 'settings_mobile.dart';
import 'settings_rows.dart' show SettingsSearchField;
import 'settings_search_registry.dart';

/// Settings pages in list order (wide nav and phone list): 7 focused pages (ADR-0022).
const List<(SettingsTab, L10nKey, BistreUiIcon)> kSettingsTabs =
    <(SettingsTab, L10nKey, BistreUiIcon)>[
      (SettingsTab.providers, L10nKey.settingsTabProviders, BistreUiIcon.key),
      (
        SettingsTab.assistants,
        L10nKey.settingsTabAssistants,
        BistreUiIcon.assistant,
      ),
      (SettingsTab.projects, L10nKey.settingsTabProjects, BistreUiIcon.folder),
      (
        SettingsTab.appearance,
        L10nKey.settingsTabAppearance,
        BistreUiIcon.palette,
      ),
      (SettingsTab.trust, L10nKey.settingsTabTrust, BistreUiIcon.shield),
      (SettingsTab.agent, L10nKey.settingsTabAgent, BistreUiIcon.code),
      (SettingsTab.updates, L10nKey.settingsTabUpdates, BistreUiIcon.download),
    ];

/// Full-window Studio Atelier Settings Workspace replacing the cramped modal popup.
/// Provides generous breathing room for Providers & Keys, Assistants, Appearance/Fonts,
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

  @override
  void registerSubpageBack(bool Function()? handler) {
    _subpageBack = handler;
  }

  @override
  void initState() {
    super.initState();
    widget.onRegisterBackHandler?.call(handleBack);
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

    return ColoredBox(
      color: theme.bgCanvas,
      child: FolioFadeSlide(
        beginOffset: const Offset(0, 0.015),
        fade: false,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isWide =
                (constraints.maxWidth / textScaleOf(context)) >=
                BistreBreakpoints.phone;
            wideLayout = isWide;
            if (!isWide) return buildMobile(context);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsTopBar(
                  title: l10n.t(L10nKey.settingsTitle),
                  backLabel: l10n.t(L10nKey.settingsBackToChat),
                  onBack: ctrl.closeSettings,
                ),
                const FolioDivider(),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: textScaledWidth(context, 256),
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
                              highlightedAnchorKey: ctrl.highlightedSettingKey,
                              onSelected: (tab, [match]) {
                                if (match != null) {
                                  ctrl.openSettingsAt(
                                    match.entry.tab,
                                    sectionKey: match.entry.sectionKey,
                                    settingKey: match.entry.anchorKey,
                                    anchorKey: match.entry.anchorKey,
                                    disclosureId: match.entry.disclosureId,
                                  );
                                } else {
                                  ctrl.openSettingsAt(tab);
                                }
                              },
                            ),
                          ),
                        ),
                      ),
                      const FolioDivider(vertical: true),
                      Expanded(
                        child: BistreSafeArea(
                          top: false,
                          start: false,
                          includeKeyboard: true,
                          child: SettingsAnchorScope(
                            pendingAnchorKey:
                                ctrl.prefs.pendingSettingsAnchorKey,
                            navigationSeq: ctrl.prefs.settingsNavigationSeq,
                            reduceMotionOverride: ctrl.reduceMotionOverride,
                            onAnchorConsumed: ctrl.prefs.clearSettingsTarget,
                            onHighlightCleared: ctrl.clearHighlightedSetting,
                            announcementForAnchor: (anchorKey) {
                              final entry = settingsSearchEntryByAnchor(
                                anchorKey,
                              );
                              if (entry == null) return null;
                              return l10n.t(
                                L10nKey.settingsSearchRevealed,
                                <String, Object?>{
                                  'label': l10n.t(entry.labelKey),
                                },
                              );
                            },
                            child: FolioFadeSlide(
                              key: ValueKey<SettingsTab>(ctrl.settingsTab),
                              beginOffset: const Offset(0, 0.012),
                              fade: false,
                              reduceMotionOverride: ctrl.reduceMotionOverride,
                              child: buildActivePage(ctrl, ctrl.settingsTab),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SettingsTopBar extends StatelessWidget {
  const _SettingsTopBar({
    required this.title,
    required this.backLabel,
    required this.onBack,
  });

  final String title;
  final String backLabel;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return ColoredBox(
      color: theme.bgCanvas,
      child: BistreSafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: BistreSpacing.s16,
            vertical: 10,
          ),
          child: Row(
            children: [
              EngravedButton(
                label: backLabel,
                compact: true,
                leading: BistreIcon(
                  BistreUiIcon.arrowBack,
                  size: 14,
                  color: theme.inkPrimary,
                ),
                onPressed: onBack,
              ),
              const SizedBox(width: 14),
              SizedBox(
                height: 18,
                width: 1,
                child: ColoredBox(color: theme.borderHairline),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: InkText(
                  title,
                  role: InkTextRole.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingsNavTile extends StatelessWidget {
  const _SettingsNavTile({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final BistreUiIcon icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SettingsHoverTile(
      label: label,
      selected: selected,
      borderRadius: BistreRadius.card,
      onTap: onTap,
      builder: (_, hovered) => DecoratedBox(
        decoration: BoxDecoration(
          color: selected
              ? theme.bgElevated
              : (hovered ? theme.hoverTint : null),
          borderRadius: BistreRadius.card,
          border: selected ? Border.all(color: theme.borderHairline) : null,
          boxShadow: selected ? theme.cardShadow : null,
        ),
        child: Padding(
          padding: const EdgeInsetsDirectional.symmetric(
            horizontal: 11,
            vertical: 9,
          ),
          child: Row(
            children: [
              // Active category: the single bold rubric mark.
              if (selected)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 8),
                  child: SizedBox(
                    width: kRubricMarkWidth,
                    height: 16,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.accentWax,
                        borderRadius: BistreRadius.tiny,
                      ),
                    ),
                  ),
                ),
              BistreIcon(
                icon,
                size: 15,
                color: selected ? theme.accentBrass : theme.inkSecondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: InkText(
                  label,
                  role: selected
                      ? InkTextRole.labelStrong
                      : InkTextRole.bodyCompact,
                  color: selected ? theme.inkPrimary : theme.inkSecondary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SearchableSettingsNav extends StatefulWidget {
  const _SearchableSettingsNav({
    required this.tabs,
    required this.selected,
    required this.onSelected,
    this.highlightedAnchorKey,
  });

  final List<(SettingsTab, L10nKey, BistreUiIcon)> tabs;
  final SettingsTab selected;
  final String? highlightedAnchorKey;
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
  }) => Padding(
    padding: EdgeInsetsDirectional.only(start: 30, bottom: accent ? 4 : 2),
    child: PressFeedback(
      pressScale: kRowPressScale,
      hoverScale: 1,
      child: PressableArea(
        label: label,
        onPressed: onPressed,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: active
                ? theme.accentBrass.withValues(alpha: theme.isDark ? 0.2 : 0.14)
                : null,
            borderRadius: BistreRadius.control,
          ),
          child: Padding(
            padding: EdgeInsetsDirectional.symmetric(
              horizontal: 8,
              vertical: accent ? 4 : 5,
            ),
            child: InkText(
              label,
              role: active ? InkTextRole.labelStrong : InkTextRole.captionMeta,
              color: accent
                  ? theme.accentBrass
                  : (active ? theme.inkPrimary : theme.inkSecondary),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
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
        .where((t) => settingsTabMatches(l10n, t, q))
        .toList();
    return ScrollEdgeFade(
      fadeColor: theme.bgSurface,
      child: ListView(
        primary: false,
        padding: const EdgeInsetsDirectional.fromSTEB(12, 16, 12, 20),
        children: [
          SettingsSearchField(
            controller: _query,
            focusNode: _focus,
            placeholder: l10n.t(L10nKey.settingsSearchPlaceholder),
            onSubmitted: () {
              if (visible.isEmpty) return;
              final firstTab = visible.first.$1;
              final matches = settingsMatchingEntries(l10n, firstTab, q);
              widget.onSelected(
                firstTab,
                matches.isNotEmpty ? matches.first : null,
              );
            },
            onChanged: () => setState(_expandedTabs.clear),
          ),
          const SizedBox(height: BistreSpacing.s12),
          for (final t in visible) ...[
            _SettingsNavTile(
              icon: t.$3,
              label: l10n.t(t.$2),
              selected: widget.selected == t.$1,
              onTap: () => widget.onSelected(t.$1),
            ),
            const SizedBox(height: 3),
            ...() {
              final matches = settingsMatchingEntries(l10n, t.$1, q);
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
                    onPressed: () => widget.onSelected(match.entry.tab, match),
                    active:
                        widget.highlightedAnchorKey == match.entry.anchorKey,
                  ),
                if (hasOverflow)
                  _buildSubItem(
                    theme,
                    label: isExpanded
                        ? l10n.t(L10nKey.settingsSearchShowLess)
                        : l10n.t(
                            L10nKey.settingsSearchShowMore,
                            <String, Object?>{
                              'count':
                                  matches.length -
                                  kSettingsSearchCollapsedLimit,
                            },
                          ),
                    accent: true,
                    onPressed: () => setState(() {
                      if (!_expandedTabs.add(t.$1)) _expandedTabs.remove(t.$1);
                    }),
                  ),
              ];
            }(),
          ],
          if (visible.isEmpty)
            Padding(
              padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
              child: InkText(
                l10n.t(L10nKey.settingsSearchEmpty),
                role: InkTextRole.captionMeta,
                color: theme.inkMuted,
              ),
            ),
        ],
      ),
    );
  }
}
