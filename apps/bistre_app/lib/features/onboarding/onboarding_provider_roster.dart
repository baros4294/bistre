import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../bridge/bistre_engine.dart';
import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/fuzzy_search.dart';
import '../../design/motion/scroll_edge_fade.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../settings/shared/settings_helpers.dart' show providerLabIcon;

typedef _RosterEntry = ({String id, String label, String dialect, Widget icon});

/// Hairline-separated vertical provider roster in the desktop split left register.
/// Uses GPU-composited [SlidingRubricSelectionRail] spring choreography, keyboard
/// arrow traversal, and a compact fuzzy search filter when more than 6 items exist.
class OnboardingProviderRoster extends StatefulWidget {
  const OnboardingProviderRoster({
    super.key,
    required this.starters,
    required this.selectedId,
    required this.customId,
    required this.onSelected,
    this.reduceMotionOverride = false,
  });

  final List<EngineProvider> starters;
  final String selectedId, customId;
  final ValueChanged<String> onSelected;
  final bool reduceMotionOverride;

  @override
  State<OnboardingProviderRoster> createState() =>
      _OnboardingProviderRosterState();
}

class _OnboardingProviderRosterState extends State<OnboardingProviderRoster> {
  final TextEditingController _filterCtrl = TextEditingController();
  final FocusNode _filterFocus = FocusNode();
  String _query = '';

  @override
  void dispose() {
    _filterCtrl.dispose();
    _filterFocus.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _filterCtrl.clear();
    setState(() => _query = '');
  }

  void _stepSelection(List<String> ids, int delta) {
    if (ids.isEmpty) return;
    final current = ids.indexOf(widget.selectedId);
    final next = current < 0 ? 0 : (current + delta).clamp(0, ids.length - 1);
    if (ids[next] != widget.selectedId) widget.onSelected(ids[next]);
  }

  Widget _buildRail(
    BistreThemeData theme,
    List<_RosterEntry> rows,
    List<String> ids,
  ) {
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : BistreAccentOption.readableInk(theme.accentBrass, <Color>[
            theme.bgElevated,
            theme.bgSurface,
          ], theme.inkPrimary);
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
            _stepSelection(ids, 1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
            _stepSelection(ids, -1),
      },
      child: FocusTraversalGroup(
        child: SlidingRubricSelectionRail<String>(
          selected: ids.contains(widget.selectedId) ? widget.selectedId : null,
          itemIds: ids,
          reduceMotionOverride: widget.reduceMotionOverride,
          borderRadius: BorderRadius.zero,
          fillColor: theme.bgElevated,
          borderColor: const Color(0x00000000),
          barStartInset: 0,
          barWidth: 2,
          barColor: railColor,
          fullHeightBar: true,
          barRadius: BorderRadius.zero,
          builder: (_, keyFor, gliding) => bistreColumn([
            for (var i = 0; i < rows.length; i++)
              KeyedSubtree(
                key: keyFor(rows[i].id),
                child: _RosterRow(
                  rowKey: ValueKey<String>('onboarding_roster_${rows[i].id}'),
                  label: rows[i].label,
                  icon: rows[i].icon,
                  selected: rows[i].id == widget.selectedId,
                  suppressActiveChrome:
                      gliding && rows[i].id == widget.selectedId,
                  showTopBorder: i > 0,
                  onTap: () => widget.onSelected(rows[i].id),
                ),
              ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final rows = <_RosterEntry>[
      for (final p in widget.starters)
        (
          id: p.id,
          label: p.name,
          dialect: p.dialect,
          icon: providerLabIcon(p, size: 16),
        ),
      (
        id: widget.customId,
        label: l10n.t(L10nKey.providerSetupLocalOption),
        dialect: 'local custom server ollama',
        icon: BistreUiIcon.server.glyph(15, theme.inkSecondary),
      ),
    ];

    if (rows.length <= 6) {
      final ids = <String>[for (final r in rows) r.id];
      return KeyedSubtree(
        key: const Key('onboarding_provider_roster'),
        child: _buildRail(theme, rows, ids),
      );
    }

    final visible = fuzzyFilter<_RosterEntry>(
      rows,
      _query,
      (r) => <String>[r.label, r.id, r.dialect],
    );
    final ids = <String>[for (final r in visible) r.id];
    final searchPlaceholder = l10n.t(L10nKey.settingsProvidersSearchProviders);

    return KeyedSubtree(
      key: const Key('onboarding_provider_roster'),
      child: bistreColumn([
        DecoratedBox(
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: hairline, width: 1)),
          ),
          child: BistreSpacing.steb(12, 8, 12, 8).pad(
            QuillInput(
              key: const ValueKey<String>('onboarding_roster_search_input'),
              controller: _filterCtrl,
              focusNode: _filterFocus,
              placeholder: searchPlaceholder,
              semanticsLabel: searchPlaceholder,
              maxLines: 1,
              inset: true,
              submitOnEnter: false,
              trailing: _query.trim().isEmpty
                  ? null
                  : Directionality(
                      textDirection: TextDirection.ltr,
                      child: InkText.caption(
                        '${visible.length} / ${rows.length}',
                        key: const Key('onboarding_roster_match_count'),
                        color: theme.inkMuted,
                        tabularFigures: true,
                        singleLine: true,
                      ),
                    ),
              onChanged: (v) => setState(() => _query = v),
              onSubmitted: () {},
            ),
          ),
        ),
        SizedBox(
          height: 272,
          child: visible.isEmpty
              ? FolioEmptyState.compact(
                  key: const Key('onboarding_roster_empty'),
                  icon: BistreUiIcon.search,
                  title: l10n.t(L10nKey.settingsSearchEmpty),
                  actionLabel: l10n.t(L10nKey.settingsClearSearch),
                  actionKey: const Key('onboarding_roster_clear_search'),
                  onAction: _clearSearch,
                  announce: true,
                  padding: BistreSpacing.xy(16, 16),
                )
              : ScrollEdgeFade(
                  fadeColor: theme.bgSurface,
                  child: SingleChildScrollView(
                    child: _buildRail(theme, visible, ids),
                  ),
                ),
        ),
      ]),
    );
  }
}

class _RosterRow extends StatelessWidget {
  const _RosterRow({
    required this.rowKey,
    required this.label,
    required this.icon,
    required this.selected,
    required this.suppressActiveChrome,
    required this.showTopBorder,
    required this.onTap,
  });

  final Key rowKey;
  final String label;
  final Widget icon;
  final bool selected, suppressActiveChrome, showTopBorder;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return BistreInteractive(
      key: rowKey,
      onTap: onTap,
      semanticsLabel: label,
      selected: selected,
      focusBorderRadius: 0,
      pressScale: 0.99,
      builder: (_, hovered, focused) {
        final showActive = selected && !suppressActiveChrome;
        final bg = showActive
            ? theme.bgElevated
            : hovered
            ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
            : null;
        final railTone = theme.reducedEffects
            ? theme.borderControl
            : BistreAccentOption.readableInk(theme.accentBrass, <Color>[
                bg ?? theme.bgSurface,
                theme.bgElevated,
              ], theme.inkPrimary);
        final chevronTone = BistreAccentOption.readableInk(
          theme.accentBrass,
          <Color>[bg ?? theme.bgElevated],
          theme.inkPrimary,
          minRatio: theme.reducedEffects ? 7.0 : 4.5,
        );
        return EaseDecoration(
          decoration: BoxDecoration(
            color: bg,
            border: showTopBorder
                ? Border(top: BorderSide(color: hairline, width: 1))
                : null,
          ),
          child: Stack(
            alignment: AlignmentDirectional.centerStart,
            children: [
              if (showActive || focused)
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 0,
                  width: 2,
                  child: ColoredBox(
                    key: ValueKey<String>(
                      'onboarding_roster_rail_${selected ? 'active' : 'focus'}',
                    ),
                    color: railTone,
                  ),
                ),
              BistreSpacing.steb(20, 12, 20, 12).pad(
                bistreRow(
                  [
                    SizedBox.square(
                      dimension: 18.0 * iconScaleOf(context),
                      child: Center(child: icon),
                    ),
                    InkText(
                      label,
                      role: selected
                          ? InkTextRole.labelStrong
                          : InkTextRole.bodyCompact,
                      color: selected ? theme.inkPrimary : theme.inkSecondary,
                      singleLine: true,
                    ).exp,
                    if (selected)
                      BistreUiIcon.chevronEnd.glyph(12, chevronTone),
                  ],
                  spacing: 10,
                  max: true,
                ),
              ),
            ],
          ),
        ).constrain(
          minHeight: isTouchPlatform || isPhoneWidth(context) ? 48 : 46,
        );
      },
    );
  }
}
