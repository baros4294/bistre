import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart' show EngineGroundingSource;
import '../../../bridge/display_frame.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../design/theme/lazy_font_gate.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../platform/host_bridge.dart';
import '../../shell/controller/live_turn_notifier.dart' show LiveTurn;
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import '../timeline/tool_timeline_view.dart' show ToolDiffViewer;
import 'citation_popover.dart';
import 'code_block_surface.dart';
import 'markdown_container_blocks.dart';
import 'markdown_frame_cache.dart';
import 'markdown_inline_spans.dart';
import 'markdown_streaming_body.dart';
import 'markdown_table_card.dart';
import 'math_folio_view.dart';
import 'mermaid_canvas_view.dart';

export 'code_syntax_highlighter.dart' show highlightCodeSpans;
export 'markdown_code_card.dart' show kCodeChunkLines;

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
    this.liveTurnListenable,
    this.sources = const <EngineGroundingSource>[],
    this.reduceMotionOverride = false,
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
  final ValueListenable<LiveTurn?>? liveTurnListenable;
  final List<EngineGroundingSource> sources;
  final bool reduceMotionOverride;

  static const int kMaxCacheBytes = MarkdownFrameCache.kMaxCacheBytes;

  static void clearParseCache() {
    MarkdownFrameCache.clear();
    MarkdownTableColumnCache.clear();
  }

  /// Evicts cached Markdown display frames and table metrics on idle/lifecycle transitions.
  static void evictForIdle() => clearParseCache();

  @visibleForTesting
  static int get debugParseCacheEntries => MarkdownFrameCache.debugEntries;

  @visibleForTesting
  static int get debugParseCacheBytes => MarkdownFrameCache.debugBytes;

  @visibleForTesting
  static int get debugTableWidthCacheEntries =>
      MarkdownTableColumnCache.debugEntries;

  @visibleForTesting
  static void debugClearParseCache() => clearParseCache();

  @visibleForTesting
  static List<DisplayBlock> parseBlocks(
    String source, {
    bool cacheResult = true,
  }) => MarkdownFrameCache.resolve(source, cacheResult: cacheResult).blocks;

  @override
  State<MarkdownFolioView> createState() => _MarkdownFolioViewState();
}

class _MarkdownFolioViewState extends State<MarkdownFolioView> {
  void _openLink(String url) {
    final opener = widget.onOpenLink;
    if (opener != null) {
      opener(url);
      return;
    }
    unawaited(BistreHostBridge.openWebLink(url));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: LazyFontGate.anyReady,
    builder: (context, _) => _buildView(context),
  );

  Widget _buildView(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
    final isRtl = Directionality.maybeOf(context) == TextDirection.rtl;
    final baseStyle = widget.compact
        ? BistreTypography.bodyCompact(
            theme.inkSecondary,
            config: theme.typography,
            isRtl: isRtl,
          )
        : BistreTypography.bodyProse(
            theme.inkPrimary,
            config: theme.typography,
            isRtl: isRtl,
          );
    final gap = widget.compact ? 7.0 : 13.0;
    if (widget.isStreaming) {
      return MarkdownStreamingBody(
        markdown: widget.markdown,
        streamRope: widget.streamRope,
        streamId: widget.streamId,
        streamVersion: widget.streamVersion,
        liveTurnListenable: widget.liveTurnListenable,
        baseStyle: baseStyle,
        gap: gap,
        compact: widget.compact,
        renderMath: widget.renderMath,
        foldCodeBlocks: widget.foldCodeBlocks,
        onCopyCode: widget.onCopyCode,
        onSaveCode: widget.onSaveCode,
        blockBuilder: _buildBlock,
      );
    }
    final rawSource = widget.streamRope?.sliceFrom(0) ?? widget.markdown;
    if (rawSource.trim().isEmpty) return const SizedBox.shrink();

    final frame = MarkdownFrameCache.resolve(rawSource);
    if (frame.blocks.isEmpty) return const SizedBox.shrink();

    final contentDir = frame.contentDir ?? Directionality.of(context);
    return CitationSourcesScope(
      sources: widget.sources,
      onCopyLink: widget.onCopyCode,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: Directionality(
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
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      final rendered = block is HeadingDisplayBlock
          ? _buildHeading(context, theme, l10n, block, isFirst: i == 0)
          : _buildBlock(context, theme, l10n, block, baseStyle, gap: gap);
      if (rendered != null) {
        if (children.isNotEmpty) {
          final isPlate =
              block is CodeDisplayBlock ||
              block is TableDisplayBlock ||
              block is MermaidDisplayBlock ||
              block is LatexDisplayBlock ||
              block is DiffDisplayBlock;
          children.add(SizedBox(height: isPlate ? gap + 2.0 : gap));
        }
        children.add(rendered);
      }
    }
    return children;
  }

  Widget _buildHeading(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    HeadingDisplayBlock block, {
    bool isFirst = false,
  }) {
    final headingDir = block.dir ?? Directionality.maybeOf(context);
    final headingText = buildMarkdownRunRichText(
      context,
      theme,
      l10n,
      block.runs,
      _headingStyle(theme, block.level, isRtl: headingDir == TextDirection.rtl),
      renderMath: widget.renderMath,
      onOpenLink: _openLink,
      dir: block.dir,
    );
    final showRule = block.level == 1 && !widget.compact;
    final topPad = isFirst
        ? 0.0
        : (widget.compact
              ? (block.level <= 2 ? 6.0 : 3.0)
              : switch (block.level) {
                  1 => 16.0,
                  2 => 12.0,
                  3 => 8.0,
                  _ => 4.0,
                });
    return Semantics(
      header: true,
      child: Padding(
        padding: EdgeInsetsDirectional.only(top: topPad),
        child: showRule
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [headingText, const FolioDivider()],
              )
            : headingText,
      ),
    );
  }

  Widget _buildDetails(
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DetailsDisplayBlock block,
    TextStyle baseStyle, {
    required double gap,
  }) => MarkdownDetailsBlock(
    summary: block.summary,
    baseStyle: baseStyle,
    bodyBuilder: (ctx) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: _buildBlockList(
        ctx,
        theme,
        l10n,
        block.blocks,
        baseStyle,
        gap: gap,
      ),
    ),
  );

  Widget? _buildBlock(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block,
    TextStyle baseStyle, {
    required double gap,
  }) => switch (block) {
    HeadingDisplayBlock() => _buildHeading(context, theme, l10n, block),
    ParagraphDisplayBlock(:final runs, :final dir) =>
      runs.isEmpty
          ? null
          : buildMarkdownRunRichText(
              context,
              theme,
              l10n,
              runs,
              baseStyle,
              renderMath: widget.renderMath,
              onOpenLink: _openLink,
              dir: dir,
            ),
    CodeDisplayBlock() when block.isRopeBacked => buildMarkdownRopeCodeSurface(
      block,
      streamRope: widget.streamRope,
      markdown: widget.markdown,
      onCopyCode: widget.onCopyCode,
      onSaveCode: widget.onSaveCode,
      foldCodeBlocks: widget.foldCodeBlocks,
    ),
    CodeDisplayBlock(:final language, :final code, :final isOpen) =>
      RepaintBoundary(
        child: CodeBlockSurface(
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
      reduceMotionOverride: widget.reduceMotionOverride,
    ),
    SvgDisplayBlock(:final source) => CodeBlockSurface(
      language: 'svg',
      code: source,
      onCopyCode: widget.onCopyCode,
      onSave: widget.onSaveCode,
    ),
    LatexDisplayBlock(:final expression) =>
      widget.renderMath
          ? MathFolioView(
              latex: expression,
              onCopyLatex: widget.onCopyCode,
              reduceMotionOverride: widget.reduceMotionOverride,
            )
          : CodeBlockSurface(
              language: 'tex',
              code: expression,
              onCopyCode: widget.onCopyCode,
            ),
    BlockQuoteDisplayBlock(:final callout, :final blocks) =>
      buildMarkdownBlockQuote(
        context,
        theme,
        l10n,
        callout: callout,
        blocks: blocks,
        baseStyle: baseStyle,
        gap: gap,
        blockBuilder: _buildBlock,
      ),
    DetailsDisplayBlock() => _buildDetails(
      theme,
      l10n,
      block,
      baseStyle,
      gap: gap,
    ),
    ListDisplayBlock(:final ordered, :final start, :final items) =>
      buildMarkdownList(
        context,
        theme,
        l10n,
        ordered: ordered,
        start: start,
        items: items,
        baseStyle: baseStyle,
        gap: gap,
        blockBuilder: _buildBlock,
      ),
    TableDisplayBlock() => MarkdownTableCard(
      block: block,
      renderMath: widget.renderMath,
      onCopyCode: widget.onCopyCode,
      onOpenLink: _openLink,
    ),
    DividerDisplayBlock() => _buildSectionRule(theme),
  };

  Widget _buildSectionRule(BistreThemeData theme) {
    final fleuronColor = theme.reducedEffects
        ? theme.borderControl
        : theme.accentBrass.withValues(alpha: theme.isDark ? 0.62 : 0.56);
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(vertical: 10),
      child: Row(
        children: [
          const Expanded(child: FolioDivider()),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(horizontal: 10),
            child: CustomPaint(
              size: const Size(7, 7),
              painter: _EditorialFleuronPainter(color: fleuronColor),
            ),
          ),
          const Expanded(child: FolioDivider()),
        ],
      ),
    );
  }

  TextStyle _headingStyle(
    BistreThemeData theme,
    int level, {
    required bool isRtl,
  }) => switch (level) {
    1 => BistreTypography.titleLarge(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: isRtl,
    ),
    2 => BistreTypography.titleMedium(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: isRtl,
    ),
    3 => BistreTypography.bodyProse(
      theme.inkPrimary,
      config: theme.typography,
      isRtl: isRtl,
    ).copyWith(fontWeight: FontWeight.w600),
    _ => BistreTypography.labelStrong(
      theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary,
      config: theme.typography,
      isRtl: isRtl,
    ),
  };
}

final class _EditorialFleuronPainter extends CustomPainter {
  const _EditorialFleuronPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isFinite || size.isEmpty) return;
    final cx = size.width * 0.5;
    final cy = size.height * 0.5;
    final half = size.shortestSide * 0.5;
    final diamond = Path()
      ..moveTo(cx, cy - half)
      ..lineTo(cx + half, cy)
      ..lineTo(cx, cy + half)
      ..lineTo(cx - half, cy)
      ..close();
    canvas.drawPath(diamond, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_EditorialFleuronPainter oldDelegate) =>
      oldDelegate.color != color;
}
