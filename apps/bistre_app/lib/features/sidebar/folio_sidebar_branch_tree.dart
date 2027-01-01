import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/branch_dag_stem.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/content_direction.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_decorations.dart'
    show Folio3DBevelOverlay, folioActiveCardDecoration, folioCardShadows;
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';

const int _kSidebarBranchPreviewLimit = 6;

/// DAG branch inspector tree rendered inside the right-hand Branches desk rail
/// and Studio `Branches` tab, using shared [BranchDagStemRow] topology with
/// lifted cotton-rag active branch cards over the warm linen desk.
class SidebarActiveBranchTree extends StatefulWidget {
  const SidebarActiveBranchTree({
    super.key,
    required this.controller,
    required this.onSelectBranchComplete,
    this.onDismissRail,
  });

  final FolioController controller;
  final VoidCallback onSelectBranchComplete;
  final VoidCallback? onDismissRail;

  @override
  State<SidebarActiveBranchTree> createState() =>
      _SidebarActiveBranchTreeState();
}

class _SidebarActiveBranchTreeState extends State<SidebarActiveBranchTree> {
  bool _showAll = false;

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final dag = ctrl.threadStore.dagProjection;
    if (!dag.hasMultipleBranches) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final touch =
        isTouchPlatform || ViewportLayoutScope.isTouchViewportOf(context);
    final activeColor = theme.reducedEffects
        ? theme.inkPrimary
        : theme.accentBrass;
    final trunkColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final branches = dag.branches;
    final limit = _showAll
        ? branches.length
        : branches.length.clamp(0, _kSidebarBranchPreviewLimit);
    final visible = branches.take(limit).toList(growable: false);
    final hiddenCount = branches.length - visible.length;
    final branchesTitle = l10n.t(L10nKey.chatBranchesTitle);
    final countText = '${dag.activeBranchIndex + 1} / ${dag.totalBranches}';
    final latestFork = dag.latestActiveForkParentKey;

    return BistreSpacing.steb(8, 12, 12, 12).pad(
      bistreColumn([
        BistreSpacing.steb(8, 2, 4, 8).pad(
          bistreRow(
            [
              bistreRow([
                InkText(
                  branchesTitle,
                  role: InkTextRole.sectionEyebrow,
                  color: theme.inkSecondary,
                  isHeader: true,
                  singleLine: true,
                ).flexible,
                InkText.caption(
                  countText,
                  color: theme.inkMuted,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                  singleLine: true,
                ),
              ], spacing: 6).exp,
              if (latestFork != null)
                BistreIconButton(
                  key: const ValueKey<String>('sidebar_branch_compare_btn'),
                  icon: BistreUiIcon.sliders,
                  size: 13,
                  dimension: 26,
                  active: ctrl.branchCompareController.isComparingBranch(
                    latestFork,
                  ),
                  semanticsLabel: l10n.t(L10nKey.chatBranchCompare),
                  onPressed: () {
                    ctrl.branchCompareController.toggleBranchCompare(
                      latestFork,
                    );
                    widget.onSelectBranchComplete();
                  },
                ),
              if (widget.onDismissRail != null)
                bistreCloseButton(
                  l10n.t(L10nKey.shellClose),
                  widget.onDismissRail,
                  size: 12,
                  dimension: 26,
                ),
            ],
            spacing: 2,
            max: true,
          ),
        ),
        SlidingRubricSelectionRail<String>(
          selected: visible.where((b) => b.isActive).firstOrNull?.nodeId,
          itemIds: [for (final b in visible) b.nodeId],
          reduceMotionOverride: ctrl.reduceMotionOverride,
          fillColor: theme.bgElevated,
          boxShadow: folioCardShadows(theme),
          builder: (_, keyFor, gliding) => bistreColumn([
            for (var i = 0; i < visible.length; i++)
              _SidebarBranchRow(
                branch: visible[i],
                cardKey: keyFor(visible[i].nodeId),
                suppressActiveChrome: gliding && visible[i].isActive,
                isFirst: i == 0,
                isLast: i == visible.length - 1 && hiddenCount == 0,
                trunkColor: trunkColor,
                activeColor: activeColor,
                touch: touch,
                onTap: () {
                  ctrl.threadBranchController.focusBranchNode(
                    visible[i].nodeId,
                  );
                  widget.onSelectBranchComplete();
                },
              ),
          ], spacing: 4),
        ),
        if (hiddenCount > 0)
          BistreSpacing.only(s: 28, t: 4).pad(
            BistreInteractive(
              key: const ValueKey<String>('sidebar_branch_show_all'),
              semanticsLabel: '+$hiddenCount',
              focusBorderRadius: BistreRadius.r6,
              onTap: () => setState(() => _showAll = true),
              builder: (_, hovered, _) => EaseDecoration(
                decoration: bistreBox(
                  color: hovered ? theme.hoverTint : null,
                  radius: BistreRadius.chip,
                ),
                child: BistreSpacing.xy(8, touch ? 8 : 4).pad(
                  InkText.caption(
                    '+$hiddenCount',
                    color: activeColor,
                    tabularFigures: true,
                    textDirection: TextDirection.ltr,
                    singleLine: true,
                  ),
                ),
              ),
            ),
          ),
      ]),
    );
  }
}

class _SidebarBranchRow extends StatelessWidget {
  const _SidebarBranchRow({
    required this.branch,
    required this.cardKey,
    required this.suppressActiveChrome,
    required this.isFirst,
    required this.isLast,
    required this.trunkColor,
    required this.activeColor,
    required this.touch,
    required this.onTap,
  });

  final ThreadDagBranch branch;
  final Key cardKey;
  final bool suppressActiveChrome, isFirst, isLast, touch;
  final Color trunkColor, activeColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final fallback = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': branch.branchNumber,
    });
    final label = branch.label.isNotEmpty ? branch.label : fallback;
    final turnsText = '${branch.turnCount}';
    final semantics = l10n.t(L10nKey.chatBranchRowSemantics, {
      'label': bidiIsolateAuto(label),
      'count': branch.turnCount,
    });
    final active = branch.isActive;
    final showCard = active && !suppressActiveChrome;
    return BranchDagStemRow(
      isFirst: isFirst,
      isLast: isLast,
      isActive: active,
      isCompared: branch.isCompared,
      trunkColor: trunkColor,
      activeColor: activeColor,
      nodeBgColor: theme.bgSurface,
      startInset: 4.0 + (branch.depth.clamp(0, 3) * 8.0),
      stemWidth: 16.0,
      contentGap: 6.0,
      child: KeyedSubtree(
        key: cardKey,
        child: BistreInteractive(
          key: ValueKey<String>('sidebar_branch_row_${branch.nodeId}'),
          semanticsLabel: semantics,
          selected: active,
          onTap: onTap,
          builder: (_, hovered, _) {
            final rowBody = ConstrainedBox(
              constraints: BoxConstraints(minHeight: touch ? 44.0 : 36.0),
              child: BistreSpacing.xy(active ? 10 : 8, active ? 7 : 5).pad(
                bistreRow([
                  OwnDirection(
                    text: label,
                    child: InkText.caption(
                      label,
                      color: active ? theme.inkPrimary : theme.inkSecondary,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      singleLine: true,
                    ),
                  ).exp,
                  const SizedBox(width: 6),
                  InkText.caption(
                    turnsText,
                    color: active ? activeColor : theme.inkMuted,
                    tabularFigures: true,
                    textDirection: TextDirection.ltr,
                    singleLine: true,
                  ),
                ], max: true),
              ),
            );
            return EaseDecoration(
              decoration: showCard
                  ? folioActiveCardDecoration(theme)
                  : BoxDecoration(
                      color: hovered && !active ? theme.hoverTint : null,
                      borderRadius: BistreRadius.chip,
                    ),
              child: showCard && !theme.reducedEffects
                  ? ClipRRect(
                      borderRadius: BistreRadius.card,
                      child: Folio3DBevelOverlay(child: rowBody),
                    )
                  : rowBody,
            );
          },
        ),
      ),
    );
  }
}
