import 'dart:async' show unawaited;
import 'dart:collection' show LinkedHashMap;
import 'dart:convert' show jsonDecode;

import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/widgets.dart';

import '../../../bridge/api.dart' show parseMarkdownAstJsonOrNull;
import '../../../design/controls/bistre_action_row.dart';
import '../../../design/controls/focusable_horizontal_scroller.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../feed/content_direction.dart';
import '../feed/search_highlight_spans.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'markdown_code_card.dart';
import 'math_folio_view.dart';
import 'mermaid_canvas_view.dart';

export 'code_syntax_highlighter.dart' show highlightCodeSpans;
export 'markdown_code_card.dart' show kCodeChunkLines;

/// Thin pure-`widgets.dart` Markdown block renderer consuming the Rust `pulldown-cmark` AST
/// (`bistre_protocol::markdown_ast`) over direct `dart:ffi`, delegating Mermaid, SVG, and
/// LaTeX blocks to Bistre's Flutter renderers.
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

  static const int _kMaxCacheEntries = 128;
  static final LinkedHashMap<String, List<Map<String, Object?>>> _astCache =
      LinkedHashMap<String, List<Map<String, Object?>>>();

  static void clearParseCache() => _astCache.clear();

  @visibleForTesting
  static int get debugParseCacheEntries => _astCache.length;

  @visibleForTesting
  static void debugClearParseCache() => _astCache.clear();

  @visibleForTesting
  static List<Map<String, Object?>> parseBlocks(String source) {
    if (source.isEmpty) return const <Map<String, Object?>>[];
    final cached = _astCache.remove(source);
    if (cached != null) {
      _astCache[source] = cached;
      return cached;
    }
    final blocks = _parseFromRust(source);
    if (source.length <= 32768) {
      if (_astCache.length >= _kMaxCacheEntries) {
        _astCache.remove(_astCache.keys.first);
      }
      _astCache[source] = blocks;
    }
    return blocks;
  }

  static List<Map<String, Object?>> _parseFromRust(String source) {
    final rawJson = parseMarkdownAstJsonOrNull(source);
    if (rawJson != null) {
      try {
        final decoded = jsonDecode(rawJson);
        if (decoded is Map<String, Object?>) {
          final rawBlocks = decoded['blocks'];
          if (rawBlocks is List<Object?>) {
            return rawBlocks.whereType<Map<String, Object?>>().toList(
              growable: false,
            );
          }
        }
      } on FormatException {
        // Fall through to safe single-paragraph fallback below.
      }
    }
    return <Map<String, Object?>>[
      <String, Object?>{
        'kind': 'paragraph',
        'inlines': <Map<String, Object?>>[
          <String, Object?>{'kind': 'text', 'text': source},
        ],
      },
    ];
  }

  @override
  State<MarkdownFolioView> createState() => _MarkdownFolioViewState();
}

class _MarkdownFolioViewState extends State<MarkdownFolioView> {
  final List<TapGestureRecognizer> _recognizers = <TapGestureRecognizer>[];

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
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

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final source = widget.streamRope?.toString() ?? widget.markdown;
    if (source.trim().isEmpty) return const SizedBox.shrink();

    final theme = BistreTheme.of(context);
    final blocks = MarkdownFolioView.parseBlocks(source);
    if (blocks.isEmpty) return const SizedBox.shrink();

    final baseStyle = widget.compact
        ? BistreTypography.bodyCompact(
            theme.inkSecondary,
            config: theme.typography,
          )
        : BistreTypography.bodyProse(
            theme.inkPrimary,
            config: theme.typography,
          );
    final gap = widget.compact ? 6.0 : 10.0;
    final children = <Widget>[];
    for (var i = 0; i < blocks.length; i++) {
      final rendered = _buildBlock(context, theme, blocks[i], baseStyle);
      if (rendered != null) {
        if (children.isNotEmpty) children.add(SizedBox(height: gap));
        children.add(rendered);
      }
    }
    return LineSelection(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }

  Widget? _buildBlock(
    BuildContext context,
    BistreThemeData theme,
    Map<String, Object?> block,
    TextStyle baseStyle,
  ) {
    final kind = block['kind'] as String? ?? '';
    switch (kind) {
      case 'heading':
        final level = (block['level'] as num?)?.toInt().clamp(1, 6) ?? 1;
        final inlines = _asMaps(block['inlines']);
        final style = _headingStyle(theme, level);
        return Padding(
          padding: EdgeInsetsDirectional.only(top: level <= 2 ? 6 : 2),
          child: _buildInlineRichText(context, theme, inlines, style),
        );
      case 'paragraph':
        final inlines = _asMaps(block['inlines']);
        if (inlines.isEmpty) return null;
        return _buildInlineRichText(context, theme, inlines, baseStyle);
      case 'code_block':
        final language = (block['language'] as String? ?? '').trim();
        final code = block['code'] as String? ?? '';
        return FencedCodeCard(
          language: language,
          code: code,
          onCopyCode: widget.onCopyCode,
          onSave: widget.onSaveCode,
          startFolded: widget.foldCodeBlocks,
        );
      case 'mermaid_block':
        final source = block['source'] as String? ?? '';
        return MermaidCanvasView(
          source: source,
          onCopySource: widget.onCopyCode,
        );
      case 'svg_block':
        final source = block['source'] as String? ?? '';
        return FencedCodeCard(
          language: 'svg',
          code: source,
          onCopyCode: widget.onCopyCode,
          onSave: widget.onSaveCode,
        );
      case 'latex_block':
        final expr = block['expression'] as String? ?? '';
        if (!widget.renderMath) {
          return FencedCodeCard(
            language: 'tex',
            code: expr,
            onCopyCode: widget.onCopyCode,
          );
        }
        return MathFolioView(latex: expr, onCopyLatex: widget.onCopyCode);
      case 'block_quote':
        final inner = _asMaps(block['blocks']);
        final quoteStyle = baseStyle.copyWith(color: theme.inkSecondary);
        return DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: theme.accentBrass, width: 2.5),
            ),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.only(start: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              spacing: 6,
              children: [
                for (final child in inner)
                  if (_buildBlock(context, theme, child, quoteStyle)
                      case final w?)
                    w,
              ],
            ),
          ),
        );
      case 'list':
        return _buildList(context, theme, block, baseStyle);
      case 'table':
        return _buildTable(context, theme, block);
      case 'thematic_break':
        return const Padding(
          padding: EdgeInsetsDirectional.symmetric(vertical: 4),
          child: FolioDivider(),
        );
      default:
        return null;
    }
  }

  Widget _buildList(
    BuildContext context,
    BistreThemeData theme,
    Map<String, Object?> block,
    TextStyle baseStyle,
  ) {
    final ordered = block['ordered'] == true;
    final start = (block['start'] as num?)?.toInt() ?? 1;
    final items = _asMaps(block['items']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        for (var i = 0; i < items.length; i++)
          _buildListItem(
            context,
            theme,
            items[i],
            baseStyle,
            marker: _listMarker(ordered, start + i, items[i]['checked']),
          ),
      ],
    );
  }

  String _listMarker(bool ordered, int number, Object? checked) {
    if (checked is bool) return checked ? '[x]' : '[ ]';
    return ordered ? '$number.' : '\u2022';
  }

  Widget _buildListItem(
    BuildContext context,
    BistreThemeData theme,
    Map<String, Object?> item,
    TextStyle baseStyle, {
    required String marker,
  }) {
    final childBlocks = _asMaps(item['blocks']);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 8),
          child: Text(marker, style: baseStyle.copyWith(color: theme.inkMuted)),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              for (final child in childBlocks)
                if (_buildBlock(context, theme, child, baseStyle) case final w?)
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
    Map<String, Object?> block,
  ) {
    final l10n = BistreLocalizations.of(context);
    final rawAligns = block['alignments'] as List<Object?>? ?? const [];
    final alignments = [
      for (final a in rawAligns)
        switch (a) {
          'center' => TextAlign.center,
          'right' => TextAlign.end,
          _ => TextAlign.start,
        },
    ];
    final headerCells = [
      for (final cell in (block['header'] as List<Object?>? ?? const []))
        _asMaps(cell),
    ];
    final bodyRows = [
      for (final row in _asMaps(block['rows']))
        [
          for (final cell in (row['cells'] as List<Object?>? ?? const []))
            _asMaps(cell),
        ],
    ];
    final colCount = headerCells.length;
    if (colCount == 0) return const SizedBox.shrink();

    final headerStyle = BistreTypography.labelStrong(
      theme.inkPrimary,
      config: theme.typography,
    );
    final cellStyle = BistreTypography.bodyCompact(
      theme.inkPrimary,
      config: theme.typography,
    );
    final maxCellWidth =
        300.0 * MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final cardBg = theme.isDark ? theme.bgCanvas : theme.bgElevated;
    final altRowDec = BoxDecoration(
      color: theme.bgSurface.withValues(alpha: 0.25),
    );

    Widget cellWidget(
      List<Map<String, Object?>> inlines,
      TextStyle style,
      int col,
    ) => BistreSpacing.xy(14, 8).pad(
      _buildInlineRichText(
        context,
        theme,
        inlines,
        style,
        textAlign: col < alignments.length ? alignments[col] : TextAlign.start,
      ).constrain(maxWidth: maxCellWidth),
    );

    String cellPlain(List<Map<String, Object?>> inlines) {
      final buf = StringBuffer();
      _collectPlainInlines(inlines, buf);
      return buf.toString();
    }

    String buildCsv() {
      String esc(String s) =>
          s.contains(',') || s.contains('"') || s.contains('\n')
          ? '"${s.replaceAll('"', '""')}"'
          : s;
      final buf = StringBuffer()
        ..writeln(headerCells.map((c) => esc(cellPlain(c))).join(','));
      for (final row in bodyRows) {
        buf.writeln(row.map((c) => esc(cellPlain(c))).join(','));
      }
      return buf.toString().trimRight();
    }

    String buildMd() {
      String rowLine(List<List<Map<String, Object?>>> cells) =>
          '| ${cells.map((c) => cellPlain(c).replaceAll('|', r'\|')).join(' | ')} |';
      final sep = '| ${List.filled(colCount, '---').join(' | ')} |';
      final buf = StringBuffer()
        ..writeln(rowLine(headerCells))
        ..writeln(sep);
      for (final row in bodyRows) {
        buf.writeln(rowLine(row));
      }
      return buf.toString().trimRight();
    }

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
                semanticsLabel: l10n.t(L10nKey.chatTableCopyCsv),
                copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                onCopy: () => widget.onCopyCode(buildCsv()),
              ),
              BistreCopyIconButton(
                semanticsLabel: l10n.t(L10nKey.chatTableCopyMd),
                copiedSemanticsLabel: l10n.t(L10nKey.chatActionCopied),
                onCopy: () => widget.onCopyCode(buildMd()),
              ),
            ], max: true),
          ),
        ),
        const FolioDivider(),
        LayoutBuilder(
          builder: (_, c) => FocusableHorizontalScroller(
            fadeColor: cardBg,
            borderRadius: BistreRadius.card,
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(flex: 1.0),
              border: TableBorder.symmetric(
                inside: BorderSide(
                  color: theme.borderHairline.withValues(alpha: 0.65),
                ),
              ),
              children: [
                TableRow(
                  decoration: BoxDecoration(
                    color: theme.bgSurface.withValues(alpha: 0.60),
                  ),
                  children: [
                    for (var col = 0; col < colCount; col++)
                      Semantics(
                        header: true,
                        child: cellWidget(headerCells[col], headerStyle, col),
                      ),
                  ],
                ),
                for (var r = 0; r < bodyRows.length; r++)
                  TableRow(
                    decoration: r.isOdd ? altRowDec : null,
                    children: [
                      for (var col = 0; col < colCount; col++)
                        cellWidget(
                          col < bodyRows[r].length
                              ? bodyRows[r][col]
                              : const [],
                          cellStyle,
                          col,
                        ),
                    ],
                  ),
              ],
            ).constrain(minWidth: c.hasBoundedWidth ? c.maxWidth : 0.0),
          ),
        ),
      ],
    );
  }

  Widget _buildInlineRichText(
    BuildContext context,
    BistreThemeData theme,
    List<Map<String, Object?>> inlines,
    TextStyle baseStyle, {
    TextAlign textAlign = TextAlign.start,
  }) {
    final highlightCursor = SearchHighlightScope.maybeOf(context);
    final plainBuf = StringBuffer();
    _collectPlainInlines(inlines, plainBuf);
    final textDir =
        contentDirection(plainBuf.toString()) ?? Directionality.of(context);
    final spans = _buildInlineSpans(theme, inlines, baseStyle, highlightCursor);
    final reg = SelectionContainer.maybeOf(context);
    return RichText(
      text: TextSpan(style: baseStyle, children: spans),
      textAlign: textAlign,
      textDirection: textDir,
      textScaler: MediaQuery.textScalerOf(context),
      selectionRegistrar: reg,
      selectionColor: reg == null
          ? null
          : DefaultSelectionStyle.of(context).selectionColor ??
                DefaultSelectionStyle.defaultColor,
    );
  }

  List<InlineSpan> _buildInlineSpans(
    BistreThemeData theme,
    List<Map<String, Object?>> inlines,
    TextStyle style,
    SearchHighlightCursor? highlightCursor, {
    TapGestureRecognizer? linkRecognizer,
  }) {
    final spans = <InlineSpan>[];
    for (final node in inlines) {
      switch (node['kind'] as String? ?? '') {
        case 'text':
          final text = node['text'] as String? ?? '';
          if (highlightCursor != null) {
            final ranges = findSearchMatchRanges(
              text,
              highlightCursor.spec.query,
            );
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
            spans.add(
              TextSpan(text: text, style: style, recognizer: linkRecognizer),
            );
          }
        case 'code':
          final code = node['code'] as String? ?? '';
          final codeStyle = BistreTypography.codeBlock(
            theme.inkPrimary,
            config: theme.typography,
          ).copyWith(backgroundColor: theme.bgSurface);
          spans.add(
            TextSpan(
              text: ' $code ',
              style: codeStyle,
              recognizer: linkRecognizer,
            ),
          );
        case 'latex':
          final expr = node['expression'] as String? ?? '';
          if (widget.renderMath) {
            unawaited(MathFontGate.ensureLoaded());
            spans.add(
              TextSpan(
                text: MathFolioView.renderInlineUnicode(expr),
                style: style.copyWith(fontFamily: MathFontGate.family),
                recognizer: linkRecognizer,
              ),
            );
          } else {
            spans.add(
              TextSpan(
                text: '\$$expr\$',
                style: style,
                recognizer: linkRecognizer,
              ),
            );
          }
        case 'emphasis':
          spans.addAll(
            _buildInlineSpans(
              theme,
              _asMaps(node['children']),
              style.copyWith(fontStyle: FontStyle.italic),
              highlightCursor,
              linkRecognizer: linkRecognizer,
            ),
          );
        case 'strong':
          spans.addAll(
            _buildInlineSpans(
              theme,
              _asMaps(node['children']),
              style.copyWith(fontWeight: FontWeight.w600),
              highlightCursor,
              linkRecognizer: linkRecognizer,
            ),
          );
        case 'strikethrough':
          spans.addAll(
            _buildInlineSpans(
              theme,
              _asMaps(node['children']),
              style.copyWith(decoration: TextDecoration.lineThrough),
              highlightCursor,
              linkRecognizer: linkRecognizer,
            ),
          );
        case 'link':
          final url = node['url'] as String? ?? '';
          final recognizer = TapGestureRecognizer()
            ..onTap = () => _openLink(url);
          _recognizers.add(recognizer);
          final linkStyle = style.copyWith(
            color: theme.accentBrass,
            decoration: TextDecoration.underline,
            decorationColor: theme.accentBrass,
          );
          spans.addAll(
            _buildInlineSpans(
              theme,
              _asMaps(node['children']),
              linkStyle,
              highlightCursor,
              linkRecognizer: recognizer,
            ),
          );
        case 'image':
          final alt = (node['alt'] as String? ?? '').trim();
          final url = (node['url'] as String? ?? '').trim();
          final label = alt.isNotEmpty ? alt : url;
          spans.add(
            TextSpan(
              text: '[$label]',
              style: style.copyWith(color: theme.inkMuted),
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

  static List<Map<String, Object?>> _asMaps(Object? raw) => raw is List<Object?>
      ? raw.whereType<Map<String, Object?>>().toList(growable: false)
      : const <Map<String, Object?>>[];

  static void _collectPlainInlines(
    List<Map<String, Object?>> inlines,
    StringBuffer out,
  ) {
    for (final node in inlines) {
      switch (node['kind'] as String? ?? '') {
        case 'text':
          out.write(node['text'] as String? ?? '');
        case 'code':
          out.write(node['code'] as String? ?? '');
        case 'latex':
          out.write(node['expression'] as String? ?? '');
        case 'emphasis' || 'strong' || 'strikethrough' || 'link':
          _collectPlainInlines(_asMaps(node['children']), out);
        case 'image':
          out.write(node['alt'] as String? ?? '');
        case 'soft_break':
          out.write(' ');
        case 'hard_break':
          out.writeln();
      }
    }
  }
}
