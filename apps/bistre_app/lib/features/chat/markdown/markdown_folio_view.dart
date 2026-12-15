import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../design/layout/line_selection.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/overlays/context_menu.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../../platform/desktop_host.dart';
import '../feed/content_direction.dart';
import '../feed/plain_preview.dart';
import 'code_syntax_highlighter.dart';
import 'code_wrap_scope.dart';
import 'markdown_block_parser.dart';
import 'markdown_inline_parser.dart';
import 'markdown_streaming_fast_paths.dart';
import 'math_folio_view.dart';
import 'mermaid_canvas_view.dart';
import 'svg_preview_painter.dart';

export 'code_syntax_highlighter.dart' show highlightCodeSpans;

part 'markdown_cards.dart';
part 'markdown_code_card.dart';

/// Pure `package:flutter/widgets.dart` CommonMark + GFM editorial Markdown, Table, TeX Math,
/// Mermaid Vector Diagram, and framed code renderer.
class MarkdownFolioView extends StatelessWidget {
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
  });

  final String markdown;
  final ValueChanged<String> onCopyCode;

  /// Saves a code block to a file (`code`, `language`); hidden when null.
  final void Function(String code, String language)? onSaveCode;

  /// Optional link opener override (defaults to [BistreDesktopHost.openWebLink]).
  final ValueChanged<String>? onOpenLink;

  /// Settings > Appearance: off shows `$…$`, `$$…$$`, `\(...\)`, and `\[...\]` as written.
  final bool renderMath;

  /// Settings > Appearance: code blocks start folded.
  final bool foldCodeBlocks;

  /// Secondary-ink compact typography and tighter rhythm (used inside thinking drawers).
  final bool compact;

  /// Stabilizes dangling inline syntax (`**`, `*`, `` ` ``, `[label](partial`) while streaming.
  final bool isStreaming;

  @override
  Widget build(BuildContext context) {
    final parsed = _parseBlocksStreaming(markdown);
    final effectiveBlocks = isStreaming
        ? stabilizeTrailingBlocks(parsed.blocks)
        : parsed.blocks;
    // A message reads in its own direction, not the app's (see [contentDirection]).
    final direction = parsed.direction;
    Widget blocks(BuildContext context) => _MdDisplay(
      renderMath: renderMath,
      onOpenLink: onOpenLink,
      refs: parsed.refs,
      child: direction == null
          ? _buildBlocks(context, effectiveBlocks)
          : Directionality(
              textDirection: direction,
              child: Builder(
                builder: (ctx) => _buildBlocks(ctx, effectiveBlocks),
              ),
            ),
    );
    if (!parsed.hasMath || !renderMath) return blocks(context);
    // Inline math: load the math face on demand and repaint once it is registered.
    unawaited(MathFontGate.ensureLoaded());
    return ValueListenableBuilder<bool>(
      valueListenable: MathFontGate.ready,
      builder: (context, _, _) => blocks(context),
    );
  }

  Widget _buildBlocks(BuildContext context, List<MdBlock> blocks) {
    final theme = BistreTheme.of(context);
    return LineSelection(
      child: _buildBlockColumn(
        context,
        theme,
        blocks,
        inQuote: false,
        listDepth: 0,
      ),
    );
  }

  Widget _buildBlockColumn(
    BuildContext context,
    BistreThemeData theme,
    List<MdBlock> blocks, {
    required bool inQuote,
    required int listDepth,
    bool tight = false,
  }) {
    final codeGap = compact ? BistreSpacing.s8 : BistreSpacing.s12;
    final bodyGap = tight
        ? BistreSpacing.s4
        : (compact ? BistreSpacing.s4 : BistreSpacing.s8);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < blocks.length; i++) ...[
          if (i > 0)
            SizedBox(
              height: _gapBetween(blocks[i - 1], blocks[i], codeGap, bodyGap),
            ),
          _buildBlock(
            context,
            theme,
            blocks[i],
            inQuote: inQuote,
            listDepth: listDepth,
          ),
        ],
      ],
    );
  }

  double _gapBetween(
    MdBlock prev,
    MdBlock next,
    double codeGap,
    double bodyGap,
  ) {
    if (next is MdHeading) {
      return compact ? BistreSpacing.s8 : BistreSpacing.s12;
    }
    if (prev is MdHeading) {
      return BistreSpacing.s4;
    }
    if (prev is MdCodeBlock ||
        next is MdCodeBlock ||
        prev is MdTable ||
        next is MdTable ||
        prev is MdMathBlock ||
        next is MdMathBlock) {
      return codeGap;
    }
    return bodyGap;
  }

  Widget _buildBlock(
    BuildContext context,
    BistreThemeData theme,
    MdBlock block, {
    required bool inQuote,
    required int listDepth,
  }) {
    final typo = theme.typography;
    final proseStyle = compact || inQuote
        ? BistreTypography.bodyCompact(theme.inkSecondary, config: typo)
        : BistreTypography.bodyProse(theme.inkPrimary, config: typo);
    return switch (block) {
      MdHeading() => _wrapBlockDirection(
        context,
        block.text,
        Padding(
          padding: EdgeInsetsDirectional.only(
            top: compact
                ? BistreSpacing.s4
                : (block.level <= 2 ? BistreSpacing.s4 : 2),
          ),
          child: _InlineRichText(
            text: block.text,
            baseStyle: _headingStyle(theme, block.level, inQuote: inQuote),
          ),
        ),
      ),
      MdRule() => const Padding(
        padding: EdgeInsetsDirectional.symmetric(vertical: BistreSpacing.s4),
        child: FolioDivider(),
      ),
      MdQuote() => _buildQuote(context, theme, block, listDepth: listDepth),
      MdList() => _buildList(
        context,
        theme,
        block,
        inQuote: inQuote,
        listDepth: listDepth,
      ),
      MdCodeBlock() =>
        block.language.toLowerCase() == 'mermaid'
            ? MermaidCanvasView(source: block.code, onCopySource: onCopyCode)
            : _FencedCodeCard(
                language: block.language,
                code: block.code,
                onCopy: () => onCopyCode(block.code),
                onSave: onSaveCode,
                startFolded: foldCodeBlocks,
              ),
      MdMathBlock() =>
        renderMath && (!block.open || !isStreaming)
            ? MathFolioView(latex: block.latex, onCopyLatex: onCopyCode)
            : InkText(
                _typedMath(block.latex),
                role: compact ? InkTextRole.bodyCompact : InkTextRole.bodyProse,
                color: compact ? theme.inkSecondary : theme.inkPrimary,
              ),
      MdTable() => _GfmTableCard(
        headers: block.headers,
        alignments: block.alignments,
        rows: block.rows,
        rawMarkdown: block.rawMarkdown,
        onCopy: onCopyCode,
      ),
      MdDetails() => _MdDetailsCard(
        summary: block.summary,
        child: _buildBlockColumn(
          context,
          theme,
          block.blocks,
          inQuote: inQuote,
          listDepth: listDepth,
        ),
      ),
      MdParagraph() => _wrapBlockDirection(
        context,
        block.text,
        _InlineRichText(text: block.text, baseStyle: proseStyle),
      ),
    };
  }

  TextStyle _headingStyle(
    BistreThemeData theme,
    int level, {
    required bool inQuote,
  }) {
    final typo = theme.typography;
    final color = compact || inQuote ? theme.inkSecondary : theme.inkPrimary;
    if (compact || inQuote) {
      return BistreTypography.labelStrong(color, config: typo);
    }
    return switch (level) {
      1 => BistreTypography.titleLarge(color, config: typo),
      2 => BistreTypography.titleMedium(
        color,
        config: typo,
      ).copyWith(fontSize: (typo.baseFontSizePx * 1.22).clamp(16.0, 30.0)),
      3 => BistreTypography.titleMedium(color, config: typo),
      4 => BistreTypography.bodyProse(
        color,
        config: typo,
      ).copyWith(fontWeight: FontWeight.w600),
      _ => BistreTypography.labelStrong(theme.inkSecondary, config: typo),
    };
  }

  Widget _buildQuote(
    BuildContext context,
    BistreThemeData theme,
    MdQuote quote, {
    required int listDepth,
  }) {
    final l10n = BistreLocalizations.of(context);
    final callout = quote.calloutKind;
    final accent = switch (callout) {
      MdCalloutKind.tip => theme.statusOk,
      MdCalloutKind.warning => theme.statusWarn,
      MdCalloutKind.caution => theme.statusErr,
      MdCalloutKind.note ||
      MdCalloutKind.important ||
      null => theme.accentBrass,
    };
    final calloutLabel = switch (callout) {
      MdCalloutKind.note => l10n.t(L10nKey.chatCalloutNote),
      MdCalloutKind.tip => l10n.t(L10nKey.chatCalloutTip),
      MdCalloutKind.important => l10n.t(L10nKey.chatCalloutImportant),
      MdCalloutKind.warning => l10n.t(L10nKey.chatCalloutWarning),
      MdCalloutKind.caution => l10n.t(L10nKey.chatCalloutCaution),
      null => null,
    };
    final calloutIcon = switch (callout) {
      MdCalloutKind.note => BistreUiIcon.info,
      MdCalloutKind.tip => BistreUiIcon.think,
      MdCalloutKind.important => BistreUiIcon.info,
      MdCalloutKind.warning || MdCalloutKind.caution => BistreUiIcon.shield,
      null => null,
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.bgSurface.withValues(alpha: theme.isDark ? 0.45 : 0.55),
        borderRadius: const BorderRadiusDirectional.only(
          topEnd: Radius.circular(8),
          bottomEnd: Radius.circular(8),
        ),
        border: BorderDirectional(start: BorderSide(color: accent, width: 2.5)),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          BistreSpacing.s12,
          8,
          BistreSpacing.s12,
          8,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (calloutLabel != null && calloutIcon != null) ...[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  BistreIcon(calloutIcon, size: 14, color: accent),
                  const SizedBox(width: 6),
                  Flexible(
                    child: InkText(
                      calloutLabel,
                      role: InkTextRole.labelStrong,
                      color: accent,
                    ),
                  ),
                ],
              ),
              if (quote.blocks.isNotEmpty) const SizedBox(height: 6),
            ],
            if (quote.blocks.isNotEmpty)
              _buildBlockColumn(
                context,
                theme,
                quote.blocks,
                inQuote: true,
                listDepth: listDepth,
                tight: true,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    BistreThemeData theme,
    MdList list, {
    required bool inQuote,
    required int listDepth,
  }) {
    final itemGap = list.tight ? (compact ? 3.0 : 5.0) : (compact ? 6.0 : 10.0);
    final bulletGlyph = switch (listDepth % 3) {
      0 => '•',
      1 => '◦',
      _ => '▪',
    };
    final markerStyle = BistreTypography.labelStrong(
      theme.accentBrass,
      config: theme.typography,
    ).copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]);

    return Padding(
      padding: EdgeInsetsDirectional.only(start: listDepth == 0 ? 4 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < list.items.length; i++) ...[
            if (i > 0) SizedBox(height: itemGap),
            _buildListItem(
              context,
              theme,
              list.items[i],
              ordered: list.ordered,
              bulletGlyph: bulletGlyph,
              markerStyle: markerStyle,
              inQuote: inQuote,
              listDepth: listDepth,
              tight: list.tight,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildListItem(
    BuildContext context,
    BistreThemeData theme,
    MdListItem item, {
    required bool ordered,
    required String bulletGlyph,
    required TextStyle markerStyle,
    required bool inQuote,
    required int listDepth,
    required bool tight,
  }) {
    final markerWidget = item.checked != null
        ? _TaskCheckbox(checked: item.checked!)
        : ConstrainedBox(
            constraints: BoxConstraints(minWidth: compact ? 16 : 20),
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 6),
              child: Text(
                ordered ? item.marker : bulletGlyph,
                style: markerStyle,
                textAlign: ordered ? TextAlign.end : TextAlign.start,
              ),
            ),
          );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        markerWidget,
        Expanded(
          child: _buildBlockColumn(
            context,
            theme,
            item.blocks,
            inQuote: inQuote,
            listDepth: listDepth + 1,
            tight: tight,
          ),
        ),
      ],
    );
  }

  Widget _wrapBlockDirection(BuildContext context, String text, Widget child) {
    final own = contentDirection(text);
    if (own == null || own == Directionality.of(context)) return child;
    return Directionality(textDirection: own, child: child);
  }

  /// Up to four replies streaming inside an unterminated code fence. While a reply only grows
  /// and no closing fence marker or `\r` arrives, the fence's code is simply the rest of the
  /// message, so the block list is extended without re-splitting the whole message on every delta.
  static final List<_OpenFenceMemo> _openFenceMemos = <_OpenFenceMemo>[];

  /// Up to four replies streaming prose/lists/headings/tables. Completed blocks before the
  /// last blank-line boundary stay immutable, so each delta only parses the trailing block.
  static final List<ProseStreamMemo> _proseStreamMemos = <ProseStreamMemo>[];

  /// Parsed blocks of recent messages, keyed by their exact text (LRU, bounded). Committed
  /// messages are parsed once, not on every rebuild, hover, or scroll back into view.
  static final Map<String, ParsedMarkdownDoc> _parsedBlocks =
      <String, ParsedMarkdownDoc>{};
  static const int _kParsedCacheEntries = 256;

  /// The cache is also bounded by the text it holds (a streaming reply used to leave
  /// one near-copy per frame, up to 256 of them).
  static const int parseCacheMaxChars = 4 * 1024 * 1024;
  static int _parsedChars = 0;

  /// Releases cached parsed Markdown ASTs (called on OS memory pressure).
  static void clearParseCache() {
    _parsedBlocks.clear();
    _openFenceMemos.clear();
    _proseStreamMemos.clear();
    _parsedChars = 0;
  }

  /// Test hooks: parse [source] as the view does, and inspect the cache.
  @visibleForTesting
  static ParsedMarkdownDoc debugParse(String source) =>
      _parseBlocksStreaming(source);
  @visibleForTesting
  static int get debugParseCacheEntries => _parsedBlocks.length;
  @visibleForTesting
  static int get debugParseCacheChars => _parsedChars;
  @visibleForTesting
  static void debugClearParseCache() => clearParseCache();

  static void _evictParsed(String key) {
    if (_parsedBlocks.remove(key) != null) _parsedChars -= key.length;
  }

  static bool _containsMathDelimiter(String source, [int start = 0]) =>
      source.contains(r'$', start) ||
      source.contains(r'\(', start) ||
      source.contains(r'\[', start);

  /// Constant-time prefix probe for monotonically growing streams (checks head, midpoint, and
  /// boundary tail instead of scanning 80+ KB every delta frame).
  static bool _matchesPrefixFast(String longer, String prefix) {
    final n = prefix.length;
    if (longer.length < n) return false;
    if (n <= 96) return longer.startsWith(prefix);
    const sample = 32;
    if (!longer.startsWith(prefix.substring(0, sample))) return false;
    final mid = n >> 1;
    if (!longer.startsWith(prefix.substring(mid, mid + sample), mid)) {
      return false;
    }
    return longer.startsWith(prefix.substring(n - sample), n - sample);
  }

  static ParsedMarkdownDoc _parseBlocksStreaming(String source) {
    for (var i = 0; i < _openFenceMemos.length; i++) {
      final memo = _openFenceMemos[i];
      if (identical(memo.source, source) || memo.source == source) {
        return memo.doc;
      }
      if (source.length <= memo.source.length ||
          !_matchesPrefixFast(source, memo.source)) {
        continue;
      }
      final open = memo.doc.blocks.last as MdCodeBlock;
      final marker = open.fenceChar * open.fenceLen;
      final rescanFrom = math.max(
        memo.codeStart,
        memo.source.length - (open.fenceLen - 1),
      );
      if (source.contains(marker, rescanFrom) ||
          source.contains('\r', memo.source.length)) {
        _openFenceMemos.removeAt(i);
        break;
      }
      final blocks = <MdBlock>[
        ...memo.doc.blocks.sublist(0, memo.doc.blocks.length - 1),
        MdCodeBlock(
          language: open.language,
          info: open.info,
          code: source.substring(memo.codeStart),
          open: true,
          fenceChar: open.fenceChar,
          fenceLen: open.fenceLen,
        ),
      ];
      final hasMath =
          memo.doc.hasMath ||
          _containsMathDelimiter(source, math.max(0, memo.source.length - 2));
      final doc = ParsedMarkdownDoc(
        blocks,
        memo.doc.refs,
        memo.doc.direction,
        hasMath,
      );
      _openFenceMemos[i] = _OpenFenceMemo(source, doc, memo.codeStart);
      return doc;
    }
    for (var i = 0; i < _proseStreamMemos.length; i++) {
      final memo = _proseStreamMemos[i];
      if (identical(memo.source, source) || memo.source == source) {
        return memo.doc;
      }
      if (source.length <= memo.source.length ||
          !_matchesPrefixFast(source, memo.source) ||
          source.contains('\r', memo.source.length)) {
        continue;
      }
      final fast = tryFastPathProseStream(source, memo);
      if (fast != null) {
        _proseStreamMemos[i] = fast.$2;
        return fast.$1;
      }
      final tailSlice = source.substring(memo.splitOffset);
      final tailParsed = parseMarkdownBlocksWithBoundary(
        tailSlice,
        inheritedRefs: memo.prefixRefs,
      );
      final prevTail = memo.doc.blocks.sublist(memo.prefixCount);
      final reconciledTail = reconcileMarkdownBlocks(
        prevTail,
        tailParsed.blocks,
      );
      final blocks = <MdBlock>[
        ...memo.doc.blocks.sublist(0, memo.prefixCount),
        ...reconciledTail,
      ];
      final hasMath =
          memo.doc.hasMath ||
          _containsMathDelimiter(source, math.max(0, memo.source.length - 2));
      final direction = memo.doc.direction ?? contentDirection(source);
      final doc = ParsedMarkdownDoc(
        blocks,
        tailParsed.refs,
        direction,
        hasMath,
      );
      final codeStart = _openFenceCodeStart(source, blocks);
      if (codeStart >= 0) {
        _proseStreamMemos.removeAt(i);
        if (_openFenceMemos.length >= 4) _openFenceMemos.removeAt(0);
        _openFenceMemos.add(_OpenFenceMemo(source, doc, codeStart));
        return doc;
      }
      final (advOff, advCnt) = safeAdvanceMarkdownSplit(
        tailSlice,
        tailParsed.cleanSplitOffset,
        tailParsed.cleanBlockCount,
        reconciledTail,
      );
      final nextSplit = advOff > 0
          ? memo.splitOffset + advOff
          : memo.splitOffset;
      final nextPrefixCount = advOff > 0
          ? memo.prefixCount + advCnt
          : memo.prefixCount;
      final nextPrefixRefs = advOff > 0
          ? advancePrefixRefs(
              tailSlice: tailSlice,
              advOffset: advOff,
              prevPrefixRefs: memo.prefixRefs,
              tailParsedRefs: tailParsed.refs,
            )
          : memo.prefixRefs;
      _proseStreamMemos[i] = armNextProseMemo(
        source: source,
        doc: doc,
        splitOffset: nextSplit,
        prefixCount: nextPrefixCount,
        prefixRefs: nextPrefixRefs,
      );
      return doc;
    }
    final cached = _parsedBlocks.remove(source);
    if (cached != null) {
      _parsedBlocks[source] = cached;
      return cached;
    }
    final parsedFull = parseMarkdownBlocksWithBoundary(source);
    final blocks = parsedFull.blocks;
    final doc = ParsedMarkdownDoc(
      blocks,
      parsedFull.refs,
      contentDirection(source),
      _containsMathDelimiter(source),
    );
    if (_parsedBlocks.isNotEmpty) {
      final newest = _parsedBlocks.keys.last;
      if (newest.length < source.length && _matchesPrefixFast(source, newest)) {
        _evictParsed(newest);
      }
    }
    _parsedBlocks[source] = doc;
    _parsedChars += source.length;
    while (_parsedBlocks.length > 1 &&
        (_parsedBlocks.length > _kParsedCacheEntries ||
            _parsedChars > parseCacheMaxChars)) {
      _evictParsed(_parsedBlocks.keys.first);
    }
    final codeStart = _openFenceCodeStart(source, blocks);
    if (codeStart >= 0) {
      if (_openFenceMemos.length >= 4) _openFenceMemos.removeAt(0);
      _openFenceMemos.add(_OpenFenceMemo(source, doc, codeStart));
    } else if (!source.contains('\r')) {
      final (advOff, advCnt) = safeAdvanceMarkdownSplit(
        source,
        parsedFull.cleanSplitOffset,
        parsedFull.cleanBlockCount,
        blocks,
      );
      final prefixRefs = advOff > 0
          ? advancePrefixRefs(
              tailSlice: source,
              advOffset: advOff,
              prevPrefixRefs: const <String, MdLinkDef>{},
              tailParsedRefs: parsedFull.refs,
            )
          : const <String, MdLinkDef>{};
      if (_proseStreamMemos.length >= 4) _proseStreamMemos.removeAt(0);
      _proseStreamMemos.add(
        armNextProseMemo(
          source: source,
          doc: doc,
          splitOffset: advOff,
          prefixCount: advCnt,
          prefixRefs: prefixRefs,
        ),
      );
    }
    return doc;
  }

  /// Offset where the code of a trailing, still-open fence starts, or `-1`.
  static int _openFenceCodeStart(String source, List<MdBlock> blocks) {
    final last = blocks.isEmpty ? null : blocks.last;
    if (last is! MdCodeBlock || !last.open) return -1;
    final markerStr = last.fenceChar * last.fenceLen;
    final marker = source.lastIndexOf(markerStr);
    if (marker < 0) return -1;
    final lineStart = source.lastIndexOf('\n', marker) + 1;
    if (source.substring(lineStart, marker).trim().isNotEmpty) return -1;
    final lineEnd = source.indexOf('\n', marker);
    if (lineEnd < 0) return -1;
    final codeStart = lineEnd + 1;
    return source.substring(codeStart) == last.code ? codeStart : -1;
  }
}

/// One reply streaming inside an unterminated code fence (see `_parseBlocksStreaming`).
final class _OpenFenceMemo {
  const _OpenFenceMemo(this.source, this.doc, this.codeStart);
  final String source;
  final ParsedMarkdownDoc doc;
  final int codeStart;
}
