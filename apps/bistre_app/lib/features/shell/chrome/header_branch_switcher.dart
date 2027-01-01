import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/branch_dag_stem.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/layout/bistre_searchable_ledger.dart';
import '../../../design/layout/content_direction.dart';
import '../../../design/overlays/bistre_modal_dialog.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart' show folioRecessedFill;
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../controller/folio_controller.dart';

/// Quiet hairline-separated DAG branch trigger inside the desktop titlebar.
/// Opens a searchable vertical DAG ledger with [BranchDagStemRow] lineage and
/// 1-click Compare Latest Fork.
class HeaderBranchSwitcher extends StatefulWidget {
  const HeaderBranchSwitcher({
    super.key,
    required this.controller,
    this.embedded = false,
  });

  final FolioController controller;
  final bool embedded;

  @override
  State<HeaderBranchSwitcher> createState() => _HeaderBranchSwitcherState();
}

class _HeaderBranchSwitcherState extends State<HeaderBranchSwitcher> {
  final FolioOverlayController _menu = FolioOverlayController();
  final LayerLink _link = LayerLink();
  final GlobalKey _anchorKey = GlobalKey(debugLabel: 'header_branch_anchor');

  @override
  void dispose() {
    _menu.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final dag = ctrl.threadStore.dagProjection;
    if (!dag.hasMultipleBranches) return const SizedBox.shrink();
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final activeColor = theme.reducedEffects
        ? theme.inkPrimary
        : theme.accentBrass;
    final countText = '${dag.activeBranchIndex + 1} / ${dag.totalBranches}';
    final label = l10n.t(L10nKey.shellHeaderBranchSwitcher);

    final pillFill = folioRecessedFill(theme);
    final pillBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return anchoredPopoverTrigger(
      targetKey: _anchorKey,
      controller: _menu,
      link: _link,
      overlayBuilder: (_) => BistreAnchoredPopover(
        anchorContext: _anchorKey.currentContext ?? context,
        link: _link,
        onDismiss: _menu.hide,
        preferredWidth: 320,
        preferredMaxHeight: 380,
        preferBelow: true,
        reduceMotionOverride: ctrl.reduceMotionOverride,
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s8),
        child: _BranchSwitcherBody(controller: ctrl, onClose: _menu.hide),
      ),
      builder: (_, isOpen) => AdaptiveTapTarget(
        compact: true,
        child: BistreInteractive(
          key: const ValueKey<String>('shell.header_branch_switcher'),
          semanticsLabel: label,
          expanded: isOpen,
          focusBorderRadius: BistreRadius.r6,
          onTap: _menu.toggle,
          builder: (_, hovered, _) => EaseDecoration(
            decoration: widget.embedded
                ? bistreBox(
                    color: isOpen
                        ? theme.activeSelectionFill(pillFill)
                        : (hovered ? theme.hoverTint : null),
                    radius: BistreRadius.tiny,
                  )
                : bistreBox(
                    color: isOpen
                        ? theme.activeSelectionFill(theme.bgCanvas)
                        : (hovered
                              ? BistreHsv.blendOver(theme.hoverTint, pillFill)
                              : pillFill),
                    radius: BistreRadius.chip,
                    borderColor: pillBorder,
                  ),
            child: BistreSpacing.xy(widget.embedded ? 8 : 9, 4).pad(
              bistreRow([
                BistreUiIcon.branchTree.glyph(12, activeColor),
                const SizedBox(width: 5),
                InkText.caption(
                  countText,
                  color: theme.inkPrimary,
                  fontWeight: FontWeight.w500,
                  tabularFigures: true,
                  textDirection: TextDirection.ltr,
                  singleLine: true,
                ),
                const SizedBox(width: 3),
                BistreUiIcon.chevronDown.glyph(10, theme.inkMuted),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the searchable vertical DAG branch switcher as a bottom sheet on mobile.
Future<void> showMobileBranchSwitcherSheet(
  BuildContext context,
  FolioController ctrl,
) {
  final l10n = BistreLocalizations.of(context);
  final title = l10n.t(L10nKey.chatBranchesTitle);
  return pushBistreModal(
    context,
    (onClose) => BistreBottomSheet(
      key: const ValueKey<String>('mobile_branch_switcher_sheet'),
      debugLabel: 'mobile_branch_switcher',
      onDismiss: onClose,
      reduceMotionOverride: ctrl.reduceMotionOverride,
      recessedHeader: true,
      showDivider: true,
      padding: const EdgeInsetsDirectional.all(BistreSpacing.s12),
      header: BistrePanelHeader(
        title: title,
        role: InkTextRole.titleMedium,
        leading: BistreUiIcon.branchTree.glyph(
          16,
          BistreTheme.of(context).accentBrass,
        ),
        singleLine: true,
        trailing: bistreCloseButton(
          l10n.t(L10nKey.shellDismiss),
          onClose,
          size: 13,
          dimension: 34,
        ),
        trailingGap: BistreSpacing.s8,
      ),
      child: _BranchSwitcherBody(
        controller: ctrl,
        onClose: onClose,
        maxHeight: 360,
      ),
    ),
    reduceMotionOverride: ctrl.reduceMotionOverride,
  );
}

class _BranchSwitcherBody extends StatelessWidget {
  const _BranchSwitcherBody({
    required this.controller,
    required this.onClose,
    this.maxHeight = 260,
  });

  final FolioController controller;
  final VoidCallback onClose;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final dag = controller.threadStore.dagProjection;
    final branches = dag.branches;
    final latestFork = dag.latestActiveForkParentKey;
    final activeColor = theme.reducedEffects
        ? theme.inkPrimary
        : theme.accentBrass;
    final trunkColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return bistreColumn([
      BistreSearchableLedger<ThreadDagBranch>(
        items: branches,
        frameless: true,
        autofocus: true,
        compact: true,
        showDividers: false,
        showSearch: branches.length > 4,
        maxHeight: maxHeight,
        searchPlaceholder: l10n.t(L10nKey.chatBranchCompareSearchPlaceholder),
        fadeColor: theme.bgElevated,
        onDismiss: onClose,
        labelOf: (b) => b.label.isNotEmpty
            ? b.label
            : l10n.t(L10nKey.chatBranchCompareSibling, {
                'index': b.branchNumber,
              }),
        searchFieldsOf: (b) => <String>[
          b.label,
          '${b.branchNumber}',
          l10n.t(L10nKey.chatBranchCompareSibling, {'index': b.branchNumber}),
        ],
        isSelected: (b) => b.isActive,
        onSelected: (b) {
          onClose();
          controller.threadBranchController.focusBranchNode(b.nodeId);
        },
        itemBuilder:
            (ctx, branch, selected, highlighted, query, onSelect, onHover) {
              final idx = branches.indexOf(branch);
              final label = branch.label.isNotEmpty
                  ? branch.label
                  : l10n.t(L10nKey.chatBranchCompareSibling, {
                      'index': branch.branchNumber,
                    });
              final turns = l10n.t(L10nKey.chatBranchCompareTurns, {
                'count': branch.turnCount,
              });
              return BranchDagStemRow(
                isFirst: idx <= 0,
                isLast: idx == branches.length - 1,
                isActive: branch.isActive,
                isCompared: branch.isCompared,
                trunkColor: trunkColor,
                activeColor: activeColor,
                nodeBgColor: theme.bgElevated,
                startInset: 4.0 + (branch.depth.clamp(0, 3) * 8.0),
                stemWidth: 16.0,
                contentGap: 6.0,
                child: BistreInteractive(
                  key: ValueKey<String>('header_branch_item_${branch.nodeId}'),
                  selected: selected,
                  semanticsLabel: '$label, $turns',
                  focusBorderRadius: BistreRadius.r6,
                  onHoverChanged: onHover,
                  onTap: onSelect,
                  builder: (_, hovered, _) => EaseDecoration(
                    decoration: bistreBox(
                      color: selected
                          ? theme.activeSelectionFill(theme.bgElevated)
                          : (hovered || highlighted ? theme.hoverTint : null),
                      radius: BistreRadius.chip,
                      borderColor: selected && theme.reducedEffects
                          ? theme.borderControl
                          : null,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minHeight: minTapTargetFor(ctx),
                      ),
                      child: BistreSpacing.xy(8, 6).pad(
                        bistreRow([
                          OwnDirection(
                            text: label,
                            child: buildFuzzyHighlightedLabel(
                              context: ctx,
                              theme: theme,
                              text: label,
                              query: query,
                              isSelected: selected,
                              color: selected ? activeColor : theme.inkPrimary,
                            ),
                          ).exp,
                          const SizedBox(width: 8),
                          InkText.caption(
                            '${branch.turnCount}',
                            color: selected ? activeColor : theme.inkMuted,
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
            },
      ),
      if (latestFork != null) ...[
        const FolioDivider(),
        BistreSpacing.only(t: 6).pad(
          EngravedButton(
            key: const ValueKey<String>('header_branch_compare_btn'),
            icon: BistreUiIcon.sliders,
            label: l10n.t(L10nKey.chatBranchCompare),
            compact: true,
            borderless: true,
            onPressed: () {
              onClose();
              controller.branchCompareController.toggleBranchCompare(
                latestFork,
              );
            },
          ),
        ),
      ],
    ]);
  }
}
