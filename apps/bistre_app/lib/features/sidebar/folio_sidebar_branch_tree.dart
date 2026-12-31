import 'package:flutter/widgets.dart';

import '../../design/controls/bistre_interactive.dart';
import '../../design/controls/branch_dag_stem.dart';
import '../../design/controls/press_feedback.dart';
import '../../design/layout/content_direction.dart';
import '../../design/motion/disclosure_reveal.dart';
import '../../design/motion/sliding_rubric_rail.dart';
import '../../design/primitives/bistre_icons.dart';
import '../../design/primitives/ink_primitives.dart';
import '../../design/theme/bistre_theme.dart';
import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../shell/controller/folio_controller.dart';

const int _kSidebarBranchPreviewLimit = 6;

/// Collapsible DAG branch tree shown directly beneath the active multi-branch
/// thread row in [FolioSidebar], using shared [BranchDagStemRow] topology.
class SidebarActiveBranchTree extends StatefulWidget {
  const SidebarActiveBranchTree({
    super.key,
    required this.controller,
    required this.onSelectBranchComplete,
  });

  final FolioController controller;
  final VoidCallback onSelectBranchComplete;

  @override
  State<SidebarActiveBranchTree> createState() =>
      _SidebarActiveBranchTreeState();
}

class _SidebarActiveBranchTreeState extends State<SidebarActiveBranchTree> {
  bool _expanded = true;
  bool _showAll = false;

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final dag = ctrl.dagProjection;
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
    final summaryLabel = '$branchesTitle ($countText)';
    final latestFork = dag.latestActiveForkParentKey;

    return BistreSpacing.steb(6, 0, 2, 4).pad(
      bistreColumn([
        bistreRow([
          BistreInteractive(
            key: const ValueKey<String>('sidebar_active_branch_tree_toggle'),
            semanticsLabel: summaryLabel,
            expanded: _expanded,
            focusBorderRadius: BistreRadius.r6,
            onTap: () => setState(() => _expanded = !_expanded),
            builder: (_, hovered, _) => EaseDecoration(
              decoration: bistreBox(
                color: hovered ? theme.hoverTint : null,
                radius: BistreRadius.chip,
              ),
              child: BistreSpacing.xy(6, touch ? 8 : 4).pad(
                bistreRow([
                  BistreUiIcon.branchTree.glyph(12, activeColor),
                  const SizedBox(width: 5),
                  InkText.caption(
                    branchesTitle,
                    color: theme.inkSecondary,
                    fontWeight: FontWeight.w500,
                    singleLine: true,
                  ).exp,
                  const SizedBox(width: 4),
                  InkText.caption(
                    countText,
                    color: theme.inkMuted,
                    tabularFigures: true,
                    textDirection: TextDirection.ltr,
                    singleLine: true,
                  ),
                  VSyncDisclosureChevron(
                    open: _expanded,
                    size: 16,
                    color: theme.inkMuted,
                    reduceMotionOverride: ctrl.reduceMotionOverride,
                  ),
                ], max: true),
              ),
            ),
          ).exp,
          if (latestFork != null)
            BistreIconButton(
              key: const ValueKey<String>('sidebar_branch_compare_btn'),
              icon: BistreUiIcon.sliders,
              size: 12,
              dimension: 24,
              active: ctrl.isComparingBranch(latestFork),
              semanticsLabel: l10n.t(L10nKey.chatBranchCompare),
              onPressed: () {
                ctrl.toggleBranchCompare(latestFork);
                widget.onSelectBranchComplete();
              },
            ),
        ], max: true),
        DisclosureReveal(
          open: _expanded,
          initialOpen: true,
          reduceMotionOverride: ctrl.reduceMotionOverride,
          childBuilder: (_) => bistreColumn([
            for (var i = 0; i < visible.length; i++)
              _SidebarBranchRow(
                branch: visible[i],
                isFirst: i == 0,
                isLast: i == visible.length - 1 && hiddenCount == 0,
                trunkColor: trunkColor,
                activeColor: activeColor,
                touch: touch,
                onTap: () {
                  ctrl.focusBranchNode(visible[i].nodeId);
                  widget.onSelectBranchComplete();
                },
              ),
            if (hiddenCount > 0)
              BistreSpacing.only(s: 28, t: 2).pad(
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
        ),
      ]),
    );
  }
}

class _SidebarBranchRow extends StatelessWidget {
  const _SidebarBranchRow({
    required this.branch,
    required this.isFirst,
    required this.isLast,
    required this.trunkColor,
    required this.activeColor,
    required this.touch,
    required this.onTap,
  });

  final ThreadDagBranch branch;
  final bool isFirst, isLast, touch;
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
    return BranchDagStemRow(
      isFirst: isFirst,
      isLast: isLast,
      isActive: branch.isActive,
      isCompared: branch.isCompared,
      trunkColor: trunkColor,
      activeColor: activeColor,
      nodeBgColor: theme.bgSurface,
      startInset: 6.0 + (branch.depth.clamp(0, 3) * 8.0),
      stemWidth: 16.0,
      contentGap: 4.0,
      child: BistreInteractive(
        key: ValueKey<String>('sidebar_branch_row_${branch.nodeId}'),
        semanticsLabel: semantics,
        selected: branch.isActive,
        focusBorderRadius: BistreRadius.r6,
        onTap: onTap,
        builder: (_, hovered, _) => EaseDecoration(
          decoration: bistreBox(
            color: branch.isActive
                ? theme.activeSelectionFill(theme.bgSurface)
                : (hovered ? theme.hoverTint : null),
            radius: BistreRadius.chip,
            borderColor: branch.isActive && theme.reducedEffects
                ? theme.borderControl
                : null,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: touch ? 44.0 : 28.0),
            child: BistreSpacing.xy(8, 4).pad(
              bistreRow([
                OwnDirection(
                  text: label,
                  child: InkText.caption(
                    label,
                    color: branch.isActive
                        ? theme.inkPrimary
                        : theme.inkSecondary,
                    fontWeight: branch.isActive
                        ? FontWeight.w600
                        : FontWeight.w400,
                    singleLine: true,
                  ),
                ).exp,
                const SizedBox(width: 6),
                InkText.caption(
                  turnsText,
                  color: branch.isActive ? activeColor : theme.inkMuted,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                  singleLine: true,
                ),
              ], max: true),
            ),
          ),
        ),
      ),
    );
  }
}
