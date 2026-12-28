import 'package:flutter/widgets.dart';

import '../../../design/controls/press_feedback.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/bistre_live_status.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../shared/settings_search.dart';

/// One section row in the compact mobile settings drill-down list.
///
/// Enforces `>= 48 dp` tap targets via [AdaptiveTapTarget], a flush `2 px`
/// directional start-edge active/focus rail (`accentBrass` / `borderControl`
/// in High Contrast), and vertical `1 px` [FolioDivider]-separated search
/// match rows (zero horizontal chip wraps).
class MobileSettingsCard extends StatelessWidget {
  const MobileSettingsCard({
    super.key,
    required this.icon,
    required this.label,
    required this.summary,
    required this.matches,
    required this.onTap,
    required this.onMatchTap,
    this.focusNode,
    this.selected = false,
    this.expanded = false,
    this.onToggleExpanded,
  });

  final BistreUiIcon icon;
  final String label, summary;
  final List<SettingsSearchMatch> matches;
  final VoidCallback onTap;
  final ValueChanged<SettingsSearchMatch> onMatchTap;
  final FocusNode? focusNode;
  final bool selected;
  final bool expanded;
  final VoidCallback? onToggleExpanded;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final railColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass;
    final hasOverflow = matches.length > kSettingsSearchCollapsedLimit;
    final visibleMatches = expanded || !hasOverflow
        ? matches
        : matches.take(kSettingsSearchCollapsedLimit).toList(growable: false);

    return bistreColumn([
      Semantics(
        hint: summary,
        child: AdaptiveTapTarget(
          child: PressFeedback(
            pressScale: kRowPressScale,
            hoverScale: 1,
            child: PressableArea(
              label: label,
              selected: selected,
              focusNode: focusNode,
              onPressed: onTap,
              child: Stack(
                children: [
                  BistreSpacing.steb(10, 12, 6, 12).pad(
                    bistreRow([
                      SizedBox.square(
                        dimension: 34,
                        child: bistrePanel(
                          theme.reducedEffects
                              ? theme.bgSurface
                              : Color.alphaBlend(
                                  theme.accentBrass.withValues(
                                    alpha: theme.isDark ? 0.14 : 0.08,
                                  ),
                                  theme.bgSurface,
                                ),
                          radius: BistreRadius.control,
                          border: theme.reducedEffects
                              ? theme.borderControl
                              : null,
                          child: icon.glyph(17, railColor).centered,
                        ),
                      ),
                      const SizedBox(width: BistreSpacing.s12),
                      bistreColumn(
                        [
                          InkText.label(label),
                          if (summary.isNotEmpty)
                            InkText.caption(
                              summary,
                              color: theme.inkSecondary,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                        ],
                        spacing: 2,
                        start: true,
                      ).exp,
                      const SizedBox(width: 10),
                      BistreUiIcon.chevronEnd.glyph(16, theme.inkMuted),
                    ], max: true),
                  ),
                  if (selected)
                    PositionedDirectional(
                      start: 0,
                      top: 8,
                      bottom: 8,
                      width: 2,
                      child: ColoredBox(color: railColor),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
      if (visibleMatches.isNotEmpty)
        BistreLiveStatus(
          excludeSemantics: false,
          announcement: matches.map((m) => m.label).join(', '),
          debounce: BistreLiveStatus.defaultDebounce,
          child: BistreSpacing.steb(52, 0, 6, 8).pad(
            bistreColumn([
              for (var i = 0; i < visibleMatches.length; i++) ...[
                const FolioDivider(),
                _mobileMatchRow(
                  theme,
                  visibleMatches[i].label,
                  () => onMatchTap(visibleMatches[i]),
                ),
              ],
              if (hasOverflow && onToggleExpanded != null) ...[
                const FolioDivider(),
                _mobileMatchRow(
                  theme,
                  settingsSearchOverflowLabel(
                    l10n,
                    matches.length,
                    expanded: expanded,
                  ),
                  onToggleExpanded!,
                  muted: true,
                  expanded: expanded,
                ),
              ],
            ]),
          ),
        ),
    ]);
  }
}

Widget _mobileMatchRow(
  BistreThemeData theme,
  String label,
  VoidCallback onPressed, {
  bool muted = false,
  bool? expanded,
}) => AdaptiveTapTarget(
  child: PressFeedback(
    pressScale: kRowPressScale,
    hoverScale: 1,
    child: PressableArea(
      label: label,
      expanded: expanded,
      onPressed: onPressed,
      child: BistreSpacing.xy(4, 10).pad(
        bistreRow(
          [
            InkText.caption(
              label,
              color: muted ? theme.inkSecondary : theme.accentBrass,
              singleLine: true,
            ).exp,
            if (!muted) BistreUiIcon.chevronEnd.glyph(13, theme.inkMuted),
          ],
          spacing: 6,
          max: true,
        ),
      ),
    ),
  ),
);
