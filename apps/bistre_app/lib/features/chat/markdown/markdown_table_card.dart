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
import 'markdown_code_card.dart';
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

/// Framed GFM table card with cached fixed column widths and CSV/Markdown copy controls.
class MarkdownTableCard extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final colCount = block.header.length;
    if (colCount == 0) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final headerStyle = BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    );
    final cellStyle = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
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
    final cardBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;

    return buildMarkdownCardFrame(
      theme,
      surfaceColor: cardBg,
      children: [
        _buildHeaderBar(theme, l10n, cardBg),
        const FolioDivider(),
        FocusableHorizontalScroller(
          fadeColor: cardBg,
          borderRadius: BistreRadius.surface,
          child: _buildTable(
            context,
            theme,
            l10n,
            columnWidths: columnWidths,
            headerStyle: headerStyle,
            cellStyle: cellStyle,
            textScale: textScale,
            maxCellWidth: maxCellWidth,
          ),
        ),
      ],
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
    final colCount = block.header.length;
    final colWidths = MarkdownTableColumnCache.resolve(
      block,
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
    final rows = block.rows.length;
    final cols = block.header.length;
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

  Widget _buildHeaderBar(
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    Color cardBg,
  ) => buildArtifactHeaderStrip(
    theme,
    sheetSurface: cardBg,
    icon: BistreUiIcon.tableGrid,
    label: InkText.caption(
      _headerMetadata(l10n),
      color: theme.inkSecondary,
      singleLine: true,
      tabularFigures: true,
    ),
    actions: [
      BistreCopyIconButton(
        icon: BistreUiIcon.exportIcon,
        dimension: 26,
        color: theme.inkSecondary,
        copiedColor: theme.statusOk,
        deferChrome: true,
        semanticsLabel: l10n?.t(L10nKey.chatTableCopyCsv) ?? 'Copy CSV',
        copiedSemanticsLabel: l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
        onCopy: () => onCopyCode(block.csv),
      ),
      BistreCopyIconButton(
        dimension: 26,
        color: theme.inkSecondary,
        copiedColor: theme.statusOk,
        deferChrome: true,
        semanticsLabel: l10n?.t(L10nKey.chatTableCopyMd) ?? 'Copy Markdown',
        copiedSemanticsLabel: l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
        onCopy: () => onCopyCode(block.markdown),
      ),
    ],
  );

  Widget _buildTable(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
    required Map<int, TableColumnWidth> columnWidths,
    required TextStyle headerStyle,
    required TextStyle cellStyle,
    required double textScale,
    required double maxCellWidth,
  }) {
    final colCount = block.header.length;
    final rowRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final headerRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderControl.withValues(alpha: theme.isDark ? 0.42 : 0.36);
    final headerBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.38 : 0.32);
    final altRowDec = theme.reducedEffects
        ? null
        : BoxDecoration(
            color: theme.bgSurface.withValues(
              alpha: theme.isDark ? 0.10 : 0.12,
            ),
          );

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
                  block.header[col],
                  headerStyle,
                  col,
                  maxCellWidth: maxCellWidth,
                  isHeader: true,
                ),
              ),
          ],
        ),
        for (var r = 0; r < block.rows.length; r++)
          TableRow(
            decoration: r.isOdd ? altRowDec : null,
            children: [
              for (var col = 0; col < colCount; col++)
                Semantics(
                  container: true,
                  label: block.header[col].plain.isEmpty
                      ? null
                      : block.header[col].plain,
                  child: _buildCell(
                    context,
                    theme,
                    l10n,
                    col < block.rows[r].length
                        ? block.rows[r][col]
                        : const DisplayTableCell(
                            runs: <DisplayRun>[],
                            plain: '',
                          ),
                    cellStyle,
                    col,
                    maxCellWidth: maxCellWidth,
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
    required double maxCellWidth,
    bool isHeader = false,
  }) => BistreSpacing.xy(16, isHeader ? 10 : 11).pad(
    buildMarkdownRunRichText(
      context,
      theme,
      l10n,
      cell.runs,
      style,
      renderMath: renderMath,
      onOpenLink: onOpenLink,
      dir: cell.dir,
      textAlign: col < block.alignments.length
          ? block.alignments[col]
          : TextAlign.start,
    ).constrain(maxWidth: maxCellWidth),
  );
}
