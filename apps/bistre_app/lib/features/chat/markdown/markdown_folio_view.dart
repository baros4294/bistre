import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../design/layout/line_selection.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/math_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../feed/content_direction.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'markdown_block_parser.dart';
import 'markdown_cards.dart';
import 'markdown_code_card.dart';
import 'markdown_stream_cache.dart';
import 'markdown_streaming.dart';
import 'math_folio_view.dart';
import 'mermaid_canvas_view.dart';
import 'search_highlight_spans.dart';

export 'code_syntax_highlighter.dart' show highlightCodeSpans;
export 'markdown_code_card.dart' show kCodeChunkLines;

/// Pure `package:flutter/widgets.dart` CommonMark + GFM editorial Markdown, Table, TeX Math,
/// Mermaid Vector Diagram, and framed code renderer.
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

  /// Optional chunked rope from `LiveTurnNotifier` for `O(1)` incremental streaming without
  /// flattening the prefix into a single `String` on every VSync frame.
  final LiveTextRope? streamRope;
  final Object? streamId;
  final int streamVersion;

  static const int parseCacheMaxChars = MarkdownStreamCache.parseCacheMaxChars;
  static void clearParseCache() => MarkdownStreamCache.clear();

  @visibleForTesting
  static ParsedMarkdownDoc debugParse(String source) =>
      MarkdownStreamCache.parseStreaming(source);
  @visibleForTesting
  static int get debugParseCacheEntries =>
      MarkdownStreamCache.debugCacheEntries;
  @visibleForTesting
  static int get debugParseCacheChars => MarkdownStreamCache.debugCacheChars;
  @visibleForTesting
  static void debugClearParseCache() => MarkdownStreamCache.clear();
  @visibleForTesting
  static int debugStreamBlockBuildCount = 0;

  @override
  State<MarkdownFolioView> createState() => _MarkdownFolioViewState();
}

class _MarkdownFolioViewState extends State<MarkdownFolioView> {
  Object? _frozenCacheKey;
  final List<MdBlock> _frozenBlocks = <MdBlock>[];
  final List<Widget> _frozenWidgets = <Widget>[];
  Object? _staticBodyKey;
  Widget? _cachedStaticBody;

  void _clearFrozenPrefix() {
    _frozenBlocks.clear();
    _frozenWidgets.clear();
  }

  void _handleCopyCode(String code) => widget.onCopyCode(code);

  void _handleSaveCode(String code, String language) =>
      widget.onSaveCode?.call(code, language);

  void _handleOpenLink(String url) => widget.onOpenLink?.call(url);

  @override
  void didUpdateWidget(covariant MarkdownFolioView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isStreaming && _frozenWidgets.isNotEmpty) {
      _clearFrozenPrefix();
      _frozenCacheKey = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final ambientDir = Directionality.of(context);
    if (!widget.isStreaming && widget.streamRope == null) {
      final staticKey = (
        widget.markdown,
        theme,
        ambientDir,
        widget.renderMath,
        widget.foldCodeBlocks,
        widget.compact,
        widget.onSaveCode != null,
        widget.onOpenLink != null,
        MathFontGate.ready.value,
        SearchHighlightScope.maybeOf(context)?.spec,
      );
      if (_cachedStaticBody != null && _staticBodyKey == staticKey) {
        return _cachedStaticBody!;
      }
      _staticBodyKey = staticKey;
      return _cachedStaticBody = _buildDocument(context);
    }
    _cachedStaticBody = null;
    _staticBodyKey = null;
    return _buildDocument(context);
  }

  Widget _buildDocument(BuildContext context) {
    final rope = widget.streamRope;
    final parsed = (rope != null && widget.streamId != null)
        ? MarkdownStreamCache.parseRopeStreaming(
            streamId: widget.streamId!,
            version: widget.streamVersion,
            rope: rope,
          )
        : MarkdownStreamCache.parseStreaming(widget.markdown);
    final effectiveBlocks = widget.isStreaming
        ? stabilizeTrailingBlocks(parsed.blocks)
        : parsed.blocks;
    // A message reads in its own direction, not the app's (see [contentDirection]).
    final direction = parsed.direction;
    Widget blocks(BuildContext context) => MdDisplay(
      renderMath: widget.renderMath,
      onOpenLink: widget.onOpenLink == null ? null : _handleOpenLink,
      refs: parsed.refs,
      child: direction == null
          ? _buildBlocks(context, effectiveBlocks, parsed.refs)
          : Directionality(
              textDirection: direction,
              child: Builder(
                builder: (ctx) =>
                    _buildBlocks(ctx, effectiveBlocks, parsed.refs),
              ),
            ),
    );
    if (!parsed.hasMath || !widget.renderMath) return blocks(context);
    // Inline math: load the math face on demand and repaint once it is registered.
    unawaited(MathFontGate.ensureLoaded());
    return ValueListenableBuilder<bool>(
      valueListenable: MathFontGate.ready,
      builder: (context, _, _) => blocks(context),
    );
  }

  Widget _buildBlocks(
    BuildContext context,
    List<MdBlock> blocks,
    Map<String, Object?> refs,
  ) {
    final theme = BistreTheme.of(context);
    return LineSelection(
      child: _buildBlockColumn(
        context,
        theme,
        blocks,
        inQuote: false,
        listDepth: 0,
        cacheFrozenPrefix: widget.isStreaming,
        refsIdentity: refs,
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
    bool cacheFrozenPrefix = false,
    Object? refsIdentity,
  }) {
    final codeGap = widget.compact ? BistreSpacing.s8 : BistreSpacing.s12;
    final bodyGap = tight
        ? BistreSpacing.s4
        : (widget.compact ? BistreSpacing.s4 : BistreSpacing.s8);

    if (cacheFrozenPrefix) {
      final hasSaveCode = widget.onSaveCode != null;
      final refsKey = refsIdentity is Map && refsIdentity.isEmpty
          ? null
          : refsIdentity;
      final cacheKey = (
        theme,
        Directionality.of(context),
        widget.renderMath,
        widget.foldCodeBlocks,
        widget.compact,
        hasSaveCode,
        refsKey,
      );
      if (cacheKey != _frozenCacheKey) {
        _frozenCacheKey = cacheKey;
        _clearFrozenPrefix();
      }
      final frozenLimit = blocks.length > 1 ? blocks.length - 1 : 0;
      if (_frozenBlocks.length > frozenLimit) {
        _frozenBlocks.removeRange(frozenLimit, _frozenBlocks.length);
        _frozenWidgets.removeRange(frozenLimit, _frozenWidgets.length);
      }
    }

    Widget resolveBlock(int i) {
      final block = blocks[i];
      if (!cacheFrozenPrefix || i >= blocks.length - 1) {
        if (cacheFrozenPrefix) MarkdownFolioView.debugStreamBlockBuildCount++;
        return _buildBlock(
          context,
          theme,
          block,
          inQuote: inQuote,
          listDepth: listDepth,
        );
      }
      if (i < _frozenBlocks.length && identical(_frozenBlocks[i], block)) {
        return _frozenWidgets[i];
      }
      MarkdownFolioView.debugStreamBlockBuildCount++;
      final built = KeyedSubtree(
        key: ValueKey<int>(i),
        child: _buildBlock(
          context,
          theme,
          block,
          inQuote: inQuote,
          listDepth: listDepth,
        ),
      );
      if (i < _frozenBlocks.length) {
        _frozenBlocks[i] = block;
        _frozenWidgets[i] = built;
      } else {
        _frozenBlocks.add(block);
        _frozenWidgets.add(built);
      }
      return built;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < blocks.length; i++) ...[
          if (i > 0)
            SizedBox(
              height: _gapBetween(blocks[i - 1], blocks[i], codeGap, bodyGap),
            ),
          resolveBlock(i),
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
      return widget.compact ? BistreSpacing.s8 : BistreSpacing.s12;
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
    final proseStyle = widget.compact || inQuote
        ? BistreTypography.bodyCompact(theme.inkSecondary, config: typo)
        : BistreTypography.bodyProse(theme.inkPrimary, config: typo);
    return switch (block) {
      MdHeading() => _wrapBlockDirection(
        context,
        block.text,
        Semantics(
          header: true,
          child: Padding(
            padding: EdgeInsetsDirectional.only(
              top: widget.compact
                  ? BistreSpacing.s4
                  : (block.level <= 2 ? BistreSpacing.s4 : 2),
            ),
            child: InlineRichText(
              text: block.text,
              baseStyle: _headingStyle(theme, block.level, inQuote: inQuote),
            ),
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
            ? MermaidCanvasView(
                source: block.code,
                onCopySource: _handleCopyCode,
              )
            : FencedCodeCard(
                language: block.language,
                code: (block.sourceBuffer == null && block.sourceRope == null)
                    ? block.code
                    : '',
                sourceBuffer: block.sourceBuffer,
                sourceRope: block.sourceRope,
                codeStart: block.codeStart,
                codeEnd: block.codeEnd,
                onCopyCode: _handleCopyCode,
                onSave: widget.onSaveCode == null ? null : _handleSaveCode,
                startFolded: widget.foldCodeBlocks,
                isOpen: block.open,
              ),
      MdMathBlock() =>
        widget.renderMath && (!block.open || !widget.isStreaming)
            ? MathFolioView(latex: block.latex, onCopyLatex: _handleCopyCode)
            : InkText(
                typedMath(block.latex),
                role: widget.compact
                    ? InkTextRole.bodyCompact
                    : InkTextRole.bodyProse,
                color: widget.compact ? theme.inkSecondary : theme.inkPrimary,
              ),
      MdTable() => GfmTableCard(
        headers: block.headers,
        alignments: block.alignments,
        rows: block.rows,
        rawMarkdown: block.rawMarkdown,
        onCopy: _handleCopyCode,
      ),
      MdDetails() => MdDetailsCard(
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
        InlineRichText(text: block.text, baseStyle: proseStyle),
      ),
    };
  }

  TextStyle _headingStyle(
    BistreThemeData theme,
    int level, {
    required bool inQuote,
  }) {
    final typo = theme.typography;
    final color = widget.compact || inQuote
        ? theme.inkSecondary
        : theme.inkPrimary;
    if (widget.compact || inQuote) {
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
    final itemGap = list.tight
        ? (widget.compact ? 3.0 : 5.0)
        : (widget.compact ? 6.0 : 10.0);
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
        ? TaskCheckbox(checked: item.checked!)
        : ConstrainedBox(
            constraints: BoxConstraints(minWidth: widget.compact ? 16 : 20),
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
}
