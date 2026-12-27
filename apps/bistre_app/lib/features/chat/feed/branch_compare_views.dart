import 'package:flutter/widgets.dart';

import '../../../bridge/action_stream.dart';
import '../../../bridge/bistre_engine.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import '../markdown/markdown_folio_view.dart';
import 'content_direction.dart';

/// Formats a branch summary's timestamp and descendant turn count for metadata rows.
String formatBranchMeta(
  BuildContext context,
  BistreLocalizationController l10n,
  BranchSiblingSummary summary, {
  bool includeModel = true,
}) {
  final timeLabel = summary.createdAtMs > 0
      ? l10n.formatClockTime(
          DateTime.fromMillisecondsSinceEpoch(summary.createdAtMs),
          use24Hour: MediaQuery.maybeAlwaysUse24HourFormatOf(context) ?? false,
        )
      : '';
  return l10n.joinMeta(<String>[
    if (includeModel && summary.modelId.isNotEmpty)
      l10n.isolate(summary.modelId),
    if (timeLabel.isNotEmpty) timeLabel,
    l10n.t(L10nKey.chatBranchCompareTurns, {'count': summary.descendantCount}),
  ]);
}

/// Full-width ordered line-diff view with semantic `+`/`-` gutters and unclipped code blocks.
class BranchDiffHighlightView extends StatelessWidget {
  const BranchDiffHighlightView({
    super.key,
    required this.rows,
    required this.fallbackContent,
  });

  final List<BranchDiffRow> rows;
  final String fallbackContent;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    if (rows.isEmpty) {
      return OwnDirection(
        text: fallbackContent,
        child: InkText(fallbackContent, color: theme.inkPrimary),
      );
    }

    final children = <Widget>[];
    var inFence = false;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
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
    return bistrePanel(
      theme.isDark ? theme.bgCanvas : theme.bgElevated,
      radius: BistreRadius.control,
      border: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
      child: ClipRRect(
        borderRadius: BistreRadius.control,
        child: bistreColumn(children, start: true),
      ),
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
    final (
      Color? bg,
      Color? stripe,
      Color signColor,
      String sign,
    ) = switch (row.kind) {
      BranchDiffRowKind.added => (
        BistreHsv.blendOver(
          theme.statusOk.withValues(alpha: theme.isDark ? 0.16 : 0.10),
          theme.bgCanvas,
        ),
        theme.statusOk,
        theme.statusOk,
        '+',
      ),
      BranchDiffRowKind.removed => (
        BistreHsv.blendOver(
          theme.statusErr.withValues(alpha: theme.isDark ? 0.16 : 0.10),
          theme.bgCanvas,
        ),
        theme.statusErr,
        theme.statusErr,
        '-',
      ),
      BranchDiffRowKind.unchanged => (
        isCode ? (theme.codeBg ?? theme.bgSurface) : null,
        null,
        theme.inkMuted,
        ' ',
      ),
    };

    final gutterStyle = BistreTypography.codeBlock(
      signColor,
      config: theme.typography,
    ).copyWith(fontWeight: FontWeight.w700);
    final textWidget = _buildLineContent(theme);
    final markerKey = switch (row.kind) {
      BranchDiffRowKind.added => const ValueKey<String>('diff_marker_added'),
      BranchDiffRowKind.removed => const ValueKey<String>(
        'diff_marker_removed',
      ),
      BranchDiffRowKind.unchanged => null,
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        border: stripe != null
            ? BorderDirectional(start: BorderSide(color: stripe, width: 2.5))
            : null,
      ),
      child:
          BistreSpacing.steb(
            stripe != null ? 6 : 8.5,
            isCode ? 2 : 3,
            10,
            isCode ? 2 : 3,
          ).pad(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                SizedBox(
                  width: 16 * iconScaleOf(context),
                  child: Text(
                    key: markerKey,
                    sign,
                    textAlign: TextAlign.center,
                    textDirection: TextDirection.ltr,
                    style: gutterStyle,
                  ),
                ),
                Expanded(child: textWidget),
              ],
            ),
          ),
    );
  }

  Widget _buildLineContent(BistreThemeData theme) {
    if (row.text.trim().isEmpty) {
      return const SizedBox(height: 10);
    }
    if (isCode) {
      final codeStyle = BistreTypography.codeBlock(
        isFenceDelimiter ? theme.inkMuted : theme.inkPrimary,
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
      theme.inkPrimary,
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

/// Synchronized side-by-side branch comparison panes with proportional scroll mapping.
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
  });

  final FolioController controller;
  final EngineNode baseNode, compareNode;
  final BranchSiblingSummary baseSummary, compareSummary;
  final bool baseIsActive, compareIsActive;
  final double maxPaneHeight;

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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final divider = BistreSpacing.sym(
      14,
    ).pad(SizedBox(width: 1, child: ColoredBox(color: theme.borderHairline)));
    return bistreColumn([
      IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: BistreSpacing.only(b: BistreSpacing.s8).pad(
                BranchPaneHeader(
                  summary: widget.baseSummary,
                  isActive: widget.baseIsActive,
                  inlineLayout: true,
                ),
              ),
            ),
            divider,
            Expanded(
              child: BistreSpacing.only(b: BistreSpacing.s8).pad(
                BranchPaneHeader(
                  summary: widget.compareSummary,
                  isActive: widget.compareIsActive,
                  inlineLayout: true,
                ),
              ),
            ),
          ],
        ),
      ),
      ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxPaneHeight),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: SingleChildScrollView(
                key: const ValueKey<String>('branch_compare_scroll_base'),
                controller: _baseScroll,
                physics: const ClampingScrollPhysics(),
                child: BranchPaneBody(
                  controller: widget.controller,
                  node: widget.baseNode,
                ),
              ),
            ),
            divider,
            Expanded(
              child: SingleChildScrollView(
                key: const ValueKey<String>('branch_compare_scroll_compare'),
                controller: _compareScroll,
                physics: const ClampingScrollPhysics(),
                child: BranchPaneBody(
                  controller: widget.controller,
                  node: widget.compareNode,
                ),
              ),
            ),
          ],
        ),
      ),
    ]);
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
  });

  final FolioController controller;
  final EngineNode baseNode, compareNode;
  final BranchSiblingSummary baseSummary, compareSummary;
  final bool baseIsActive, compareIsActive;

  @override
  Widget build(BuildContext context) => bistreColumn([
    bistreColumn(
      [
        BranchPaneHeader(summary: baseSummary, isActive: baseIsActive),
        BranchPaneBody(controller: controller, node: baseNode),
      ],
      spacing: BistreSpacing.s8,
      start: true,
    ),
    const FolioDivider(),
    bistreColumn(
      [
        BranchPaneHeader(summary: compareSummary, isActive: compareIsActive),
        BranchPaneBody(controller: controller, node: compareNode),
      ],
      spacing: BistreSpacing.s8,
      start: true,
    ),
  ], spacing: BistreSpacing.s12);
}

/// Compact metadata header above a Side-by-Side or Stacked branch pane.
class BranchPaneHeader extends StatelessWidget {
  const BranchPaneHeader({
    super.key,
    required this.summary,
    required this.isActive,
    this.inlineLayout = false,
  });

  final BranchSiblingSummary summary;
  final bool isActive, inlineLayout;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final title = l10n.t(L10nKey.chatBranchCompareSibling, {
      'index': summary.index + 1,
    });
    final meta = formatBranchMeta(context, l10n, summary);

    final headerBg = isActive
        ? BistreHsv.blendOver(
            theme.accentBrass.withValues(alpha: theme.isDark ? 0.14 : 0.08),
            theme.bgSurface,
          )
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.65);
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final content = inlineLayout
        ? bistreRow(
            [
              if (isActive) bistreDot(theme.accentBrass, 6),
              Text.rich(
                TextSpan(
                  children: <InlineSpan>[
                    TextSpan(
                      text: title,
                      style: BistreTypography.labelStrong(
                        isActive ? theme.accentBrass : theme.inkPrimary,
                        config: theme.typography,
                      ),
                    ),
                    if (meta.isNotEmpty)
                      TextSpan(
                        text: '  $meta',
                        style: BistreTypography.captionMeta(
                          theme.inkMuted,
                          config: theme.typography,
                        ),
                      ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ).exp,
            ],
            spacing: 6,
            max: true,
          )
        : bistreWrap(
            [
              if (isActive) bistreDot(theme.accentBrass, 6),
              InkText.label(
                title,
                color: isActive ? theme.accentBrass : theme.inkPrimary,
              ),
              if (meta.isNotEmpty) InkText.caption(meta, color: theme.inkMuted),
            ],
            spacing: 6,
            runSpacing: 2,
            center: true,
          );

    return ClipRRect(
      borderRadius: BistreRadius.chip,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: headerBg,
          border: BorderDirectional(
            start: BorderSide(
              color: isActive ? theme.accentBrass : borderColor,
              width: isActive ? 2.5 : 1,
            ),
            top: BorderSide(color: borderColor),
            end: BorderSide(color: borderColor),
            bottom: BorderSide(color: borderColor),
          ),
        ),
        child: BistreSpacing.xy(10, 5).pad(content).constrain(minHeight: 28),
      ),
    );
  }
}

/// Renders one branch body via [MarkdownFolioView] with per-content bidi direction.
class BranchPaneBody extends StatelessWidget {
  const BranchPaneBody({
    super.key,
    required this.controller,
    required this.node,
  });

  final FolioController controller;
  final EngineNode node;

  @override
  Widget build(BuildContext context) => Align(
    alignment: AlignmentDirectional.topStart,
    child: OwnDirection(
      text: node.content,
      child: MarkdownFolioView(
        markdown: node.content,
        onCopyCode: controller.copyCode,
        onOpenLink: controller.openLink,
        renderMath: controller.uiPrefs.renderMathFormulas,
        foldCodeBlocks: controller.uiPrefs.autoCollapseCodeBlocks,
      ),
    ),
  );
}
