import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'branch_compare_pane.dart';
import 'content_direction.dart';

export 'branch_compare_pane.dart'
    show
        BranchPaneBody,
        BranchPaneHeader,
        BranchPanePlate,
        formatBranchMeta,
        readableDiffColors;

/// Full-width ordered line-diff view with semantic `+`/`-` gutters, eyebrow
/// strip, quiet hover/focus Copy/Restore actions, and unclipped code blocks.
class BranchDiffHighlightView extends StatelessWidget {
  const BranchDiffHighlightView({
    super.key,
    required this.rows,
    required this.fallbackContent,
    this.compareSummary,
    this.compareIsActive = false,
    this.reduceMotionOverride = false,
    this.onCopyCompare,
    this.onRestoreCompare,
  });

  final List<BranchDiffRow> rows;
  final String fallbackContent;
  final BranchSiblingSummary? compareSummary;
  final bool compareIsActive, reduceMotionOverride;
  final VoidCallback? onCopyCompare, onRestoreCompare;

  Widget? _buildMetaBar(
    BuildContext context,
    BistreThemeData theme, {
    required bool showActions,
  }) {
    final summary = compareSummary;
    if (summary == null && onCopyCompare == null && onRestoreCompare == null) {
      return null;
    }
    final l10n = BistreLocalizations.of(context);
    final hc = theme.reducedEffects;
    final barBg = hc
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgElevated,
            lightDepth: 0.025,
            darkDepth: 0.22,
          );
    final activeInk = hc ? theme.borderControl : theme.accentBrass;
    final title = summary == null
        ? ''
        : l10n.t(L10nKey.chatBranchCompareSibling, {
            'index': summary.index + 1,
          });
    final meta = summary == null ? '' : formatBranchMeta(l10n, summary);
    final hasActions =
        onCopyCompare != null || (!compareIsActive && onRestoreCompare != null);

    return DecoratedBox(
      key: const ValueKey<String>('branch_diff_meta_bar'),
      decoration: BoxDecoration(
        color: barBg,
        border: Border(
          bottom: BorderSide(
            color: hc ? theme.borderControl : theme.borderHairline,
          ),
        ),
      ),
      child: BistreSpacing.xy(10, 5).pad(
        Row(
          children: [
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (title.isNotEmpty)
                    InkText(
                      title,
                      role: InkTextRole.sectionEyebrow,
                      color: compareIsActive ? activeInk : theme.inkPrimary,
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
              ),
            ),
            if (hasActions)
              RestAccessibleActions(
                visible: showActions,
                reduceMotionOverride: reduceMotionOverride,
                child: BistreSpacing.only(s: 6).pad(
                  bistreRow([
                    if (onCopyCompare case final onCopy?)
                      BistreCopyIconButton(
                        key: const ValueKey<String>('branch_diff_copy'),
                        size: 12,
                        dimension: 26,
                        copiedColor: theme.statusOk,
                        semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                        copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                        onCopy: onCopy,
                      ),
                    if (!compareIsActive && onRestoreCompare != null)
                      BistreIconButton(
                        key: const ValueKey<String>('branch_diff_restore'),
                        icon: BistreUiIcon.check,
                        size: 12,
                        dimension: 26,
                        color: activeInk,
                        semanticsLabel: l10n.t(L10nKey.chatBranchCompareSwitch),
                        tooltip: l10n.t(L10nKey.chatBranchCompareSwitch),
                        onPressed: onRestoreCompare,
                      ),
                  ], spacing: 2),
                ),
              ),
          ],
        ).constrain(minHeight: 26),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreActionRow(
      builder: (ctx, hovered, focusWithin) {
        final showActions =
            ViewportLayoutScope.isTouchViewportOf(ctx) ||
            hovered ||
            focusWithin;
        final metaBar = _buildMetaBar(ctx, theme, showActions: showActions);
        if (rows.isEmpty) {
          final fallback = DirectionalBlock(
            text: fallbackContent,
            child: InkText(fallbackContent, color: theme.inkPrimary),
          );
          if (metaBar == null) return fallback;
          return bistreColumn([metaBar, BistreSpacing.xy(10, 8).pad(fallback)]);
        }
        final children = <Widget>[?metaBar];
        var inFence = false;
        for (var i = 0; i < rows.length; i++) {
          final row = rows[i];
          final isFenceLine = row.text.trimLeft().startsWith('```');
          final isCode = inFence || isFenceLine;
          if (isFenceLine) inFence = !inFence;
          children.add(
            _buildDiffLineRow(
              ctx,
              theme,
              i,
              row,
              isCode: isCode,
              isFenceDelimiter: isFenceLine,
            ),
          );
        }
        return bistreColumn(children, start: true);
      },
    );
  }
}

Widget _buildDiffLineRow(
  BuildContext context,
  BistreThemeData theme,
  int index,
  BranchDiffRow row, {
  required bool isCode,
  required bool isFenceDelimiter,
}) {
  final colors = readableDiffColors(theme, row.kind, isCode: isCode);
  final gutterStyle =
      BistreTypography.codeBlock(
        colors.signInk,
        config: theme.typography,
      ).copyWith(
        fontWeight: FontWeight.w700,
        fontFeatures: const [FontFeature.tabularFigures()],
      );
  final markerKey = switch (row.kind) {
    BranchDiffRowKind.added => const ValueKey<String>('diff_marker_added'),
    BranchDiffRowKind.removed => const ValueKey<String>('diff_marker_removed'),
    BranchDiffRowKind.unchanged => null,
  };
  final Widget lineContent;
  if (row.text.trim().isEmpty) {
    lineContent = const SizedBox(height: 10);
  } else if (isCode) {
    final codeStyle = BistreTypography.codeBlock(
      isFenceDelimiter ? theme.inkMuted : colors.textInk,
      config: theme.typography,
    );
    lineContent = Directionality(
      textDirection: TextDirection.ltr,
      child: Text(
        row.text,
        softWrap: true,
        style: isFenceDelimiter
            ? codeStyle.copyWith(fontSize: (codeStyle.fontSize ?? 13) - 1)
            : codeStyle,
      ),
    );
  } else {
    final proseStyle = BistreTypography.bodyProse(
      colors.textInk,
      config: theme.typography,
      isRtl: contentDirection(row.text) == TextDirection.rtl,
    );
    lineContent = DirectionalBlock(
      text: row.text,
      child: Text(
        row.text,
        softWrap: true,
        style: row.text.trimLeft().startsWith('#')
            ? proseStyle.copyWith(fontWeight: FontWeight.w600)
            : proseStyle,
      ),
    );
  }
  final rowBody = DecoratedBox(
    key: ValueKey<String>('branch_diff_row_$index'),
    decoration: BoxDecoration(
      color: colors.bg,
      border: theme.reducedEffects && row.kind != BranchDiffRowKind.unchanged
          ? Border(bottom: BorderSide(color: theme.borderControl))
          : null,
    ),
    child: BistreSpacing.steb(10, isCode ? 2 : 3, 10, isCode ? 2 : 3).pad(
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Directionality(
            textDirection: TextDirection.ltr,
            child: SizedBox(
              width: 16 * iconScaleOf(context),
              child: Text(
                key: markerKey,
                colors.sign,
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                style: gutterStyle,
              ),
            ),
          ),
          Expanded(child: lineContent),
        ],
      ),
    ),
  );
  if (row.kind == BranchDiffRowKind.unchanged || colors.stripe == null) {
    return rowBody;
  }
  return Stack(
    children: [
      rowBody,
      PositionedDirectional(
        start: 0,
        top: 0,
        bottom: 0,
        width: 2.5,
        child: ColoredBox(color: colors.stripe!),
      ),
    ],
  );
}

Widget _buildBranchPlate({
  required FolioController controller,
  required BranchSiblingSummary summary,
  required EngineNode node,
  required bool isActive,
  required bool inlineHeader,
  required bool reduceMotionOverride,
  required ValueChanged<EngineNode>? onCopyBranch,
  required ValueChanged<int>? onRestoreBranch,
  Widget Function(Widget body)? wrapBody,
}) {
  final body = BranchPaneBody(controller: controller, node: node);
  return BranchPanePlate(
    summary: summary,
    isActive: isActive,
    inlineHeader: inlineHeader,
    reduceMotionOverride: reduceMotionOverride,
    onCopy: onCopyBranch == null ? null : () => onCopyBranch(node),
    onRestore: onRestoreBranch == null
        ? null
        : () => onRestoreBranch(summary.index),
    child: wrapBody == null ? body : wrapBody(body),
  );
}

/// Synchronized side-by-side branch comparison plates with proportional scroll mapping.
class BranchSideBySideView extends StatefulWidget {
  const BranchSideBySideView({
    super.key,
    required this.controller,
    required this.baseNode,
    required this.compareNode,
    required this.baseSummary,
    required this.compareSummary,
    required this.baseIsActive,
    required this.compareIsActive,
    this.maxPaneHeight = 520,
    this.reduceMotionOverride = false,
    this.onCopyBranch,
    this.onRestoreBranch,
  });

  final FolioController controller;
  final EngineNode baseNode, compareNode;
  final BranchSiblingSummary baseSummary, compareSummary;
  final bool baseIsActive, compareIsActive, reduceMotionOverride;
  final double maxPaneHeight;
  final ValueChanged<EngineNode>? onCopyBranch;
  final ValueChanged<int>? onRestoreBranch;

  @override
  State<BranchSideBySideView> createState() => _BranchSideBySideViewState();
}

class _BranchSideBySideViewState extends State<BranchSideBySideView> {
  final ScrollController _baseScroll = ScrollController();
  final ScrollController _compareScroll = ScrollController();
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    _baseScroll.addListener(_onBaseScroll);
    _compareScroll.addListener(_onCompareScroll);
  }

  @override
  void dispose() {
    _baseScroll
      ..removeListener(_onBaseScroll)
      ..dispose();
    _compareScroll
      ..removeListener(_onCompareScroll)
      ..dispose();
    super.dispose();
  }

  void _onBaseScroll() => _syncScroll(_baseScroll, _compareScroll);
  void _onCompareScroll() => _syncScroll(_compareScroll, _baseScroll);

  void _syncScroll(ScrollController source, ScrollController target) {
    if (_syncing || !source.hasClients || !target.hasClients) return;
    final srcMax = source.position.maxScrollExtent;
    final dstMax = target.position.maxScrollExtent;
    if (srcMax <= 0 || dstMax <= 0) return;
    _syncing = true;
    try {
      target.jumpTo((source.offset / srcMax).clamp(0.0, 1.0) * dstMax);
    } finally {
      _syncing = false;
    }
  }

  Widget _scrollPlate(
    Key key,
    ScrollController ctrl,
    EngineNode node,
    BranchSiblingSummary summary,
    bool active,
  ) => _buildBranchPlate(
    controller: widget.controller,
    summary: summary,
    node: node,
    isActive: active,
    inlineHeader: true,
    reduceMotionOverride: widget.reduceMotionOverride,
    onCopyBranch: widget.onCopyBranch,
    onRestoreBranch: widget.onRestoreBranch,
    wrapBody: (body) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxPaneHeight),
      child: SingleChildScrollView(key: key, controller: ctrl, child: body),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final ruleColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: _scrollPlate(
            const ValueKey<String>('branch_compare_scroll_base'),
            _baseScroll,
            widget.baseNode,
            widget.baseSummary,
            widget.baseIsActive,
          ),
        ),
        BistreSpacing.sym(10).pad(
          SizedBox(width: 1, height: 32, child: ColoredBox(color: ruleColor)),
        ),
        Expanded(
          child: _scrollPlate(
            const ValueKey<String>('branch_compare_scroll_compare'),
            _compareScroll,
            widget.compareNode,
            widget.compareSummary,
            widget.compareIsActive,
          ),
        ),
      ],
    );
  }
}

/// Full-width stacked view for narrow viewports, 200% text scale, or explicit Stacked mode.
class BranchStackedView extends StatelessWidget {
  const BranchStackedView({
    super.key,
    required this.controller,
    required this.baseNode,
    required this.compareNode,
    required this.baseSummary,
    required this.compareSummary,
    required this.baseIsActive,
    required this.compareIsActive,
    this.reduceMotionOverride = false,
    this.onCopyBranch,
    this.onRestoreBranch,
  });

  final FolioController controller;
  final EngineNode baseNode, compareNode;
  final BranchSiblingSummary baseSummary, compareSummary;
  final bool baseIsActive, compareIsActive, reduceMotionOverride;
  final ValueChanged<EngineNode>? onCopyBranch;
  final ValueChanged<int>? onRestoreBranch;

  @override
  Widget build(BuildContext context) => bistreColumn([
    _buildBranchPlate(
      controller: controller,
      summary: baseSummary,
      node: baseNode,
      isActive: baseIsActive,
      inlineHeader: false,
      reduceMotionOverride: reduceMotionOverride,
      onCopyBranch: onCopyBranch,
      onRestoreBranch: onRestoreBranch,
    ),
    _buildBranchPlate(
      controller: controller,
      summary: compareSummary,
      node: compareNode,
      isActive: compareIsActive,
      inlineHeader: false,
      reduceMotionOverride: reduceMotionOverride,
      onCopyBranch: onCopyBranch,
      onRestoreBranch: onRestoreBranch,
    ),
  ], spacing: BistreSpacing.s12);
}
