import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/branch_dag_stem.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/layout/plain_preview.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'branch_junction_bar.dart' show buildBranchMetaTokens;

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
    plainPreview(s.preview),
    if (s.createdAtMs > 0 && l10n != null)
      l10n.formatClockTime(DateTime.fromMillisecondsSinceEpoch(s.createdAtMs)),
  ],
);

/// One vertical tree row inside [BranchNavigatorLedger] with a zero-`IntrinsicHeight`
/// continuous DAG fork stem, markdown-stripped preview, fuzzy highlight spans,
/// and hover/focus-revealed compare action.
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
    this.isLast = false,
    this.isCompared = false,
    this.searchQuery = '',
    this.onCompare,
  });

  final BranchSiblingSummary summary;
  final bool isActive, isSelected, isFirst, isLast, isCompared;
  final bool reduceMotionOverride;
  final String searchQuery;
  final VoidCallback onSelect;
  final ValueChanged<bool> onHover;
  final VoidCallback? onCompare;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final trunkColor = hc
        ? theme.borderControl
        : theme.inkMuted.withValues(alpha: theme.isDark ? 0.55 : 0.48);
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final phone = ViewportLayoutScope.isTouchViewportOf(context);
    final branchTitle = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final preview = plainPreview(summary.preview).replaceAll('\n', ' ').trim();

    return BistreActionRow(
      builder: (ctx, rowHovered, focusWithin) {
        final showActions = phone || rowHovered || focusWithin || isSelected;
        return AdaptiveTapTarget(
          child: BistreInteractive(
            semanticsLabel: '$branchTitle $preview',
            selected: isActive,
            onHoverChanged: onHover,
            onTap: onSelect,
            builder: (_, hovered, focused) {
              final bg = isActive
                  ? (hc
                        ? theme.bgSurface
                        : BistreHsv.blendOver(
                            theme.accentBrass.withValues(
                              alpha: theme.isDark ? 0.11 : 0.08,
                            ),
                            theme.bgElevated,
                          ))
                  : (hovered || focused || isSelected ? theme.hoverTint : null);
              return DecoratedBox(
                decoration: BoxDecoration(
                  color: bg,
                  border: Border(
                    top: isFirst
                        ? BorderSide.none
                        : BorderSide(color: ruleColor),
                  ),
                ),
                child: BranchDagStemRow(
                  key: ValueKey<String>('branch_nav_stem_${summary.index}'),
                  isFirst: isFirst,
                  isLast: isLast,
                  isActive: isActive,
                  isCompared: isCompared,
                  trunkColor: trunkColor,
                  activeColor: railColor,
                  nodeBgColor: bg ?? theme.bgElevated,
                  child: BistreSpacing.steb(0, 9, 10, 9).pad(
                    Row(
                      spacing: 8,
                      children: [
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
                                    singleLine: true,
                                  ),
                                  buildBranchMetaTokens(theme, l10n, summary),
                                ],
                                spacing: 6,
                                runSpacing: 2,
                                center: true,
                              ),
                              if (preview.isNotEmpty)
                                OwnDirection(
                                  text: preview,
                                  child: buildFuzzyHighlightedLabel(
                                    context: ctx,
                                    theme: theme,
                                    text: preview,
                                    query: searchQuery,
                                    isSelected: false,
                                    color: theme.inkSecondary,
                                    surfaceBg: bg ?? theme.bgElevated,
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
                            child: AdaptiveTapTarget(
                              compact: true,
                              child: BistreIconButton(
                                key: ValueKey<String>(
                                  'branch_nav_compare_${summary.index}',
                                ),
                                icon: BistreUiIcon.branchTree,
                                size: 12,
                                dimension: 26,
                                active: isCompared,
                                color: isCompared
                                    ? railColor
                                    : theme.inkSecondary,
                                semanticsLabel: l10n.t(
                                  L10nKey.chatBranchCompare,
                                ),
                                tooltip: l10n.t(L10nKey.chatBranchCompare),
                                onPressed: onCompare,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}
