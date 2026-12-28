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

/// Full-width ordered line-diff view with WCAG AA/AAA semantic `+`/`-` gutters,
/// archival eyebrow strip, quiet hover/focus Copy/Restore actions, and unclipped code blocks.
class BranchDiffHighlightView extends StatefulWidget {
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

  @override
  State<BranchDiffHighlightView> createState() =>
      _BranchDiffHighlightViewState();
}

class _BranchDiffHighlightViewState extends State<BranchDiffHighlightView> {
  bool _hovered = false;
  bool _focusWithin = false;

  Widget? _buildMetaBar(BuildContext context, BistreThemeData theme) {
    final summary = widget.compareSummary;
    if (summary == null &&
        widget.onCopyCompare == null &&
        widget.onRestoreCompare == null) {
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
    final ruleColor = hc ? theme.borderControl : theme.borderHairline;
    final activeInk = hc ? theme.borderControl : theme.accentBrass;
    final phone = ViewportLayoutScope.isTouchViewportOf(context);
    final showActions = phone || _hovered || _focusWithin;
    final title = summary == null
        ? ''
        : l10n.t(L10nKey.chatBranchCompareSibling, {
            'index': summary.index + 1,
          });
    final meta = summary == null ? '' : formatBranchMeta(l10n, summary);

    return DecoratedBox(
      key: const ValueKey<String>('branch_diff_meta_bar'),
      decoration: BoxDecoration(
        color: barBg,
        border: Border(bottom: BorderSide(color: ruleColor)),
      ),
      child: BistreSpacing.xy(10, 5)
          .pad(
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
                          color: widget.compareIsActive
                              ? activeInk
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
                  ),
                ),
                if (widget.onCopyCompare != null ||
                    (!widget.compareIsActive &&
                        widget.onRestoreCompare != null))
                  RestAccessibleActions(
                    visible: showActions,
                    reduceMotionOverride: widget.reduceMotionOverride,
                    onFocusWithinChanged: (v) {
                      if (_focusWithin != v) setState(() => _focusWithin = v);
                    },
                    child: BistreSpacing.only(s: 6).pad(
                      bistreRow([
                        if (widget.onCopyCompare != null)
                          BistreCopyIconButton(
                            key: const ValueKey<String>('branch_diff_copy'),
                            size: 12,
                            dimension: 26,
                            copiedColor: theme.statusOk,
                            semanticsLabel: l10n.t(L10nKey.chatActionCopy),
                            copiedSemanticsLabel: l10n.t(
                              L10nKey.chatActionCopied,
                            ),
                            onCopy: widget.onCopyCompare!,
                          ),
                        if (!widget.compareIsActive &&
                            widget.onRestoreCompare != null)
                          BistreIconButton(
                            key: const ValueKey<String>('branch_diff_restore'),
                            icon: BistreUiIcon.check,
                            size: 12,
                            dimension: 26,
                            color: activeInk,
                            semanticsLabel: l10n.t(
                              L10nKey.chatBranchCompareSwitch,
                            ),
                            tooltip: l10n.t(L10nKey.chatBranchCompareSwitch),
                            onPressed: widget.onRestoreCompare,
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
    final metaBar = _buildMetaBar(context, theme);
    if (widget.rows.isEmpty) {
      final fallback = OwnDirection(
        text: widget.fallbackContent,
        child: InkText(widget.fallbackContent, color: theme.inkPrimary),
      );
      if (metaBar == null) return fallback;
      return bistreColumn([metaBar, BistreSpacing.xy(10, 8).pad(fallback)]);
    }

    final children = <Widget>[?metaBar];
    var inFence = false;
    for (var i = 0; i < widget.rows.length; i++) {
      final row = widget.rows[i];
      final trimmed = row.text.trimLeft();
      final isFenceLine = trimmed.startsWith('```');
      final isCode = inFence || isFenceLine;
      if (isFenceLine) inFence = !inFence;
      children.add(
        _BranchDiffLineRow(
          key: ValueKey<String>('branch_diff_row_$i'),
          row: row,
          isCode: isCode,
          isFenceDelimiter: isFenceLine,
        ),
      );
    }
    return MouseRegion(
      opaque: false,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: bistreColumn(children, start: true),
    );
  }
}

class _BranchDiffLineRow extends StatelessWidget {
  const _BranchDiffLineRow({
    super.key,
    required this.row,
    required this.isCode,
    required this.isFenceDelimiter,
  });

  final BranchDiffRow row;
  final bool isCode, isFenceDelimiter;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hc = theme.reducedEffects;
    final colors = readableDiffColors(theme, row.kind, isCode: isCode);
    final gutterStyle =
        BistreTypography.codeBlock(
          colors.signInk,
          config: theme.typography,
        ).copyWith(
          fontWeight: FontWeight.w700,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        );
    final textWidget = _buildLineContent(theme, colors.textInk);
    final markerKey = switch (row.kind) {
      BranchDiffRowKind.added => const ValueKey<String>('diff_marker_added'),
      BranchDiffRowKind.removed => const ValueKey<String>(
        'diff_marker_removed',
      ),
      BranchDiffRowKind.unchanged => null,
    };
    final changed = row.kind != BranchDiffRowKind.unchanged;
    final stripeW = changed ? (hc ? 3.0 : 2.5) : 1.0;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.bg,
        border: colors.stripe != null || (hc && changed)
            ? BorderDirectional(
                start: colors.stripe != null
                    ? BorderSide(color: colors.stripe!, width: stripeW)
                    : BorderSide.none,
                bottom: hc && changed
                    ? BorderSide(color: theme.borderControl)
                    : BorderSide.none,
              )
            : null,
      ),
      child:
          BistreSpacing.steb(
            changed ? 6 : 8.5,
            isCode ? 2 : 3,
            10,
            isCode ? 2 : 3,
          ).pad(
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
                Expanded(child: textWidget),
              ],
            ),
          ),
    );
  }

  Widget _buildLineContent(BistreThemeData theme, Color textInk) {
    if (row.text.trim().isEmpty) {
      return const SizedBox(height: 10);
    }
    if (isCode) {
      final codeStyle = BistreTypography.codeBlock(
        isFenceDelimiter ? theme.inkMuted : textInk,
        config: theme.typography,
      );
      return Directionality(
        textDirection: TextDirection.ltr,
        child: Text(
          row.text,
          softWrap: true,
          style: isFenceDelimiter
              ? codeStyle.copyWith(fontSize: (codeStyle.fontSize ?? 13) - 1)
              : codeStyle,
        ),
      );
    }
    final isHeading = row.text.trimLeft().startsWith('#');
    final proseStyle = BistreTypography.bodyProse(
      textInk,
      config: theme.typography,
    );
    return OwnDirection(
      text: row.text,
      child: Text(
        row.text,
        softWrap: true,
        style: isHeading
            ? proseStyle.copyWith(fontWeight: FontWeight.w600)
            : proseStyle,
      ),
    );
  }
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
      final ratio = (source.offset / srcMax).clamp(0.0, 1.0);
      target.jumpTo(ratio * dstMax);
    } finally {
      _syncing = false;
    }
  }

  Widget _buildScrollPlate({
    required Key scrollKey,
    required ScrollController scrollCtrl,
    required EngineNode node,
    required BranchSiblingSummary summary,
    required bool isActive,
  }) => BranchPanePlate(
    summary: summary,
    isActive: isActive,
    inlineHeader: true,
    reduceMotionOverride: widget.reduceMotionOverride,
    onCopy: widget.onCopyBranch == null
        ? null
        : () => widget.onCopyBranch!(node),
    onRestore: widget.onRestoreBranch == null
        ? null
        : () => widget.onRestoreBranch!(summary.index),
    child: ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxPaneHeight),
      child: SingleChildScrollView(
        key: scrollKey,
        controller: scrollCtrl,
        physics: const ClampingScrollPhysics(),
        child: BranchPaneBody(controller: widget.controller, node: node),
      ),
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
          child: _buildScrollPlate(
            scrollKey: const ValueKey<String>('branch_compare_scroll_base'),
            scrollCtrl: _baseScroll,
            node: widget.baseNode,
            summary: widget.baseSummary,
            isActive: widget.baseIsActive,
          ),
        ),
        BistreSpacing.sym(10).pad(
          SizedBox(width: 1, height: 32, child: ColoredBox(color: ruleColor)),
        ),
        Expanded(
          child: _buildScrollPlate(
            scrollKey: const ValueKey<String>('branch_compare_scroll_compare'),
            scrollCtrl: _compareScroll,
            node: widget.compareNode,
            summary: widget.compareSummary,
            isActive: widget.compareIsActive,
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

  Widget _pane(BranchSiblingSummary summary, EngineNode node, bool active) =>
      BranchPanePlate(
        summary: summary,
        isActive: active,
        reduceMotionOverride: reduceMotionOverride,
        onCopy: onCopyBranch == null ? null : () => onCopyBranch!(node),
        onRestore: onRestoreBranch == null
            ? null
            : () => onRestoreBranch!(summary.index),
        child: BranchPaneBody(controller: controller, node: node),
      );

  @override
  Widget build(BuildContext context) => bistreColumn([
    _pane(baseSummary, baseNode, baseIsActive),
    _pane(compareSummary, compareNode, compareIsActive),
  ], spacing: BistreSpacing.s12);
}
