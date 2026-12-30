import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_code_card.dart'
    show
        buildArtifactCopyButton,
        buildHoverFocusRegion,
        resolveArtifactActionInk;
import 'markdown_frame_cache.dart' show MarkdownTableColumnCache;
import 'markdown_inline_spans.dart';

export 'markdown_frame_cache.dart' show MarkdownTableColumnCache;

/// Open architectural hairline GFM table with cached fixed column widths,
/// subtle desktop row hover highlights, and quiet CSV/Markdown copy controls.
class MarkdownTableCard extends StatefulWidget {
  const MarkdownTableCard({
    super.key,
    required this.block,
    required this.renderMath,
    required this.onCopyCode,
    required this.onOpenLink,
  });

  final TableDisplayBlock block;
  final bool renderMath;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String> onOpenLink;

  @override
  State<MarkdownTableCard> createState() => _MarkdownTableCardState();
}

class _MarkdownTableCardState extends State<MarkdownTableCard> {
  static final RegExp _kNumericMetric = RegExp(
    r'^[<>=\+\-\u00B1~$\u20AC\u00A3]?\s*[0-9][0-9,\._:/\s%a-zA-Z]*$',
  );

  int? _hoveredRow;
  bool _hoveredCard = false;
  bool _focusWithin = false;
  bool _copied = false;

  bool _isNumericColumn(int col) {
    var nonEmpty = 0;
    for (final row in widget.block.rows) {
      if (col >= row.length) continue;
      final t = row[col].plain.trim();
      if (t.isEmpty) continue;
      if (!_kNumericMetric.hasMatch(t)) return false;
      nonEmpty++;
    }
    return nonEmpty > 0;
  }

  @override
  Widget build(BuildContext context) {
    final colCount = widget.block.header.length;
    if (colCount == 0) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final phone = isPhoneWidth(context);
    final headerStyle =
        BistreTypography.labelStrong(
          theme.inkPrimary,
          config: theme.typography,
          tabularFigures: true,
        ).copyWith(
          letterSpacing: isRtl ? 0.0 : 0.25,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        );
    final cellStyle = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
      tabularFigures: true,
      isRtl: isRtl,
    ).copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]);
    final textScale = MediaQuery.textScalerOf(context)
        .scale(1.0)
        .clamp(1.0, 2.0);
    final maxCellWidth = 300.0 * textScale;
    final numericCols = <bool>[
      for (var col = 0; col < colCount; col++) _isNumericColumn(col),
    ];
    final actionsProminent =
        phone ||
        theme.reducedEffects ||
        _hoveredCard ||
        _focusWithin ||
        _copied;
    final sheetBg = theme.bgCanvas;
    final outerRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderControl.withValues(alpha: theme.isDark ? 0.55 : 0.48);

    return buildHoverFocusRegion(
      includeFocusSemantics: true,
      onHoverChanged: (v) {
        if (v) {
          if (!_hoveredCard) setState(() => _hoveredCard = true);
        } else if (_hoveredCard || _hoveredRow != null) {
          setState(() {
            _hoveredCard = false;
            _hoveredRow = null;
          });
        }
      },
      onFocusChanged: (v) {
        if (_focusWithin != v) setState(() => _focusWithin = v);
      },
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final availW = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : 0.0;
          final columnWidths = _computeColumnWidths(
            ctx,
            headerStyle: headerStyle,
            cellStyle: cellStyle,
            textScale: textScale,
            maxCellWidth: maxCellWidth,
            availableWidth: availW,
          );
          return bistreColumn([
            _buildUtilityStrip(
              theme,
              l10n,
              sheetBg: sheetBg,
              phone: phone,
              prominent: actionsProminent,
            ),
            DecoratedBox(
              key: const ValueKey<String>('markdown_table_hairline_frame'),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: outerRule, width: 1.5),
                  bottom: BorderSide(color: outerRule, width: 1.5),
                ),
              ),
              child: FocusableHorizontalScroller(
                fadeColor: sheetBg,
                child: _buildTable(
                  ctx,
                  theme,
                  l10n,
                  sheetBg: sheetBg,
                  columnWidths: columnWidths,
                  numericCols: numericCols,
                  headerStyle: headerStyle,
                  cellStyle: cellStyle,
                  textScale: textScale,
                  maxCellWidth: maxCellWidth,
                ),
              ),
            ),
          ]);
        },
      ),
    );
  }

  Map<int, TableColumnWidth> _computeColumnWidths(
    BuildContext context, {
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
    required double availableWidth,
  }) {
    final colCount = widget.block.header.length;
    final colWidths = MarkdownTableColumnCache.resolve(
      widget.block,
      headerStyle: headerStyle,
      cellStyle: cellStyle,
      textScale: textScale,
      maxCellWidth: maxCellWidth,
      textDirection: Directionality.of(context),
    );
    final totalWidth = colWidths.fold<double>(0.0, (a, b) => a + b);
    final equalShare = (availableWidth > 0 && totalWidth < availableWidth)
        ? availableWidth / colCount
        : 0.0;
    return <int, TableColumnWidth>{
      for (var col = 0; col < colCount; col++)
        col: FixedColumnWidth(
          colWidths[col] < equalShare ? equalShare : colWidths[col],
        ),
    };
  }

  String _headerMetadata(BistreLocalizationController? l10n) {
    final rows = widget.block.rows.length;
    final cols = widget.block.header.length;
    if (l10n != null) {
      return l10n.t(L10nKey.chatTableDimensions, {'rows': rows, 'cols': cols});
    }
    return '${rows == 1 ? '1 row' : '$rows rows'} x ${cols == 1 ? '1 col' : '$cols cols'}';
  }

  Widget _buildUtilityStrip(
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
    required Color sheetBg,
    required bool phone,
    required bool prominent,
  }) {
    final actionInk = resolveArtifactActionInk(
      theme,
      sheetBg,
      prominent: prominent,
    );
    final copiedLabel = l10n?.t(L10nKey.chatActionCopied) ?? 'Copied';
    void onCopied(bool v) {
      if (_copied != v && mounted) setState(() => _copied = v);
    }

    return SelectionContainer.disabled(
      child: BistreSpacing.steb(2, 0, 0, 4).pad(
        bistreRow(
          [
            InkText(
              _headerMetadata(l10n),
              role: InkTextRole.sectionEyebrow,
              color: theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
              singleLine: true,
              tabularFigures: true,
            ).exp,
            bistreRow([
              buildArtifactCopyButton(
                icon: BistreUiIcon.exportIcon,
                theme: theme,
                ink: actionInk,
                phone: phone,
                semanticsLabel: l10n?.t(L10nKey.chatTableCopyCsv) ?? 'Copy CSV',
                copiedSemanticsLabel: copiedLabel,
                onCopiedChanged: onCopied,
                onCopy: () => widget.onCopyCode(widget.block.csv),
              ),
              buildArtifactCopyButton(
                theme: theme,
                ink: actionInk,
                phone: phone,
                semanticsLabel:
                    l10n?.t(L10nKey.chatTableCopyMd) ?? 'Copy Markdown',
                copiedSemanticsLabel: copiedLabel,
                onCopiedChanged: onCopied,
                onCopy: () => widget.onCopyCode(widget.block.markdown),
              ),
            ], spacing: 2),
          ],
          spacing: 8,
          max: true,
        ),
      ),
    );
  }

  Widget _buildTable(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
    required Color sheetBg,
    required Map<int, TableColumnWidth> columnWidths,
    required List<bool> numericCols,
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
  }) {
    final colCount = widget.block.header.length;
    final rowRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final headerRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderControl.withValues(alpha: theme.isDark ? 0.50 : 0.44);
    final headerBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(sheetBg, lightDepth: 0.048, darkDepth: 0.30);
    final stripeDec = theme.reducedEffects
        ? null
        : BoxDecoration(
            color: theme.recessedSurfaceOn(
              sheetBg,
              lightDepth: 0.018,
              darkDepth: 0.14,
            ),
          );
    final hoverDec = BoxDecoration(color: theme.hoverTint);

    return Table(
      columnWidths: columnWidths,
      defaultColumnWidth: FixedColumnWidth(120.0 * textScale),
      border: TableBorder(horizontalInside: BorderSide(color: rowRule)),
      children: [
        TableRow(
          decoration: BoxDecoration(
            color: headerBg,
            border: Border(bottom: BorderSide(color: headerRule, width: 1.25)),
          ),
          children: [
            for (var col = 0; col < colCount; col++)
              Semantics(
                header: true,
                child: _buildCell(
                  context,
                  theme,
                  l10n,
                  widget.block.header[col],
                  headerStyle,
                  col,
                  isNumericCol: numericCols[col],
                  maxCellWidth: maxCellWidth,
                  isHeader: true,
                ),
              ),
          ],
        ),
        for (var r = 0; r < widget.block.rows.length; r++)
          TableRow(
            decoration: _hoveredRow == r
                ? hoverDec
                : (r.isOdd ? stripeDec : null),
            children: [
              for (var col = 0; col < colCount; col++)
                MouseRegion(
                  onEnter: (_) {
                    if (_hoveredRow != r) setState(() => _hoveredRow = r);
                  },
                  onExit: (_) {
                    if (_hoveredRow == r) setState(() => _hoveredRow = null);
                  },
                  child: Semantics(
                    container: true,
                    label: widget.block.header[col].plain.isEmpty
                        ? null
                        : widget.block.header[col].plain,
                    child: _buildCell(
                      context,
                      theme,
                      l10n,
                      col < widget.block.rows[r].length
                          ? widget.block.rows[r][col]
                          : const DisplayTableCell(
                              runs: <DisplayRun>[],
                              plain: '',
                            ),
                      cellStyle,
                      col,
                      isNumericCol: numericCols[col],
                      maxCellWidth: maxCellWidth,
                    ),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _buildCell(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayTableCell cell,
    TextStyle style,
    int col, {
    required bool isNumericCol,
    required double maxCellWidth,
    bool isHeader = false,
  }) {
    final declaredAlign = col < widget.block.alignments.length
        ? widget.block.alignments[col]
        : TextAlign.start;
    final align = (declaredAlign == TextAlign.start && isNumericCol)
        ? TextAlign.end
        : declaredAlign;
    final pinLtr =
        !isHeader &&
        (isNumericCol ||
            (align != TextAlign.start && align != TextAlign.center)) &&
        _kNumericMetric.hasMatch(cell.plain.trim());
    return BistreSpacing.xy(14, isHeader ? 9 : 10).pad(
      buildMarkdownRunRichText(
        context,
        theme,
        l10n,
        cell.runs,
        style,
        renderMath: widget.renderMath,
        onOpenLink: widget.onOpenLink,
        dir: cell.dir ?? (pinLtr ? TextDirection.ltr : null),
        textAlign: align,
      ).constrain(maxWidth: maxCellWidth),
    );
  }
}
