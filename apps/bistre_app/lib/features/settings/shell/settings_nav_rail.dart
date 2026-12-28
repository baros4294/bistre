import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/motion/sliding_rubric_rail.dart';
import '../../../design/overlays/overlay_focus_trap.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../shared/settings_helpers.dart' show buildSettingsHoverTile;
import '../shared/settings_rows.dart' show buildSettingsSearchField;
import '../shared/settings_search.dart';

/// Navigation groups for Settings shared by the desktop rail and mobile list.
enum SettingsNavGroup { workspace, models, system }

/// Maps each top-level [SettingsTab] to its [SettingsNavGroup].
SettingsNavGroup settingsNavGroupFor(SettingsTab tab) => switch (tab) {
  SettingsTab.general || SettingsTab.appearance => SettingsNavGroup.workspace,
  SettingsTab.providers || SettingsTab.defaultModels => SettingsNavGroup.models,
  SettingsTab.trust ||
  SettingsTab.agent ||
  SettingsTab.data => SettingsNavGroup.system,
};

/// Returns the localized eyebrow label for [group].
String settingsNavGroupLabel(
  BistreLocalizationController l10n,
  SettingsNavGroup group,
) => switch (group) {
  SettingsNavGroup.workspace => l10n.t(L10nKey.settingsNavGroupWorkspace),
  SettingsNavGroup.models => l10n.t(L10nKey.settingsNavGroupModels),
  SettingsNavGroup.system => l10n.t(L10nKey.settingsNavGroupSystem),
};

/// Renders a `1 px` horizontal divider and an `InkTextRole.sectionEyebrow` group heading.
Widget buildSettingsNavGroupHeader(
  BistreThemeData theme,
  String label, {
  required bool showTopDivider,
  EdgeInsetsGeometry? padding,
}) => bistreColumn([
  if (showTopDivider)
    const Padding(
      padding: EdgeInsetsDirectional.only(top: 6, bottom: 2),
      child: FolioDivider(),
    ),
  Padding(
    padding:
        padding ??
        EdgeInsetsDirectional.fromSTEB(12, showTopDivider ? 8 : 4, 12, 4),
    child: InkText(
      label,
      role: InkTextRole.sectionEyebrow,
      color: theme.inkMuted,
      isHeader: true,
      singleLine: true,
    ),
  ),
]);

/// Desktop split-pane Settings navigation rail with `InkTextRole.sectionEyebrow`
/// group headers, `1 px` `FolioDivider` rules, flush `2 px` directional start-edge
/// active rail (`accentBrass` / `borderControl` in High Contrast), and cached
/// [FuzzySearchIndex] live filtering across all settings.
class SearchableSettingsNav extends StatefulWidget {
  const SearchableSettingsNav({
    super.key,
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
  State<SearchableSettingsNav> createState() => _SearchableSettingsNavState();
}

class _SearchableSettingsNavState extends State<SearchableSettingsNav> {
  final TextEditingController _query = TextEditingController();
  final FocusNode _focus = FocusNode();
  final KeyedFocusNodes _tabFocus = KeyedFocusNodes('settings_nav_tab');
  final Set<SettingsTab> _expandedTabs = <SettingsTab>{};

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    _tabFocus.dispose();
    super.dispose();
  }

  KeyEventResult _handleNavKey(
    KeyEvent event,
    List<(SettingsTab, L10nKey, BistreUiIcon)> visible,
  ) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (event is KeyDownEvent &&
        key == LogicalKeyboardKey.escape &&
        _query.text.isNotEmpty) {
      _clearQuery();
      return KeyEventResult.handled;
    }
    if (visible.isEmpty) return KeyEventResult.ignored;
    final nodes = [for (final t in visible) _tabFocus.nodeFor(t.$1.name)];
    if (_focus.hasFocus) {
      if (key == LogicalKeyboardKey.arrowDown) {
        nodes.first.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final cur = nodes.indexWhere((n) => n.hasFocus);
    if (cur < 0) return KeyEventResult.ignored;
    final int? target = switch (key) {
      LogicalKeyboardKey.arrowDown => (cur + 1) % nodes.length,
      LogicalKeyboardKey.arrowUp => (cur - 1 + nodes.length) % nodes.length,
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => nodes.length - 1,
      _ => null,
    };
    if (target == null) return KeyEventResult.ignored;
    final node = nodes[target];
    node.requestFocus();
    if (node.context case final ctx? when ctx.mounted) {
      Scrollable.ensureVisible(
        ctx,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ).ignore();
    }
    return KeyEventResult.handled;
  }

  void _clearQuery() {
    _query.clear();
    setState(_expandedTabs.clear);
    _focus.requestFocus();
  }

  Widget _buildSubItem(
    BuildContext context,
    BistreThemeData theme, {
    required String label,
    required String query,
    required VoidCallback onPressed,
    bool active = false,
    bool accent = false,
    bool? expanded,
  }) {
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    return BistreSpacing.only(s: 24, b: accent ? 4 : 2).pad(
      PressFeedback(
        pressScale: kRowPressScale,
        hoverScale: 1,
        child: PressableArea(
          label: label,
          selected: expanded == null ? active : null,
          expanded: expanded,
          onPressed: onPressed,
          child: Stack(
            children: [
              bistrePanel(
                active
                    ? theme.accentBrass.withValues(
                        alpha: theme.isDark ? 0.18 : 0.12,
                      )
                    : null,
                radius: BistreRadius.control,
                padding: BistreSpacing.steb(
                  10,
                  accent ? 4 : 5,
                  8,
                  accent ? 4 : 5,
                ),
                child: accent
                    ? InkText(
                        label,
                        role: InkTextRole.captionMeta,
                        color: railColor,
                        singleLine: true,
                      )
                    : buildFuzzyHighlightedLabel(
                        context: context,
                        theme: theme,
                        text: label,
                        query: query,
                        isSelected: active,
                      ),
              ),
              if (active)
                PositionedDirectional(
                  start: 0,
                  top: 4,
                  bottom: 4,
                  width: 2,
                  child: ColoredBox(color: railColor),
                ),
            ],
          ),
        ),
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
    FocusNode? focusNode,
    bool suppressActiveChrome = false,
  }) {
    final showResting = selected && !suppressActiveChrome;
    final hasSummary = summary != null && summary.isNotEmpty;
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final activeFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgElevated,
          );
    return buildSettingsHoverTile(
      focusNode: focusNode,
      label: label,
      selected: selected,
      onTap: onTap,
      builder: (_, hovered) => Stack(
        children: [
          bistrePanel(
            showResting
                ? activeFill
                : (!selected && hovered ? theme.hoverTint : null),
            radius: BistreRadius.control,
            border: showResting && theme.reducedEffects
                ? theme.borderControl
                : null,
            padding: BistreSpacing.steb(
              14,
              hasSummary ? 9 : 8,
              12,
              hasSummary ? 9 : 8,
            ),
            child: bistreRow([
              icon.glyph(15, selected ? railColor : theme.inkSecondary),
              const SizedBox(width: 10),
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
          if (showResting)
            PositionedDirectional(
              start: 0,
              top: 6,
              bottom: 6,
              width: 2,
              child: ColoredBox(
                key: const ValueKey<String>('settings_nav_active_rubric'),
                color: railColor,
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _buildNavGroupChildren(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<(SettingsTab, L10nKey, BistreUiIcon)> visible,
    String q,
    Key Function(SettingsTab) keyFor,
    bool gliding,
  ) {
    final children = <Widget>[];
    SettingsNavGroup? prevGroup;
    for (final t in visible) {
      final group = settingsNavGroupFor(t.$1);
      if (group != prevGroup) {
        children.add(
          buildSettingsNavGroupHeader(
            theme,
            settingsNavGroupLabel(l10n, group),
            showTopDivider: prevGroup != null,
          ),
        );
        prevGroup = group;
      }
      children.add(
        KeyedSubtree(
          key: keyFor(t.$1),
          child: _buildNavTile(
            theme,
            t.$3,
            l10n.t(t.$2),
            widget.summaryFor?.call(t.$1),
            widget.selected == t.$1,
            () => widget.onSelected(t.$1),
            focusNode: _tabFocus.nodeFor(t.$1.name),
            suppressActiveChrome: gliding && widget.selected == t.$1,
          ),
        ),
      );
      children.add(const SizedBox(height: 2));
      final matches = settingsMatchingEntries(l10n, widget.projection, t.$1, q);
      final isExpanded = _expandedTabs.contains(t.$1);
      final hasOverflow = matches.length > kSettingsSearchCollapsedLimit;
      final shown = isExpanded || !hasOverflow
          ? matches
          : matches.take(kSettingsSearchCollapsedLimit);
      for (final match in shown) {
        children.add(
          _buildSubItem(
            context,
            theme,
            label: match.label,
            query: q,
            onPressed: () => widget.onSelected(match.entry.tab, match),
            active: widget.highlightedAnchorKey == match.entry.anchorKey,
          ),
        );
      }
      if (hasOverflow) {
        children.add(
          _buildSubItem(
            context,
            theme,
            label: settingsSearchOverflowLabel(
              l10n,
              matches.length,
              expanded: isExpanded,
            ),
            query: '',
            accent: true,
            expanded: isExpanded,
            onPressed: () => setState(() {
              if (!_expandedTabs.add(t.$1)) {
                _expandedTabs.remove(t.$1);
              }
            }),
          ),
        );
      }
    }
    return children;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    final theme = BistreTheme.of(context);
    final q = _query.text.trim();
    final visible = widget.tabs
        .where((t) => settingsTabMatches(l10n, widget.projection, t, q))
        .toList(growable: false);
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final (matchedCount, totalCount) = q.isEmpty
        ? (0, 0)
        : settingsSearchMatchCounts(l10n, widget.projection, q);

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _handleNavKey(event, visible),
      child: RepaintBoundary(
        child: ScrollEdgeFade(
          fadeColor: theme.bgSurface,
          child: ListView(
            primary: false,
            padding: BistreSpacing.steb(12, 16, 12, 20),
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
              if (q.isNotEmpty)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(4, 6, 4, 2),
                  child: bistreRow([
                    InkText.caption(
                      '$matchedCount / $totalCount',
                      key: const ValueKey<String>('settings_nav_search_count'),
                      color: theme.inkMuted,
                      tabularFigures: true,
                      textDirection: TextDirection.ltr,
                      singleLine: true,
                    ),
                  ]),
                ),
              const SizedBox(height: BistreSpacing.s8),
              if (visible.isNotEmpty)
                SlidingRubricSelectionRail<SettingsTab>(
                  selected: visible.any((t) => t.$1 == widget.selected)
                      ? widget.selected
                      : null,
                  itemIds: [for (final t in visible) t.$1],
                  reduceMotionOverride: widget.reduceMotionOverride,
                  barStartInset: 0,
                  barWidth: 2.0,
                  barColor: railColor,
                  borderRadius: BistreRadius.control,
                  builder: (_, keyFor, gliding) => bistreColumn(
                    _buildNavGroupChildren(
                      context,
                      theme,
                      l10n,
                      visible,
                      q,
                      keyFor,
                      gliding,
                    ),
                  ),
                ),
              if (visible.isEmpty)
                FolioEmptyState.compact(
                  icon: BistreUiIcon.search,
                  title: l10n.t(L10nKey.settingsSearchEmpty),
                  actionLabel: q.isNotEmpty
                      ? l10n.t(L10nKey.settingsClearSearch)
                      : null,
                  onAction: q.isNotEmpty ? _clearQuery : null,
                  padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
                  announce: true,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
