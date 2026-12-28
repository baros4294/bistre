import 'dart:collection' show LinkedHashMap;

import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'markdown_inline_spans.dart';

/// Bounded LRU cache of measured GFM table column widths.
abstract final class MarkdownTableColumnCache {
  static const int _kMaxCacheEntries = 32;
  static const double _kCellHorizontalPad = 32.0;

  static final LinkedHashMap<
    (TableDisplayBlock, double, double, String),
    List<double>
  >
  _cache =
      LinkedHashMap<
        (TableDisplayBlock, double, double, String),
        List<double>
      >();

  static int get debugEntries => _cache.length;

  static void clear() => _cache.clear();

  static List<double> resolve(
    TableDisplayBlock block, {
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
    required TextDirection textDirection,
  }) {
    final key = (
      block,
      textScale,
      cellStyle.fontSize ?? 14.0,
      cellStyle.fontFamily ?? '',
    );
    final cached = _cache.remove(key);
    if (cached != null) {
      _cache[key] = cached;
      return cached;
    }
    final widths = _measureColumns(
      block,
      headerStyle: headerStyle,
      cellStyle: cellStyle,
      textScale: textScale,
      maxCellWidth: maxCellWidth,
      textDirection: textDirection,
    );
    if (_cache.length >= _kMaxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = widths;
    return widths;
  }

  static List<double> _measureColumns(
    TableDisplayBlock block, {
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
    required TextDirection textDirection,
  }) {
    final colCount = block.header.length;
    final maxColWidth = maxCellWidth + _kCellHorizontalPad;
    final painter = TextPainter(
      textDirection: textDirection,
      textScaler: TextScaler.linear(textScale),
      maxLines: 1,
    );
    final widths = List<double>.filled(colCount, _kCellHorizontalPad);
    try {
      for (var col = 0; col < colCount; col++) {
        var best = _measureSingleLine(
          painter,
          block.header[col].plain,
          headerStyle,
        );
        final (longestA, longestB) = _twoLongestCellTexts(block.rows, col);
        for (final sample in [?longestA, ?longestB]) {
          final w = _measureSingleLine(painter, sample, cellStyle);
          if (w > best) best = w;
        }
        widths[col] = (best + _kCellHorizontalPad).clamp(
          _kCellHorizontalPad,
          maxColWidth,
        );
      }
    } finally {
      painter.dispose();
    }
    return widths;
  }

  static (String?, String?) _twoLongestCellTexts(
    List<List<DisplayTableCell>> rows,
    int col,
  ) {
    String? longestA;
    String? longestB;
    for (final row in rows) {
      if (col >= row.length) continue;
      final text = row[col].plain;
      if (longestA == null || text.length > longestA.length) {
        longestB = longestA;
        longestA = text;
      } else if (longestB == null || text.length > longestB.length) {
        longestB = text;
      }
    }
    return (longestA, longestB);
  }

  static double _measureSingleLine(
    TextPainter painter,
    String text,
    TextStyle style,
  ) {
    if (text.isEmpty) return 0.0;
    painter
      ..text = TextSpan(text: text, style: style)
      ..layout();
    return painter.maxIntrinsicWidth;
  }
}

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
  int? _hoveredRow;
  bool _hoveredCard = false;
  bool _focusWithin = false;
  bool _copied = false;

  void _setHoveredRow(int? row) {
    if (_hoveredRow != row) setState(() => _hoveredRow = row);
  }

  void _clearHoveredRow(int row) {
    if (_hoveredRow == row) setState(() => _hoveredRow = null);
  }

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
    final columnWidths = _computeColumnWidths(
      context,
      theme,
      headerStyle: headerStyle,
      cellStyle: cellStyle,
      textScale: textScale,
      maxCellWidth: maxCellWidth,
    );
    final numericCols = <bool>[
      for (var col = 0; col < colCount; col++) _isNumericColumn(col),
    ];
    final outerRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderControl.withValues(alpha: theme.isDark ? 0.50 : 0.44);
    final actionsProminent =
        isPhoneWidth(context) ||
        theme.reducedEffects ||
        _hoveredCard ||
        _focusWithin ||
        _copied;

    return MouseRegion(
      onEnter: (_) {
        if (!_hoveredCard) setState(() => _hoveredCard = true);
      },
      onExit: (_) {
        if (_hoveredCard || _hoveredRow != null) {
          setState(() {
            _hoveredCard = false;
            _hoveredRow = null;
          });
        }
      },
      child: Focus(
        skipTraversal: true,
        canRequestFocus: false,
        onFocusChange: (hasFocus) {
          if (_focusWithin != hasFocus) {
            setState(() => _focusWithin = hasFocus);
          }
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildUtilityStrip(theme, l10n, prominent: actionsProminent),
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: outerRule,
                    width: theme.reducedEffects ? 1.5 : 1.0,
                  ),
                  bottom: BorderSide(
                    color: outerRule,
                    width: theme.reducedEffects ? 1.5 : 1.0,
                  ),
                ),
              ),
              child: FocusableHorizontalScroller(
                fadeColor: theme.bgCanvas,
                borderRadius: BistreRadius.tiny,
                child: _buildTable(
                  context,
                  theme,
                  l10n,
                  columnWidths: columnWidths,
                  numericCols: numericCols,
                  headerStyle: headerStyle,
                  cellStyle: cellStyle,
                  textScale: textScale,
                  maxCellWidth: maxCellWidth,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Map<int, TableColumnWidth> _computeColumnWidths(
    BuildContext context,
    BistreThemeData theme, {
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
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
    final readingWidth = theme.typography.readingWidthPx.clamp(
      BistreSpacing.readingWidthMin,
      BistreSpacing.readingWidthMax,
    );
    final minTableWidth = isPhoneWidth(context)
        ? 0.0
        : (readingWidth - 2 * BistreSpacing.s24);
    var totalWidth = 0.0;
    for (final w in colWidths) {
      totalWidth += w;
    }
    final equalShare = totalWidth < minTableWidth
        ? minTableWidth / colCount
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
      return l10n.joinMeta([
        l10n.t(L10nKey.chatTableTitle),
        l10n.t(L10nKey.chatTableDimensions, {'rows': rows, 'cols': cols}),
      ]);
    }
    final rowLabel = rows == 1 ? '1 row' : '$rows rows';
    final colLabel = cols == 1 ? '1 col' : '$cols cols';
    return 'Table · $rowLabel × $colLabel';
  }

  Widget _buildUtilityStrip(
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
    required bool prominent,
  }) {
    final restInk = BistreAccentOption.readableInk(theme.inkMuted, <Color>[
      theme.bgCanvas,
    ], theme.inkPrimary);
    final prominentInk = BistreAccentOption.readableInk(
      theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary,
      <Color>[theme.bgCanvas],
      theme.inkPrimary,
    );
    final actionInk = prominent ? prominentInk : restInk;
    return SelectionContainer.disabled(
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(2, 2, 0, 5),
        child: bistreRow([
          BistreUiIcon.tableGrid.glyph(12, theme.inkMuted),
          const SizedBox(width: 6),
          InkText(
            _headerMetadata(l10n),
            role: InkTextRole.sectionEyebrow,
            color: theme.reducedEffects ? theme.inkSecondary : theme.inkMuted,
            singleLine: true,
            tabularFigures: true,
          ).exp,
          RepaintBoundary(
            child: bistreRow([
              BistreCopyIconButton(
                icon: BistreUiIcon.exportIcon,
                dimension: 26,
                color: actionInk,
                copiedColor: theme.statusOk,
                deferChrome: true,
                semanticsLabel: l10n?.t(L10nKey.chatTableCopyCsv) ?? 'Copy CSV',
                copiedSemanticsLabel:
                    l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
                onCopiedChanged: (v) {
                  if (_copied != v && mounted) setState(() => _copied = v);
                },
                onCopy: () => widget.onCopyCode(widget.block.csv),
              ),
              BistreCopyIconButton(
                dimension: 26,
                color: actionInk,
                copiedColor: theme.statusOk,
                deferChrome: true,
                semanticsLabel:
                    l10n?.t(L10nKey.chatTableCopyMd) ?? 'Copy Markdown',
                copiedSemanticsLabel:
                    l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
                onCopiedChanged: (v) {
                  if (_copied != v && mounted) setState(() => _copied = v);
                },
                onCopy: () => widget.onCopyCode(widget.block.markdown),
              ),
            ], spacing: 2),
          ),
        ], max: true),
      ),
    );
  }

  Widget _buildTable(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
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
        : theme.borderControl.withValues(alpha: theme.isDark ? 0.44 : 0.38);
    final headerBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.recessedSurfaceOn(
            theme.bgCanvas,
            lightDepth: 0.045,
            darkDepth: 0.38,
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
            border: Border(bottom: BorderSide(color: headerRule)),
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
            decoration: _hoveredRow == r ? hoverDec : null,
            children: [
              for (var col = 0; col < colCount; col++)
                MouseRegion(
                  onEnter: (_) => _setHoveredRow(r),
                  onExit: (_) => _clearHoveredRow(r),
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

  static final RegExp _kNumericMetric = RegExp(
    r'^[<>=\+\-\u00B1~$\u20AC\u00A3]?\s*[0-9][0-9,\._:/\s%a-zA-Z]*$',
  );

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
