import 'dart:async' show unawaited;
import 'dart:collection' show LinkedHashMap;
import 'dart:convert' show jsonDecode;

import 'package:flutter/widgets.dart';

import '../../../bridge/api.dart' show parseMarkdownAstJsonOrNull;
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
import '../feed/content_direction.dart';
import '../feed/search_highlight_spans.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'markdown_code_card.dart';
import 'markdown_preprocess.dart';
import 'math_folio_view.dart';
import 'mermaid_canvas_view.dart';
import 'streaming_markdown_tracker.dart';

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

  static String _normalizeTexDelimiters(String source) =>
      normalizeTexDelimiters(source);

  @visibleForTesting
  static List<Map<String, Object?>> parseBlocks(
    String source, {
    bool cacheResult = true,
  }) {
    if (source.isEmpty) return const <Map<String, Object?>>[];
    final normalized = _normalizeTexDelimiters(source);
    if (cacheResult) {
      final cached = _astCache.remove(normalized);
      if (cached != null) {
        _astCache[normalized] = cached;
        return cached;
      }
    }
    final blocks = _parseFromRust(normalized);
    if (cacheResult && normalized.length <= 32768) {
      if (_astCache.length >= _kMaxCacheEntries) {
        _astCache.remove(_astCache.keys.first);
      }
      _astCache[normalized] = blocks;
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
  final StreamingMarkdownTracker _tracker = StreamingMarkdownTracker();
  final List<Widget> _committedWidgets = <Widget>[];
  int _builtCommittedCount = 0;
  Object? _committedVisualKey;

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

  Widget _buildRopeCodeCard({
    required String language,
    required int codeStart,
    required int codeEnd,
    required bool isOpen,
  }) => RepaintBoundary(
    key: ValueKey<int>(codeStart),
    child: FencedCodeCard(
      language: language,
      code: '',
      sourceRope: widget.streamRope,
      sourceBuffer: widget.streamRope == null ? widget.markdown : null,
      codeStart: codeStart,
      codeEnd: codeEnd,
      onCopyCode: widget.onCopyCode,
      onSave: widget.onSaveCode,
      startFolded: widget.foldCodeBlocks,
      isOpen: isOpen,
    ),
  );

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
      parseBlocks: (slice, {required bool isTail}) =>
          MarkdownFolioView.parseBlocks(
            isTail ? _stabilizeStreamingMarkdown(slice) : slice,
            cacheResult: false,
          ),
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
            if (didReset || hasSearch || _committedVisualKey != visualKey) {
              _committedWidgets.clear();
              _builtCommittedCount = 0;
              _committedVisualKey = hasSearch ? null : visualKey;
            }
            final segments = _tracker.committedSegments;
            for (var i = _builtCommittedCount; i < segments.length; i++) {
              final seg = segments[i];
              final segWidgets = switch (seg) {
                CommittedAstSegment(:final blocks) => _buildBlockList(
                  innerContext,
                  theme,
                  l10n,
                  blocks,
                  baseStyle,
                  gap: gap,
                ),
                CommittedFenceSegment(
                  :final language,
                  :final codeStart,
                  :final codeEnd,
                ) =>
                  <Widget>[
                    _buildRopeCodeCard(
                      language: language,
                      codeStart: codeStart,
                      codeEnd: codeEnd,
                      isOpen: false,
                    ),
                  ],
              };
              if (segWidgets.isEmpty) continue;
              if (_committedWidgets.isNotEmpty) {
                _committedWidgets.add(SizedBox(height: gap));
              }
              _committedWidgets.addAll(segWidgets);
            }
            _builtCommittedCount = segments.length;

            final openFence = _tracker.openFenceTail;
            final tailWidgets = openFence != null
                ? <Widget>[
                    _buildRopeCodeCard(
                      language: openFence.language,
                      codeStart: openFence.codeStart,
                      codeEnd: openFence.codeEnd,
                      isOpen: true,
                    ),
                  ]
                : _buildBlockList(
                    innerContext,
                    theme,
                    l10n,
                    _tracker.tailBlocks,
                    baseStyle,
                    gap: gap,
                  );
            final children = <Widget>[
              ..._committedWidgets,
              if (_committedWidgets.isNotEmpty && tailWidgets.isNotEmpty)
                SizedBox(height: gap),
              ...tailWidgets,
            ];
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
    final gap = widget.compact ? 6.0 : 10.0;
    if (widget.isStreaming) {
      return _buildStreamingBody(context, theme, l10n, baseStyle, gap);
    }
    _clearStreamingState();
    final rawSource = widget.streamRope?.sliceFrom(0) ?? widget.markdown;
    if (rawSource.trim().isEmpty) return const SizedBox.shrink();

    final blocks = MarkdownFolioView.parseBlocks(rawSource);
    if (blocks.isEmpty) return const SizedBox.shrink();

    final contentDir =
        contentDirection(rawSource) ?? Directionality.of(context);
    return Directionality(
      textDirection: contentDir,
      child: Builder(
        builder: (innerContext) {
          final children = _buildBlockList(
            innerContext,
            theme,
            l10n,
            blocks,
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

  static final RegExp _kDetailsOpenRe = RegExp(
    r'^\s*<details\b[^>]*>(?:\s*<summary\b[^>]*>(.*?)</summary>)?',
    caseSensitive: false,
    dotAll: true,
  );
  static final RegExp _kSummaryRe = RegExp(
    r'^\s*<summary\b[^>]*>(.*?)</summary>\s*$',
    caseSensitive: false,
    dotAll: true,
  );
  static final RegExp _kDetailsCloseRe = RegExp(
    r'^\s*</details>\s*$',
    caseSensitive: false,
  );

  List<Widget> _buildBlockList(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    List<Map<String, Object?>> blocks,
    TextStyle baseStyle, {
    required double gap,
  }) {
    final children = <Widget>[];
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (block['kind'] == 'paragraph') {
        final plain = _plainTextOfBlock(block);
        final openMatch = _kDetailsOpenRe.firstMatch(plain);
        if (openMatch != null) {
          var summary = (openMatch.group(1) ?? '').trim();
          final bodyBlocks = <Map<String, Object?>>[];
          var j = i + 1;
          for (; j < blocks.length; j++) {
            final curPlain = _plainTextOfBlock(blocks[j]);
            if (_kDetailsCloseRe.hasMatch(curPlain)) break;
            if (summary.isEmpty) {
              final sumMatch = _kSummaryRe.firstMatch(curPlain);
              if (sumMatch != null) {
                summary = (sumMatch.group(1) ?? '').trim();
                continue;
              }
            }
            bodyBlocks.add(blocks[j]);
          }
          if (children.isNotEmpty) children.add(SizedBox(height: gap));
          children.add(
            _MdDetailsBlock(
              summary: summary,
              baseStyle: baseStyle,
              bodyBuilder: (ctx) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: _buildBlockList(
                  ctx,
                  theme,
                  l10n,
                  bodyBlocks,
                  baseStyle,
                  gap: gap,
                ),
              ),
            ),
          );
          i = j;
          continue;
        }
      }
      final rendered = _buildBlock(context, theme, l10n, block, baseStyle);
      if (rendered != null) {
        if (children.isNotEmpty) children.add(SizedBox(height: gap));
        children.add(rendered);
      }
    }
    return children;
  }

  static String _plainTextOfBlock(Map<String, Object?> block) {
    final buf = StringBuffer();
    _collectPlainInlines(_asMaps(block['inlines']), buf);
    return buf.toString();
  }

  static String _stabilizeStreamingMarkdown(String source) {
    final split = source.lastIndexOf('\n\n');
    final tail = split >= 0 ? source.substring(split + 2) : source;
    final buf = StringBuffer(source);
    if ('`'.allMatches(tail).length.isOdd) {
      buf.write('`');
    } else {
      if (RegExp(r'\*\*').allMatches(tail).length.isOdd) buf.write('**');
      if (RegExp(r'~~').allMatches(tail).length.isOdd) buf.write('~~');
    }
    return buf.toString();
  }

  Widget? _buildBlock(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    Map<String, Object?> block,
    TextStyle baseStyle,
  ) {
    final kind = block['kind'] as String? ?? '';
    switch (kind) {
      case 'heading':
        final level = (block['level'] as num?)?.toInt().clamp(1, 6) ?? 1;
        final inlines = _asMaps(block['inlines']);
        final style = _headingStyle(theme, level);
        return Semantics(
          header: true,
          child: Padding(
            padding: EdgeInsetsDirectional.only(top: level <= 2 ? 6 : 2),
            child: _buildInlineRichText(context, theme, l10n, inlines, style),
          ),
        );
      case 'paragraph':
        final inlines = _asMaps(block['inlines']);
        if (inlines.isEmpty) return null;
        return _buildInlineRichText(context, theme, l10n, inlines, baseStyle);
      case 'code_block':
        final language = (block['language'] as String? ?? '').trim();
        final rawCode = block['code'] as String? ?? '';
        final code = rawCode.endsWith('\n')
            ? rawCode.substring(0, rawCode.length - 1)
            : rawCode;
        return RepaintBoundary(
          child: FencedCodeCard(
            language: language,
            code: code,
            onCopyCode: widget.onCopyCode,
            onSave: widget.onSaveCode,
            startFolded: widget.foldCodeBlocks,
          ),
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
        return _buildBlockQuote(context, theme, l10n, block, baseStyle);
      case 'list':
        return _buildList(context, theme, l10n, block, baseStyle);
      case 'table':
        return _buildTable(context, theme, l10n, block);
      case 'thematic_break':
        return const Padding(
          padding: EdgeInsetsDirectional.symmetric(vertical: 4),
          child: FolioDivider(),
        );
      default:
        return null;
    }
  }

  static final RegExp _kCalloutRe = RegExp(
    r'^\s*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*',
    caseSensitive: false,
  );

  Widget _buildBlockQuote(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    Map<String, Object?> block,
    TextStyle baseStyle,
  ) {
    final rawInner = _asMaps(block['blocks']);
    final inner = List<Map<String, Object?>>.of(rawInner);
    L10nKey? calloutKey;
    if (inner.isNotEmpty && inner.first['kind'] == 'paragraph') {
      final firstInlines = _asMaps(inner.first['inlines']);
      final leadingBuf = StringBuffer();
      var leadingCount = 0;
      for (final node in firstInlines) {
        if (node['kind'] != 'text') break;
        leadingBuf.write(node['text'] as String? ?? '');
        leadingCount++;
      }
      final leadingTxt = leadingBuf.toString();
      final m = _kCalloutRe.firstMatch(leadingTxt);
      if (m != null) {
        calloutKey = switch (m.group(1)!.toUpperCase()) {
          'NOTE' => L10nKey.chatCalloutNote,
          'TIP' => L10nKey.chatCalloutTip,
          'IMPORTANT' => L10nKey.chatCalloutImportant,
          'WARNING' => L10nKey.chatCalloutWarning,
          'CAUTION' => L10nKey.chatCalloutCaution,
          _ => null,
        };
        final rest = leadingTxt.substring(m.end);
        final updatedInlines = <Map<String, Object?>>[
          if (rest.isNotEmpty) <String, Object?>{'kind': 'text', 'text': rest},
          for (var k = leadingCount; k < firstInlines.length; k++)
            if (!(k == leadingCount &&
                rest.isEmpty &&
                (firstInlines[k]['kind'] == 'soft_break' ||
                    firstInlines[k]['kind'] == 'hard_break')))
              firstInlines[k],
        ];
        if (updatedInlines.isEmpty) {
          inner.removeAt(0);
        } else {
          inner[0] = <String, Object?>{
            'kind': 'paragraph',
            'inlines': updatedInlines,
          };
        }
      }
    }
    final quoteStyle = baseStyle.copyWith(color: theme.inkSecondary);
    final accent = switch (calloutKey) {
      L10nKey.chatCalloutWarning => theme.statusWarn,
      L10nKey.chatCalloutCaution => theme.statusErr,
      _ => theme.accentBrass,
    };
    final quoteFill = calloutKey != null
        ? accent.withValues(alpha: theme.isDark ? 0.10 : 0.06)
        : theme.bgSurface.withValues(alpha: theme.isDark ? 0.44 : 0.52);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: quoteFill,
        border: BorderDirectional(start: BorderSide(color: accent, width: 3)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 14, 10),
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
            for (final child in inner)
              if (_buildBlock(context, theme, l10n, child, quoteStyle)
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
    BistreLocalizationController? l10n,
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
            l10n,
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
    BistreLocalizationController? l10n,
    Map<String, Object?> item,
    TextStyle baseStyle, {
    required String marker,
  }) {
    final childBlocks = _asMaps(item['blocks']);
    final checked = item['checked'];
    final markerWidget = Padding(
      padding: const EdgeInsetsDirectional.only(end: 8),
      child: Text(marker, style: baseStyle.copyWith(color: theme.inkMuted)),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (checked is bool)
          Semantics(checked: checked, child: markerWidget)
        else
          markerWidget,
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              for (final child in childBlocks)
                if (_buildBlock(context, theme, l10n, child, baseStyle)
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
    Map<String, Object?> block,
  ) {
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
        l10n,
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

    final headerPlainLabels = [
      for (var col = 0; col < colCount; col++) cellPlain(headerCells[col]),
    ];

    String buildCsv() {
      String esc(String s) =>
          s.contains(',') || s.contains('"') || s.contains('\n')
          ? '"${s.replaceAll('"', '""')}"'
          : s;
      final buf = StringBuffer()..writeln(headerPlainLabels.map(esc).join(','));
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
                semanticsLabel: l10n?.t(L10nKey.chatTableCopyCsv) ?? 'Copy CSV',
                copiedSemanticsLabel:
                    l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
                onCopy: () => widget.onCopyCode(buildCsv()),
              ),
              BistreCopyIconButton(
                semanticsLabel:
                    l10n?.t(L10nKey.chatTableCopyMd) ?? 'Copy Markdown',
                copiedSemanticsLabel:
                    l10n?.t(L10nKey.chatActionCopied) ?? 'Copied',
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
              border: TableBorder(
                horizontalInside: BorderSide(
                  color: theme.borderHairline.withValues(alpha: 0.72),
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
                        Semantics(
                          container: true,
                          label: headerPlainLabels[col].isEmpty
                              ? null
                              : headerPlainLabels[col],
                          child: cellWidget(
                            col < bodyRows[r].length
                                ? bodyRows[r][col]
                                : const [],
                            cellStyle,
                            col,
                          ),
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
    BistreLocalizationController? l10n,
    List<Map<String, Object?>> inlines,
    TextStyle baseStyle, {
    TextAlign textAlign = TextAlign.start,
  }) {
    final highlightCursor = SearchHighlightScope.maybeOf(context);
    final plainBuf = StringBuffer();
    _collectPlainInlines(inlines, plainBuf);
    final textDir =
        contentDirection(plainBuf.toString()) ?? Directionality.of(context);
    final spans = _buildInlineSpans(
      theme,
      l10n,
      inlines,
      baseStyle,
      highlightCursor,
    );
    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      textAlign: textAlign,
      textDirection: textDir,
      locale: l10n == null ? null : Locale(l10n.activeLocale),
    );
  }

  static final RegExp _kBareUrlRe = RegExp(r'https?://\S+');

  String _isolate(BistreLocalizationController? l10n, String text) =>
      l10n?.isolate(text) ?? '\u2068$text\u2069';

  String _isolateLtr(BistreLocalizationController? l10n, String text) =>
      l10n?.isolateLtr(text) ?? bidiIsolateLtr(text);

  InlineSpan _buildLinkSpan(
    BistreThemeData theme,
    BistreLocalizationController? l10n, {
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

  List<InlineSpan> _buildInlineSpans(
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    List<Map<String, Object?>> inlines,
    TextStyle style,
    SearchHighlightCursor? highlightCursor,
  ) {
    final spans = <InlineSpan>[];
    for (var i = 0; i < inlines.length; i++) {
      final node = inlines[i];
      switch (node['kind'] as String? ?? '') {
        case 'text':
          String rawText = node['text'] as String? ?? '';
          if (i + 1 < inlines.length && inlines[i + 1]['kind'] == 'text') {
            final buf = StringBuffer(rawText);
            while (i + 1 < inlines.length && inlines[i + 1]['kind'] == 'text') {
              i++;
              buf.write(inlines[i]['text'] as String? ?? '');
            }
            rawText = buf.toString();
          }
          if (_kBareUrlRe.hasMatch(rawText)) {
            final linkStyle = style.copyWith(
              color: theme.accentBrass,
              decoration: TextDecoration.underline,
              decorationColor: theme.accentBrass,
            );
            var pos = 0;
            for (final m in _kBareUrlRe.allMatches(rawText)) {
              final url = trimBareUrl(m.group(0)!);
              if (url.isEmpty) continue;
              if (m.start > pos) {
                _appendTextOrHighlight(
                  spans,
                  rawText.substring(pos, m.start),
                  style,
                  theme,
                  highlightCursor,
                );
              }
              spans.add(
                _buildLinkSpan(
                  theme,
                  l10n,
                  url: url,
                  semanticsLabel: url,
                  linkStyle: linkStyle,
                  childSpans: [
                    TextSpan(text: _isolateLtr(l10n, url), style: linkStyle),
                  ],
                ),
              );
              pos = m.start + url.length;
            }
            if (pos < rawText.length) {
              _appendTextOrHighlight(
                spans,
                rawText.substring(pos),
                style,
                theme,
                highlightCursor,
              );
            }
          } else {
            _appendTextOrHighlight(
              spans,
              rawText,
              style,
              theme,
              highlightCursor,
            );
          }
        case 'code':
          final code = node['code'] as String? ?? '';
          final codeStyle = BistreTypography.codeBlock(
            theme.inkPrimary,
            config: theme.typography,
          ).copyWith(backgroundColor: theme.bgSurface);
          spans.add(
            TextSpan(text: ' ${_isolateLtr(l10n, code)} ', style: codeStyle),
          );
        case 'latex':
          final expr = node['expression'] as String? ?? '';
          if (widget.renderMath) {
            unawaited(MathFontGate.ensureLoaded());
            spans.add(
              TextSpan(
                text: MathFolioView.renderInlineUnicode(expr),
                semanticsLabel: l10n == null
                    ? null
                    : MathFolioView.renderInlineSpoken(expr, l10n),
                style: style.copyWith(fontFamily: MathFontGate.family),
              ),
            );
          } else {
            spans.add(TextSpan(text: '\$$expr\$', style: style));
          }
        case 'emphasis':
          spans.addAll(
            _buildInlineSpans(
              theme,
              l10n,
              _asMaps(node['children']),
              style.copyWith(fontStyle: FontStyle.italic),
              highlightCursor,
            ),
          );
        case 'strong':
          spans.addAll(
            _buildInlineSpans(
              theme,
              l10n,
              _asMaps(node['children']),
              style.copyWith(fontWeight: FontWeight.w600),
              highlightCursor,
            ),
          );
        case 'strikethrough':
          spans.addAll(
            _buildInlineSpans(
              theme,
              l10n,
              _asMaps(node['children']),
              style.copyWith(decoration: TextDecoration.lineThrough),
              highlightCursor,
            ),
          );
        case 'link':
          final url = node['url'] as String? ?? '';
          final linkChildren = _asMaps(node['children']);
          final linkPlain = StringBuffer();
          _collectPlainInlines(linkChildren, linkPlain);
          final plainLabel = linkPlain.toString();
          final scheme = Uri.tryParse(url.trim())?.scheme.toLowerCase() ?? '';
          final allowedScheme =
              scheme.isEmpty ||
              scheme == 'http' ||
              scheme == 'https' ||
              scheme == 'mailto';
          if (!allowedScheme) {
            _appendTextOrHighlight(
              spans,
              '[$plainLabel]($url)',
              style,
              theme,
              highlightCursor,
            );
            break;
          }
          final linkStyle = style.copyWith(
            color: theme.accentBrass,
            decoration: TextDecoration.underline,
            decorationColor: theme.accentBrass,
          );
          final isUrlLabel = _kBareUrlRe.hasMatch(plainLabel.trim());
          final isRtl = l10n?.textDirection == TextDirection.rtl;
          final childSpans = _buildInlineSpans(
            theme,
            l10n,
            linkChildren,
            linkStyle,
            highlightCursor,
          );
          final innerSpans = isRtl
              ? <InlineSpan>[
                  TextSpan(
                    text: isUrlLabel ? '\u2066' : '\u2068',
                    style: linkStyle,
                  ),
                  ...childSpans,
                  TextSpan(text: '\u2069', style: linkStyle),
                ]
              : childSpans;
          spans.add(
            _buildLinkSpan(
              theme,
              l10n,
              url: url,
              semanticsLabel: plainLabel.trim().isNotEmpty ? plainLabel : url,
              linkStyle: linkStyle,
              childSpans: innerSpans,
            ),
          );
        case 'image':
          final alt = (node['alt'] as String? ?? '').trim();
          final url = (node['url'] as String? ?? '').trim();
          final label = alt.isNotEmpty
              ? _isolate(l10n, alt)
              : _isolateLtr(l10n, url);
          final imgStyle = style.copyWith(color: theme.inkMuted);
          spans.add(
            _buildLinkSpan(
              theme,
              l10n,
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
