import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'branch_compare_pane.dart' show formatBranchMeta;
import 'content_direction.dart';

/// Builds a locale-aware [FuzzySearchIndex] over branch sibling summaries.
FuzzySearchIndex<BranchSiblingSummary> buildBranchSearchIndex(
  List<BranchSiblingSummary> siblings,
  BistreLocalizationController? l10n,
) => FuzzySearchIndex<BranchSiblingSummary>(
  siblings,
  fieldsOf: (s) => [
    l10n == null
        ? 'Branch ${s.index + 1}'
        : l10n.t(L10nKey.chatBranchCompareSibling, {'index': s.index + 1}),
    s.modelId,
    s.preview,
    if (s.createdAtMs > 0 && l10n != null)
      l10n.formatClockTime(DateTime.fromMillisecondsSinceEpoch(s.createdAtMs)),
  ],
);

/// One vertical tree row inside [BranchNavigatorLedger] with an inline branch
/// stem indicator and hover/focus-revealed compare action.
class BranchNavigatorTreeRow extends StatelessWidget {
  const BranchNavigatorTreeRow({
    super.key,
    required this.summary,
    required this.isActive,
    required this.isSelected,
    required this.isFirst,
    required this.reduceMotionOverride,
    required this.onSelect,
    required this.onHover,
    this.onCompare,
  });

  final BranchSiblingSummary summary;
  final bool isActive, isSelected, isFirst, reduceMotionOverride;
  final VoidCallback onSelect;
  final ValueChanged<bool> onHover;
  final VoidCallback? onCompare;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final phone = ViewportLayoutScope.isTouchViewportOf(context);
    final branchTitle = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final meta = formatBranchMeta(l10n, summary);
    final preview = summary.preview.replaceAll('\n', ' ').trim();

    return BistreActionRow(
      builder: (_, rowHovered, focusWithin) {
        final showActions = phone || rowHovered || focusWithin || isSelected;
        return AdaptiveTapTarget(
          child: BistreInteractive(
            semanticsLabel: '$branchTitle $meta $preview',
            selected: isActive,
            onHoverChanged: onHover,
            onTap: onSelect,
            builder: (_, hovered, focused) {
              final bg = isActive
                  ? (hc
                        ? theme.bgSurface
                        : theme.recessedSurfaceOn(
                            theme.bgElevated,
                            lightDepth: 0.04,
                            darkDepth: 0.30,
                          ))
                  : (hovered || focused || isSelected ? theme.hoverTint : null);
              return Stack(
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: bg,
                      border: Border(
                        top: isFirst
                            ? BorderSide.none
                            : BorderSide(color: ruleColor),
                      ),
                    ),
                    child: BistreSpacing.xy(12, 9).pad(
                      Row(
                        spacing: 8,
                        children: [
                          SizedBox(
                            width: 10,
                            height: 28,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                Positioned(
                                  top: 0,
                                  bottom: 0,
                                  width: 1,
                                  child: ColoredBox(color: ruleColor),
                                ),
                                bistreDot(
                                  isActive ? railColor : ruleColor,
                                  isActive ? 6 : 4,
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: bistreColumn(
                              [
                                bistreWrap(
                                  [
                                    InkText(
                                      branchTitle,
                                      role: InkTextRole.sectionEyebrow,
                                      color: isActive
                                          ? railColor
                                          : theme.inkPrimary,
                                      tabularFigures: true,
                                      singleLine: true,
                                    ),
                                    if (meta.isNotEmpty)
                                      InkText(
                                        meta,
                                        role: InkTextRole.sectionEyebrow,
                                        color: theme.inkMuted,
                                        tabularFigures: true,
                                        singleLine: true,
                                      ),
                                  ],
                                  spacing: 6,
                                  runSpacing: 2,
                                  center: true,
                                ),
                                if (preview.isNotEmpty)
                                  OwnDirection(
                                    text: preview,
                                    child: InkText.compact(
                                      preview,
                                      color: theme.inkSecondary,
                                      singleLine: true,
                                    ),
                                  ),
                              ],
                              spacing: 2,
                              start: true,
                            ),
                          ),
                          if (onCompare != null)
                            RestAccessibleActions(
                              visible: showActions,
                              reduceMotionOverride: reduceMotionOverride,
                              child: BistreIconButton(
                                key: ValueKey<String>(
                                  'branch_nav_compare_${summary.index}',
                                ),
                                icon: BistreUiIcon.branchTree,
                                size: 12,
                                dimension: 26,
                                color: theme.inkMuted,
                                semanticsLabel: l10n.t(
                                  L10nKey.chatBranchCompare,
                                ),
                                tooltip: l10n.t(L10nKey.chatBranchCompare),
                                onPressed: onCompare,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (isActive)
                    PositionedDirectional(
                      start: 0,
                      top: 0,
                      bottom: 0,
                      width: 2,
                      child: ColoredBox(
                        key: const ValueKey<String>('branch_nav_active_rail'),
                        color: railColor,
                      ),
                    ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}
