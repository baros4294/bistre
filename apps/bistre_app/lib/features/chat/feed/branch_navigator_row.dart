import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/layout/fuzzy_search.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/primitives/ink_text_style.dart';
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

/// Continuous topological DAG fork stem painted along the start edge of each
/// sibling row inside [BranchNavigatorLedger].
class BranchDagStemPainter extends CustomPainter {
  const BranchDagStemPainter({
    required this.isFirst,
    required this.isLast,
    required this.isActive,
    required this.isCompared,
    required this.isRtl,
    required this.trunkColor,
    required this.activeColor,
    required this.nodeBgColor,
  });

  final bool isFirst, isLast, isActive, isCompared, isRtl;
  final Color trunkColor, activeColor, nodeBgColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final w = size.width;
    final h = size.height;
    final cy = h * 0.5;
    final trunkX = isRtl ? w - 4.0 : 4.0;
    final nodeX = isRtl ? 5.0 : w - 5.0;
    final trunkPaint = Paint()
      ..color = trunkColor
      ..strokeWidth = 1.25
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    // Continuous vertical trunk connecting sibling branches.
    final trunkEndY = isLast ? (cy - 4.0).clamp(0.0, h) : h;
    if (trunkEndY > 0) {
      canvas.drawLine(Offset(trunkX, 0), Offset(trunkX, trunkEndY), trunkPaint);
    }

    // Smooth curved elbow from trunk into this sibling's DAG node.
    final elbowColor = isActive || isCompared ? activeColor : trunkColor;
    final elbowPaint = Paint()
      ..color = elbowColor
      ..strokeWidth = isActive ? 1.6 : 1.25
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final elbowTop = (cy - 8.0).clamp(0.0, cy);
    final elbowPath = Path()
      ..moveTo(trunkX, elbowTop)
      ..quadraticBezierTo(trunkX, cy, nodeX, cy);
    canvas.drawPath(elbowPath, elbowPaint);

    // Node marker: solid brass core + halo for active, hollow ring for compared,
    // crisp muted dot for inactive siblings.
    final center = Offset(nodeX, cy);
    if (isActive) {
      canvas.drawCircle(
        center,
        4.5,
        Paint()..color = activeColor.withValues(alpha: 0.22),
      );
      canvas.drawCircle(center, 2.8, Paint()..color = activeColor);
    } else if (isCompared) {
      canvas.drawCircle(center, 3.2, Paint()..color = nodeBgColor);
      canvas.drawCircle(
        center,
        3.2,
        Paint()
          ..color = activeColor
          ..strokeWidth = 1.4
          ..style = PaintingStyle.stroke,
      );
    } else {
      canvas.drawCircle(center, 2.2, Paint()..color = trunkColor);
    }
  }

  @override
  bool shouldRepaint(BranchDagStemPainter old) =>
      old.isFirst != isFirst ||
      old.isLast != isLast ||
      old.isActive != isActive ||
      old.isCompared != isCompared ||
      old.isRtl != isRtl ||
      old.trunkColor != trunkColor ||
      old.activeColor != activeColor ||
      old.nodeBgColor != nodeBgColor;
}

/// One vertical tree row inside [BranchNavigatorLedger] with a continuous DAG
/// fork stem, fuzzy match highlighting, and hover/focus-revealed compare action.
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

  Widget _buildHighlightedText(
    BuildContext context,
    BistreThemeData theme,
    String text, {
    required InkTextRole role,
    required Color color,
  }) {
    final q = searchQuery.trim();
    if (q.isEmpty) {
      return InkText(text, role: role, color: color, singleLine: true);
    }
    final ranges = findFuzzyHighlightRanges(text, q);
    if (ranges.isEmpty) {
      return InkText(text, role: role, color: color, singleLine: true);
    }
    final baseStyle = resolveInkTextStyle(
      role,
      theme,
      color: color,
      boldText: MediaQuery.boldTextOf(context),
    );
    final matchBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.accentBrass.withValues(alpha: theme.isDark ? 0.26 : 0.18);
    final matchStyle = baseStyle.copyWith(
      color: theme.inkPrimary,
      fontWeight: FontWeight.w600,
      backgroundColor: matchBg,
    );
    final spans = <TextSpan>[];
    var cursor = 0;
    for (final r in ranges) {
      if (r.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, r.start)));
      }
      spans.add(
        TextSpan(text: text.substring(r.start, r.end), style: matchStyle),
      );
      cursor = r.end;
    }
    if (cursor < text.length) spans.add(TextSpan(text: text.substring(cursor)));
    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final trunkColor = hc
        ? theme.borderControl
        : theme.inkMuted.withValues(alpha: theme.isDark ? 0.55 : 0.48);
    final railColor = hc ? theme.borderControl : theme.accentBrass;
    final phone = ViewportLayoutScope.isTouchViewportOf(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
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
                        : BistreHsv.blendOver(
                            theme.accentBrass.withValues(
                              alpha: theme.isDark ? 0.11 : 0.08,
                            ),
                            theme.bgElevated,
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
                    child: IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          BistreSpacing.only(s: 10).pad(
                            SizedBox(
                              width: 18,
                              child: CustomPaint(
                                key: ValueKey<String>(
                                  'branch_nav_stem_${summary.index}',
                                ),
                                painter: BranchDagStemPainter(
                                  isFirst: isFirst,
                                  isLast: isLast,
                                  isActive: isActive,
                                  isCompared: isCompared,
                                  isRtl: isRtl,
                                  trunkColor: trunkColor,
                                  activeColor: railColor,
                                  nodeBgColor: bg ?? theme.bgElevated,
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: BistreSpacing.steb(8, 9, 10, 9).pad(
                              Row(
                                spacing: 8,
                                children: [
                                  Expanded(
                                    child: bistreColumn(
                                      [
                                        bistreWrap(
                                          [
                                            _buildHighlightedText(
                                              context,
                                              theme,
                                              branchTitle,
                                              role: InkTextRole.sectionEyebrow,
                                              color: isActive
                                                  ? railColor
                                                  : theme.inkPrimary,
                                            ),
                                            if (meta.isNotEmpty)
                                              InkText(
                                                meta,
                                                role:
                                                    InkTextRole.sectionEyebrow,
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
                                            child: _buildHighlightedText(
                                              context,
                                              theme,
                                              preview,
                                              role: InkTextRole.bodyCompact,
                                              color: theme.inkSecondary,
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
                                      reduceMotionOverride:
                                          reduceMotionOverride,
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
                                          tooltip: l10n.t(
                                            L10nKey.chatBranchCompare,
                                          ),
                                          onPressed: onCompare,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (isActive)
                    PositionedDirectional(
                      start: 2,
                      top: 6,
                      bottom: 6,
                      width: 2.5,
                      child: DecoratedBox(
                        key: const ValueKey<String>('branch_nav_active_rail'),
                        decoration: BoxDecoration(
                          color: railColor,
                          borderRadius: BorderRadius.circular(1.5),
                        ),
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
