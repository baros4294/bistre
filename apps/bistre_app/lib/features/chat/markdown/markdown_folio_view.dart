import 'dart:async' show unawaited;
import 'dart:collection' show LinkedHashMap;

import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../feed/search_highlight_spans.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../timeline/tool_timeline_view.dart' show ToolDiffViewer;
import 'markdown_code_card.dart';
import 'math_folio_view.dart';
import 'mermaid_canvas_view.dart';
import 'streaming_markdown_tracker.dart';

export 'code_syntax_highlighter.dart' show highlightCodeSpans;
export 'markdown_code_card.dart' show kCodeChunkLines;

final class _CachedDisplayFrame {
  const _CachedDisplayFrame(this.frame, this.estimatedBytes);
  final DisplayFrame frame;
  final int estimatedBytes;
}

/// Thin pure-`widgets.dart` Markdown renderer consuming Rust-projected [DisplayFrame]
/// and incremental [DisplayFrameDelta] primitives (`bistre_protocol::display_frame`).
class MarkdownFolioView extends StatefulWidget {
  const MarkdownFolioView({
    super.key,
    required this.markdown,
    required this.onCopyCode,
    this.onSaveCode,
    this.onOpenLink,
    this.renderMath = true,
    this.foldCodeBlocks = false,
    this.compact = false,
    this.isStreaming = false,
    this.streamRope,
    this.streamId,
    this.streamVersion = 0,
  });

  final String markdown;
  final ValueChanged<String> onCopyCode;
  final void Function(String code, String language)? onSaveCode;
  final ValueChanged<String>? onOpenLink;
  final bool renderMath;
  final bool foldCodeBlocks;
  final bool compact;
  final bool isStreaming;
  final LiveTextRope? streamRope;
  final Object? streamId;
  final int streamVersion;

  static const int _kMaxCacheEntries = 32;
  static const int kMaxCacheBytes = 512 * 1024;
  static const double _kTableCellHorizontalPad = 32.0;
  static final LinkedHashMap<String, _CachedDisplayFrame> _frameCache =
      LinkedHashMap<String, _CachedDisplayFrame>();
  static final LinkedHashMap<
    (TableDisplayBlock, double, double, String),
    List<double>
  >
  _tableColumnWidthCache =
      LinkedHashMap<
        (TableDisplayBlock, double, double, String),
        List<double>
      >();
  static int _frameCacheBytes = 0;

  static void clearParseCache() {
    _frameCache.clear();
    _tableColumnWidthCache.clear();
    _frameCacheBytes = 0;
  }

  /// Evicts cached Markdown display frames and table metrics on idle/lifecycle transitions.
  static void evictForIdle() => clearParseCache();

  static List<double> _resolveTableColumnWidths(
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
    final cached = _tableColumnWidthCache.remove(key);
    if (cached != null) {
      _tableColumnWidthCache[key] = cached;
      return cached;
    }
    final colCount = block.header.length;
    final maxColWidth = maxCellWidth + _kTableCellHorizontalPad;
    final painter = TextPainter(
      textDirection: textDirection,
      textScaler: TextScaler.linear(textScale),
      maxLines: 1,
    );
    final widths = List<double>.filled(colCount, _kTableCellHorizontalPad);
    try {
      for (var col = 0; col < colCount; col++) {
        var best = _measureSingleLine(
          painter,
          block.header[col].plain,
          headerStyle,
        );
        String? longestA, longestB;
        for (final row in block.rows) {
          if (col >= row.length) continue;
          final text = row[col].plain;
          if (longestA == null || text.length > longestA.length) {
            longestB = longestA;
            longestA = text;
          } else if (longestB == null || text.length > longestB.length) {
            longestB = text;
          }
        }
        for (final sample in [?longestA, ?longestB]) {
          final w = _measureSingleLine(painter, sample, cellStyle);
          if (w > best) best = w;
        }
        widths[col] = (best + _kTableCellHorizontalPad).clamp(
          _kTableCellHorizontalPad,
          maxColWidth,
        );
      }
    } finally {
      painter.dispose();
    }
    if (_tableColumnWidthCache.length >= _kMaxCacheEntries) {
      _tableColumnWidthCache.remove(_tableColumnWidthCache.keys.first);
    }
    _tableColumnWidthCache[key] = widths;
    return widths;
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

  @visibleForTesting
  static int get debugParseCacheEntries => _frameCache.length;

  @visibleForTesting
  static int get debugParseCacheBytes => _frameCacheBytes;

  @visibleForTesting
  static int get debugTableWidthCacheEntries => _tableColumnWidthCache.length;

  @visibleForTesting
  static void debugClearParseCache() => clearParseCache();

  @visibleForTesting
  static List<DisplayBlock> parseBlocks(
    String source, {
    bool cacheResult = true,
  }) => _resolveFrame(source, cacheResult: cacheResult).blocks;

  static DisplayFrame _resolveFrame(String source, {bool cacheResult = true}) {
    if (source.isEmpty) return DisplayFrame.empty;
    if (cacheResult) {
      final cached = _frameCache.remove(source);
      if (cached != null) {
        _frameCache[source] = cached;
        return cached.frame;
      }
    }
    final frame = projectDisplayFrame(source);
    if (cacheResult && source.length <= 32768) {
      final entryBytes = _estimateDisplayFrameBytes(source, frame);
      if (entryBytes <= kMaxCacheBytes) {
        while (_frameCache.isNotEmpty &&
            (_frameCache.length >= _kMaxCacheEntries ||
                _frameCacheBytes + entryBytes > kMaxCacheBytes)) {
          final evicted = _frameCache.remove(_frameCache.keys.first);
          if (evicted != null) {
            _frameCacheBytes -= evicted.estimatedBytes;
          }
        }
        _frameCache[source] = _CachedDisplayFrame(frame, entryBytes);
        _frameCacheBytes += entryBytes;
      }
    }
    return frame;
  }

  static int _estimateDisplayFrameBytes(String source, DisplayFrame frame) =>
      source.length * 2 + 64 + _estimateBlocksBytes(frame.blocks);

  static int _estimateBlocksBytes(List<DisplayBlock> blocks) {
    var total = 24;
    for (final block in blocks) {
      total += _estimateBlockBytes(block);
    }
    return total;
  }

  static int _estimateRunsBytes(List<DisplayRun> runs) {
    var total = 16;
    for (final r in runs) {
      total +=
          48 +
          (r.kind.length +
                  r.text.length +
                  (r.url?.length ?? 0) +
                  (r.title?.length ?? 0)) *
              2;
    }
    return total;
  }

  static int _estimateDiffBytes(DiffDisplayFrame diff) {
    var total = 64 + (diff.lineRange?.length ?? 0) * 2;
    for (final line in diff.lines) {
      total += 32 + (line.kind.length + line.text.length) * 2;
    }
    for (final row in diff.splitRows) {
      total +=
          48 +
          ((row.left?.length ?? 0) +
                  (row.right?.length ?? 0) +
                  row.leftKind.length +
                  row.rightKind.length) *
              2;
    }
    return total;
  }

  static int _estimateBlockBytes(DisplayBlock block) {
    final idBytes = block.id.length * 2;
    return switch (block) {
      HeadingDisplayBlock(:final plain, :final runs) =>
        64 + idBytes + plain.length * 2 + _estimateRunsBytes(runs),
      ParagraphDisplayBlock(:final plain, :final runs) =>
        64 + idBytes + plain.length * 2 + _estimateRunsBytes(runs),
      CodeDisplayBlock(:final language, :final code) =>
        80 + idBytes + (language.length + code.length) * 2,
      DiffDisplayBlock(:final frame) =>
        64 + idBytes + _estimateDiffBytes(frame),
      MermaidDisplayBlock(:final source) => 48 + idBytes + source.length * 2,
      SvgDisplayBlock(:final source) => 48 + idBytes + source.length * 2,
      LatexDisplayBlock(:final expression) =>
        48 + idBytes + expression.length * 2,
      BlockQuoteDisplayBlock(:final callout, :final blocks) =>
        64 +
            idBytes +
            (callout?.length ?? 0) * 2 +
            _estimateBlocksBytes(blocks),
      DetailsDisplayBlock(:final summary, :final blocks) =>
        64 + idBytes + summary.length * 2 + _estimateBlocksBytes(blocks),
      ListDisplayBlock(:final items) =>
        64 +
            idBytes +
            items.fold<int>(
              0,
              (acc, item) => acc + 32 + _estimateBlocksBytes(item.blocks),
            ),
      TableDisplayBlock(
        :final header,
        :final rows,
        :final csv,
        :final markdown,
      ) =>
        96 +
            idBytes +
            (csv.length + markdown.length) * 2 +
            _estimateTableCellsBytes(header) +
            rows.fold<int>(
              0,
              (acc, row) => acc + 16 + _estimateTableCellsBytes(row),
            ),
      DividerDisplayBlock() => 32 + idBytes,
    };
  }

  static int _estimateTableCellsBytes(List<DisplayTableCell> cells) {
    var total = 16;
    for (final c in cells) {
      total += 48 + c.plain.length * 2 + _estimateRunsBytes(c.runs);
    }
    return total;
  }

  @override
  State<MarkdownFolioView> createState() => _MarkdownFolioViewState();
}

class _MarkdownFolioViewState extends State<MarkdownFolioView> {
  final StreamingMarkdownTracker _tracker = StreamingMarkdownTracker();
  final List<Widget> _committedWidgets = <Widget>[];
  int _builtCommittedCount = 0;
  Object? _committedVisualKey;

  @override
  void dispose() {
    _tracker.dispose();
    super.dispose();
  }

  void _openLink(String url) {
    final opener = widget.onOpenLink;
    if (opener != null) {
      opener(url);
      return;
    }
    unawaited(BistreDesktopHost.openWebLink(url));
  }

  void _clearStreamingState() {
    if (_builtCommittedCount == 0 && _tracker.isEmpty) return;
    _tracker.reset();
    _committedWidgets.clear();
    _builtCommittedCount = 0;
    _committedVisualKey = null;
  }

  Widget _buildRopeCodeCard(CodeDisplayBlock block, {Key? key}) =>
      RepaintBoundary(
        key: key,
        child: Semantics(
          container: true,
          child: FencedCodeCard(
            language: block.language,
            code: '',
            sourceRope: widget.streamRope,
            sourceBuffer: widget.streamRope == null ? widget.markdown : null,
            codeStart: block.codeStartUtf16,
            codeEnd: block.codeEndUtf16,
            onCopyCode: widget.onCopyCode,
            onSave: widget.onSaveCode,
            startFolded: widget.foldCodeBlocks,
            isOpen: block.isOpen,
          ),
        ),
      );

  Widget? _buildStreamingBlock(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block,
    TextStyle baseStyle, {
    required double gap,
    required Key key,
  }) {
    if (block is CodeDisplayBlock) {
      return block.isRopeBacked
          ? _buildRopeCodeCard(block, key: key)
          : RepaintBoundary(
              key: key,
              child: Semantics(
                container: true,
                child: FencedCodeCard(
                  language: block.language,
                  code: block.code,
                  onCopyCode: widget.onCopyCode,
                  onSave: widget.onSaveCode,
                  startFolded: widget.foldCodeBlocks,
                  isOpen: block.isOpen,
                ),
              ),
            );
    }
    final w = _buildBlock(context, theme, l10n, block, baseStyle, gap: gap);
    return w == null
        ? null
        : RepaintBoundary(
            key: key,
            child: Semantics(container: true, child: w),
          );
  }

  Widget _buildStreamingBody(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    TextStyle baseStyle,
    double gap,
  ) {
    final didReset = _tracker.sync(
      streamId: widget.streamId,
      rope: widget.streamRope,
      markdown: widget.markdown,
    );
    if (_tracker.isEmpty) return const SizedBox.shrink();
    final contentDir = _tracker.contentDir ?? Directionality.of(context);
    return RepaintBoundary(
      child: Directionality(
        textDirection: contentDir,
        child: Builder(
          builder: (innerContext) {
            final hasSearch =
                SearchHighlightScope.maybeOf(innerContext) != null;
            final visualKey = (
              theme,
              l10n?.activeLocale,
              widget.compact,
              widget.renderMath,
              widget.foldCodeBlocks,
              contentDir,
              widget.onSaveCode != null,
            );
            final committedCount = _tracker.committedCount;
            if (didReset ||
                hasSearch ||
                _committedVisualKey != visualKey ||
                committedCount < _builtCommittedCount) {
              _committedWidgets.clear();
              _builtCommittedCount = 0;
              _committedVisualKey = hasSearch ? null : visualKey;
            }
            final blocks = _tracker.blocks;
            for (var i = _builtCommittedCount; i < committedCount; i++) {
              final block = blocks[i];
              final blockKey = ValueKey<String>(
                'streaming_block:$i:${block.runtimeType}',
              );
              final w = _buildStreamingBlock(
                innerContext,
                theme,
                l10n,
                block,
                baseStyle,
                gap: gap,
                key: blockKey,
              );
              if (w == null) continue;
              if (_committedWidgets.isNotEmpty) {
                _committedWidgets.add(
                  SizedBox(key: ValueKey<String>('gap:$i'), height: gap),
                );
              }
              _committedWidgets.add(w);
            }
            _builtCommittedCount = committedCount;

            final children = List<Widget>.of(_committedWidgets);
            for (var i = committedCount; i < blocks.length; i++) {
              final block = blocks[i];
              final blockKey = ValueKey<String>(
                'streaming_block:$i:${block.runtimeType}',
              );
              final w = _buildStreamingBlock(
                innerContext,
                theme,
                l10n,
                block,
                baseStyle,
                gap: gap,
                key: blockKey,
              );
              if (w == null) continue;
              if (children.isNotEmpty) {
                children.add(
                  SizedBox(key: ValueKey<String>('gap:$i'), height: gap),
                );
              }
              children.add(w);
            }

            return LineSelection(
              key: ValueKey<String?>(l10n?.activeLocale),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: children,
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final baseStyle = widget.compact
        ? BistreTypography.bodyCompact(
            theme.inkSecondary,
            config: theme.typography,
          )
        : BistreTypography.bodyProse(
            theme.inkPrimary,
            config: theme.typography,
          );
    final gap = widget.compact ? 6.0 : 12.0;
    if (widget.isStreaming) {
      return _buildStreamingBody(context, theme, l10n, baseStyle, gap);
    }
    _clearStreamingState();
    final rawSource = widget.streamRope?.sliceFrom(0) ?? widget.markdown;
    if (rawSource.trim().isEmpty) return const SizedBox.shrink();

    final frame = MarkdownFolioView._resolveFrame(rawSource);
    if (frame.blocks.isEmpty) return const SizedBox.shrink();

    final contentDir = frame.contentDir ?? Directionality.of(context);
    return Directionality(
      textDirection: contentDir,
      child: Builder(
        builder: (innerContext) {
          final children = _buildBlockList(
            innerContext,
            theme,
            l10n,
            frame.blocks,
            baseStyle,
            gap: gap,
          );
          return LineSelection(
            key: ValueKey<String?>(l10n?.activeLocale),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: children,
            ),
          );
        },
      ),
    );
  }

  List<Widget> _buildBlockList(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    List<DisplayBlock> blocks,
    TextStyle baseStyle, {
    required double gap,
  }) {
    final children = <Widget>[];
    for (final block in blocks) {
      final rendered = _buildBlock(
        context,
        theme,
        l10n,
        block,
        baseStyle,
        gap: gap,
      );
      if (rendered != null) {
        if (children.isNotEmpty) children.add(SizedBox(height: gap));
        children.add(rendered);
      }
    }
    return children;
  }

  Widget? _buildBlock(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block,
    TextStyle baseStyle, {
    required double gap,
  }) => switch (block) {
    HeadingDisplayBlock(:final level, :final runs, :final dir) => Semantics(
      header: true,
      child: Padding(
        padding: EdgeInsetsDirectional.only(top: level <= 2 ? 10 : 5),
        child: _buildRunRichText(
          context,
          theme,
          l10n,
          runs,
          _headingStyle(theme, level),
          dir: dir,
        ),
      ),
    ),
    ParagraphDisplayBlock(:final runs, :final dir) =>
      runs.isEmpty
          ? null
          : _buildRunRichText(context, theme, l10n, runs, baseStyle, dir: dir),
    CodeDisplayBlock() when block.isRopeBacked => _buildRopeCodeCard(block),
    CodeDisplayBlock(:final language, :final code, :final isOpen) =>
      RepaintBoundary(
        child: FencedCodeCard(
          language: language,
          code: code,
          onCopyCode: widget.onCopyCode,
          onSave: widget.onSaveCode,
          startFolded: widget.foldCodeBlocks,
          isOpen: isOpen,
        ),
      ),
    DiffDisplayBlock(:final id, :final frame) => ToolDiffViewer(
      diffText: frame.lines.map((l) => l.text).join('\n'),
      callId: id,
    ),
    MermaidDisplayBlock(:final source) => MermaidCanvasView(
      source: source,
      onCopySource: widget.onCopyCode,
    ),
    SvgDisplayBlock(:final source) => FencedCodeCard(
      language: 'svg',
      code: source,
      onCopyCode: widget.onCopyCode,
      onSave: widget.onSaveCode,
    ),
    LatexDisplayBlock(:final expression) =>
      widget.renderMath
          ? MathFolioView(latex: expression, onCopyLatex: widget.onCopyCode)
          : FencedCodeCard(
              language: 'tex',
              code: expression,
              onCopyCode: widget.onCopyCode,
            ),
    BlockQuoteDisplayBlock(:final callout, :final blocks) => _buildBlockQuote(
      context,
      theme,
      l10n,
      callout,
      blocks,
      baseStyle,
      gap: gap,
    ),
    DetailsDisplayBlock(:final summary, :final blocks) => _MdDetailsBlock(
      summary: summary,
      baseStyle: baseStyle,
      bodyBuilder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: _buildBlockList(
          ctx,
          theme,
          l10n,
          blocks,
          baseStyle,
          gap: gap,
        ),
      ),
    ),
    ListDisplayBlock(:final ordered, :final start, :final items) => _buildList(
      context,
      theme,
      l10n,
      ordered: ordered,
      start: start,
      items: items,
      baseStyle: baseStyle,
      gap: gap,
    ),
    TableDisplayBlock() => _buildTable(context, theme, l10n, block),
    DividerDisplayBlock() => const Padding(
      padding: EdgeInsetsDirectional.symmetric(vertical: 4),
      child: FolioDivider(),
    ),
  };

  Widget _buildBlockQuote(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    String? callout,
    List<DisplayBlock> blocks,
    TextStyle baseStyle, {
    required double gap,
  }) {
    final calloutKey = switch (callout) {
      'note' => L10nKey.chatCalloutNote,
      'tip' => L10nKey.chatCalloutTip,
      'important' => L10nKey.chatCalloutImportant,
      'warning' => L10nKey.chatCalloutWarning,
      'caution' => L10nKey.chatCalloutCaution,
      _ => null,
    };
    final quoteStyle = baseStyle.copyWith(color: theme.inkSecondary);
    final accent = switch (calloutKey) {
      L10nKey.chatCalloutWarning => theme.statusWarn,
      L10nKey.chatCalloutCaution => theme.statusErr,
      _ => theme.accentBrass,
    };
    final quoteFill = calloutKey != null
        ? accent.withValues(alpha: theme.isDark ? 0.11 : 0.065)
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.52 : 0.62);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: quoteFill,
        border: BorderDirectional(start: BorderSide(color: accent, width: 3)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            if (calloutKey != null)
              InkText.label(
                l10n?.t(calloutKey) ?? calloutKey.key,
                color: accent,
              ),
            for (final child in blocks)
              if (_buildBlock(context, theme, l10n, child, quoteStyle, gap: gap)
                  case final w?)
                w,
          ],
        ),
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
    required bool ordered,
    required int start,
    required List<DisplayListItem> items,
    required TextStyle baseStyle,
    required double gap,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: 5,
    children: [
      for (var i = 0; i < items.length; i++)
        _buildListItem(
          context,
          theme,
          l10n,
          items[i],
          baseStyle,
          marker: _listMarker(ordered, start + i, items[i].checked),
          gap: gap,
        ),
    ],
  );

  String _listMarker(bool ordered, int number, bool? checked) {
    if (checked != null) return checked ? '[x]' : '[ ]';
    return ordered ? '$number.' : '\u2022';
  }

  Widget _buildListItem(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayListItem item,
    TextStyle baseStyle, {
    required String marker,
    required double gap,
  }) {
    final markerWidget = Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: Text(marker, style: baseStyle.copyWith(color: theme.inkMuted)),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (item.checked case final checked?)
          Semantics(checked: checked, child: markerWidget)
        else
          markerWidget,
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              for (final child in item.blocks)
                if (_buildBlock(
                      context,
                      theme,
                      l10n,
                      child,
                      baseStyle,
                      gap: gap,
                    )
                    case final w?)
                  w,
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTable(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    TableDisplayBlock block,
  ) {
    final colCount = block.header.length;
    if (colCount == 0) return const SizedBox.shrink();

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
    final colWidths = MarkdownFolioView._resolveTableColumnWidths(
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
    final columnWidths = <int, TableColumnWidth>{
      for (var col = 0; col < colCount; col++)
        col: FixedColumnWidth(
          colWidths[col] < equalShare ? equalShare : colWidths[col],
        ),
    };
    final cardBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;
    final rowRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final headerRule = theme.reducedEffects
        ? theme.borderControl
        : theme.borderControl.withValues(alpha: theme.isDark ? 0.50 : 0.42);
    final headerBg = theme.reducedEffects
        ? theme.bgSurface
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.45);
    final altRowDec = theme.reducedEffects
        ? null
        : BoxDecoration(
            color: theme.bgSurface.withValues(
              alpha: theme.isDark ? 0.16 : 0.18,
            ),
          );

    Widget cellWidget(
      DisplayTableCell cell,
      TextStyle style,
      int col, {
      bool isHeader = false,
    }) => BistreSpacing.xy(16, isHeader ? 9 : 10).pad(
      _buildRunRichText(
        context,
        theme,
        l10n,
        cell.runs,
        style,
        dir: cell.dir,
        textAlign: col < block.alignments.length
            ? block.alignments[col]
            : TextAlign.start,
      ).constrain(maxWidth: maxCellWidth),
    );

    return buildMarkdownCardFrame(
      theme,
      children: [
        SelectionContainer.disabled(
          child: bistrePanel(
            theme.bgSurface,
            padding: BistreSpacing.steb(12, 5, 8, 5),
            child: bistreRow([
              const BistreIcon.accent(BistreUiIcon.tableGrid, size: 13),
              const Spacer(),
              BistreCopyIconButton(
                icon: BistreUiIcon.exportIcon,
                semanticsLabel: l10n?.t(L10nKey.chatTableCopyCsv) ?? 'Copy CSV',
                copiedSemanticsLabel:
                    l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
                onCopy: () => widget.onCopyCode(block.csv),
              ),
              BistreCopyIconButton(
                semanticsLabel:
                    l10n?.t(L10nKey.chatTableCopyMd) ?? 'Copy Markdown',
                copiedSemanticsLabel:
                    l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
                onCopy: () => widget.onCopyCode(block.markdown),
              ),
            ], max: true),
          ),
        ),
        const FolioDivider(),
        FocusableHorizontalScroller(
          fadeColor: cardBg,
          borderRadius: BistreRadius.card,
          child: Table(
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
                      child: cellWidget(
                        block.header[col],
                        headerStyle,
                        col,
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
                        child: cellWidget(
                          col < block.rows[r].length
                              ? block.rows[r][col]
                              : const DisplayTableCell(
                                  runs: <DisplayRun>[],
                                  plain: '',
                                ),
                          cellStyle,
                          col,
                        ),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildRunRichText(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    List<DisplayRun> runs,
    TextStyle baseStyle, {
    TextDirection? dir,
    TextAlign textAlign = TextAlign.start,
  }) {
    final highlightCursor = SearchHighlightScope.maybeOf(context);
    final spans = _buildRunSpans(theme, l10n, runs, baseStyle, highlightCursor);
    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      textAlign: textAlign,
      textDirection: dir ?? Directionality.of(context),
      locale: l10n == null ? null : Locale(l10n.activeLocale),
    );
  }

  String _isolate(BistreLocalizationController? l10n, String text) =>
      l10n?.isolate(text) ?? '\u2068$text\u2069';

  String _isolateLtr(BistreLocalizationController? l10n, String text) =>
      l10n?.isolateLtr(text) ?? bidiIsolateLtr(text);

  TextStyle _applyRunStyle(TextStyle base, DisplayRun run) {
    if (run.style == 0) return base;
    return base.copyWith(
      fontWeight: run.isBold ? FontWeight.w600 : base.fontWeight,
      fontStyle: run.isItalic ? FontStyle.italic : base.fontStyle,
      decoration: run.isStrike ? TextDecoration.lineThrough : base.decoration,
    );
  }

  InlineSpan _buildLinkSpan({
    required String url,
    required String semanticsLabel,
    required TextStyle linkStyle,
    required List<InlineSpan> childSpans,
  }) => WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: PressableArea(
      link: true,
      label: semanticsLabel,
      excludeSemantics: true,
      borderRadius: BistreRadius.tiny,
      onPressed: () => _openLink(url),
      child: Text.rich(TextSpan(style: linkStyle, children: childSpans)),
    ),
  );

  List<InlineSpan> _buildRunSpans(
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    List<DisplayRun> runs,
    TextStyle baseStyle,
    SearchHighlightCursor? highlightCursor,
  ) {
    final spans = <InlineSpan>[];
    final isRtl = l10n?.textDirection == TextDirection.rtl;
    for (final run in runs) {
      final style = _applyRunStyle(baseStyle, run);
      switch (run.kind) {
        case 'text':
          _appendTextOrHighlight(
            spans,
            run.text,
            style,
            theme,
            highlightCursor,
          );
        case 'code':
          final codeStyle = BistreTypography.codeBlock(
            theme.inkPrimary,
            config: theme.typography,
          ).copyWith(backgroundColor: theme.bgSurface);
          spans.add(
            TextSpan(
              text: ' ${_isolateLtr(l10n, run.text)} ',
              style: codeStyle,
            ),
          );
        case 'latex':
          if (widget.renderMath) {
            unawaited(MathFontGate.ensureLoaded());
            spans.add(
              TextSpan(
                text: MathFolioView.renderInlineUnicode(run.text),
                semanticsLabel: l10n == null
                    ? null
                    : MathFolioView.renderInlineSpoken(run.text, l10n),
                style: style.copyWith(fontFamily: MathFontGate.family),
              ),
            );
          } else {
            spans.add(TextSpan(text: '\$${run.text}\$', style: style));
          }
        case 'link':
          final url = run.url ?? run.text;
          final linkStyle = style.copyWith(
            color: theme.accentBrass,
            decoration: TextDecoration.underline,
            decorationColor: theme.accentBrass,
          );
          final isUrlLabel =
              run.text.startsWith('http://') || run.text.startsWith('https://');
          final label = isUrlLabel
              ? _isolateLtr(l10n, run.text)
              : (isRtl ? _isolate(l10n, run.text) : run.text);
          final childSpans = <InlineSpan>[];
          _appendTextOrHighlight(
            childSpans,
            label,
            linkStyle,
            theme,
            highlightCursor,
          );
          spans.add(
            _buildLinkSpan(
              url: url,
              semanticsLabel: run.text.trim().isNotEmpty ? run.text : url,
              linkStyle: linkStyle,
              childSpans: childSpans,
            ),
          );
        case 'image':
          final alt = run.text.trim();
          final url = (run.url ?? '').trim();
          final label = alt.isNotEmpty
              ? _isolate(l10n, alt)
              : _isolateLtr(l10n, url);
          final imgStyle = style.copyWith(color: theme.inkMuted);
          spans.add(
            _buildLinkSpan(
              url: url,
              semanticsLabel: alt.isNotEmpty ? alt : url,
              linkStyle: imgStyle,
              childSpans: [TextSpan(text: '[$label]', style: imgStyle)],
            ),
          );
        case 'soft_break':
          spans.add(TextSpan(text: ' ', style: style));
        case 'hard_break':
          spans.add(TextSpan(text: '\n', style: style));
      }
    }
    return spans;
  }

  void _appendTextOrHighlight(
    List<InlineSpan> spans,
    String text,
    TextStyle style,
    BistreThemeData theme,
    SearchHighlightCursor? highlightCursor,
  ) {
    if (highlightCursor != null) {
      final ranges = findSearchMatchRanges(text, highlightCursor.spec.query);
      final startOccurrence = highlightCursor.claim(ranges.length);
      final split = splitHighlightedTextSpans(
        text,
        style,
        theme,
        highlightCursor.spec,
        startOccurrence: startOccurrence,
        precomputedRanges: ranges,
      );
      spans.addAll(split.spans);
    } else {
      spans.add(TextSpan(text: text, style: style));
    }
  }

  TextStyle _headingStyle(BistreThemeData theme, int level) => switch (level) {
    1 => BistreTypography.titleLarge(
      theme.inkPrimary,
      config: theme.typography,
    ),
    2 => BistreTypography.titleMedium(
      theme.inkPrimary,
      config: theme.typography,
    ),
    _ => BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    ),
  };
}

class _MdDetailsBlock extends StatefulWidget {
  const _MdDetailsBlock({
    required this.summary,
    required this.baseStyle,
    required this.bodyBuilder,
  });

  final String summary;
  final TextStyle baseStyle;
  final WidgetBuilder bodyBuilder;

  @override
  State<_MdDetailsBlock> createState() => _MdDetailsBlockState();
}

class _MdDetailsBlockState extends State<_MdDetailsBlock> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final summary = widget.summary.isEmpty
        ? (l10n?.t(L10nKey.chatDetailsDefaultSummary) ??
              L10nKey.chatDetailsDefaultSummary.key)
        : widget.summary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        PressableArea(
          label: summary,
          expanded: _open,
          onPressed: () => setState(() => _open = !_open),
          child: bistreRow(
            [
              (_open ? BistreUiIcon.chevronDown : BistreUiIcon.chevronEnd)
                  .glyph(12, theme.inkMuted),
              Text(
                summary,
                style: widget.baseStyle.copyWith(fontWeight: FontWeight.w600),
              ).exp,
            ],
            spacing: 6,
            max: true,
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 18),
            child: widget.bodyBuilder(context),
          ),
      ],
    );
  }
}
