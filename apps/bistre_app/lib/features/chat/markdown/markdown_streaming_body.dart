import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/layout/line_selection.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../feed/search_highlight_spans.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;
import 'markdown_code_card.dart';
import 'streaming_markdown_tracker.dart';

/// Callback that renders a single projected [DisplayBlock] within a folio body.
typedef MarkdownBlockBuilder = Widget? Function(
  BuildContext context,
  BistreThemeData theme,
  BistreLocalizationController? l10n,
  DisplayBlock block,
  TextStyle baseStyle, {
  required double gap,
});

/// Builds a rope-backed [FencedCodeCard] wrapped in a [RepaintBoundary] and
/// semantics container so streamed code fences avoid flattening the full rope.
Widget buildMarkdownRopeCodeCard(
  CodeDisplayBlock block, {
  Key? key,
  required LiveTextRope? streamRope,
  required String markdown,
  required ValueChanged<String> onCopyCode,
  required void Function(String code, String language)? onSaveCode,
  required bool foldCodeBlocks,
}) => RepaintBoundary(
  key: key,
  child: Semantics(
    container: true,
    child: FencedCodeCard(
      language: block.language,
      code: '',
      sourceRope: streamRope,
      sourceBuffer: streamRope == null ? markdown : null,
      codeStart: block.codeStartUtf16,
      codeEnd: block.codeEndUtf16,
      onCopyCode: onCopyCode,
      onSave: onSaveCode,
      startFolded: foldCodeBlocks,
      isOpen: block.isOpen,
    ),
  ),
);

/// Incremental streaming Markdown renderer backed by [StreamingMarkdownTracker]
/// and committed prefix widget caching.
class MarkdownStreamingBody extends StatefulWidget {
  const MarkdownStreamingBody({
    super.key,
    required this.markdown,
    required this.streamRope,
    required this.streamId,
    required this.streamVersion,
    required this.baseStyle,
    required this.gap,
    required this.compact,
    required this.renderMath,
    required this.foldCodeBlocks,
    required this.onCopyCode,
    required this.onSaveCode,
    required this.blockBuilder,
  });

  final String markdown;
  final LiveTextRope? streamRope;
  final Object? streamId;
  final int streamVersion;
  final TextStyle baseStyle;
  final double gap;
  final bool compact;
  final bool renderMath;
  final bool foldCodeBlocks;
  final ValueChanged<String> onCopyCode;
  final void Function(String code, String language)? onSaveCode;
  final MarkdownBlockBuilder blockBuilder;

  @override
  State<MarkdownStreamingBody> createState() => _MarkdownStreamingBodyState();
}

class _MarkdownStreamingBodyState extends State<MarkdownStreamingBody> {
  final StreamingMarkdownTracker _tracker = StreamingMarkdownTracker();
  final List<Widget> _committedWidgets = <Widget>[];
  final Map<int, GlobalKey> _codeBlockKeys = <int, GlobalKey>{};
  Widget _committedSubtree = const SizedBox.shrink();
  int _builtCommittedCount = 0;
  Object? _committedVisualKey;

  @override
  void dispose() {
    _codeBlockKeys.clear();
    _tracker.dispose();
    super.dispose();
  }

  Widget? _buildStreamingBlock(
    BuildContext context,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block, {
    required Key key,
  }) {
    if (block is CodeDisplayBlock) {
      return block.isRopeBacked
          ? buildMarkdownRopeCodeCard(
              block,
              key: key,
              streamRope: widget.streamRope,
              markdown: widget.markdown,
              onCopyCode: widget.onCopyCode,
              onSaveCode: widget.onSaveCode,
              foldCodeBlocks: widget.foldCodeBlocks,
            )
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
    final rendered = widget.blockBuilder(
      context,
      theme,
      l10n,
      block,
      widget.baseStyle,
      gap: widget.gap,
    );
    return rendered == null
        ? null
        : RepaintBoundary(
            key: key,
            child: Semantics(container: true, child: rendered),
          );
  }

  void _syncCommittedPrefix(
    BuildContext innerContext,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    TextDirection contentDir, {
    required bool didReset,
  }) {
    final hasSearch = SearchHighlightScope.maybeOf(innerContext) != null;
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
    var committedChanged = false;
    if (didReset || committedCount < _builtCommittedCount) {
      _codeBlockKeys.clear();
    }
    if (didReset ||
        hasSearch ||
        _committedVisualKey != visualKey ||
        committedCount < _builtCommittedCount) {
      _committedWidgets.clear();
      _builtCommittedCount = 0;
      _committedVisualKey = hasSearch ? null : visualKey;
      committedChanged = true;
    }
    final blocks = _tracker.blocks;
    for (var i = _builtCommittedCount; i < committedCount; i++) {
      _appendStreamingBlockWidget(
        _committedWidgets,
        innerContext,
        theme,
        l10n,
        blocks[i],
        index: i,
      );
      committedChanged = true;
    }
    _builtCommittedCount = committedCount;
    if (committedChanged) {
      _committedSubtree = _committedWidgets.isEmpty
          ? const SizedBox.shrink()
          : RepaintBoundary(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: List<Widget>.unmodifiable(_committedWidgets),
              ),
            );
    }
  }

  void _appendStreamingBlockWidget(
    List<Widget> target,
    BuildContext innerContext,
    BistreThemeData theme,
    BistreLocalizationController? l10n,
    DisplayBlock block, {
    required int index,
    bool leadingGap = false,
  }) {
    final Key blockKey = block is CodeDisplayBlock
        ? _codeBlockKeys.putIfAbsent(index, GlobalKey.new)
        : ValueKey<String>('streaming_block:$index:${block.runtimeType}');
    final w = _buildStreamingBlock(
      innerContext,
      theme,
      l10n,
      block,
      key: blockKey,
    );
    if (w == null) return;
    if (leadingGap || target.isNotEmpty) {
      target.add(
        SizedBox(key: ValueKey<String>('gap:$index'), height: widget.gap),
      );
    }
    target.add(w);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.maybeOf(context);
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
            _syncCommittedPrefix(
              innerContext,
              theme,
              l10n,
              contentDir,
              didReset: didReset,
            );
            final blocks = _tracker.blocks;
            final tailChildren = <Widget>[];
            for (var i = _tracker.committedCount; i < blocks.length; i++) {
              _appendStreamingBlockWidget(
                tailChildren,
                innerContext,
                theme,
                l10n,
                blocks[i],
                index: i,
                leadingGap:
                    tailChildren.isEmpty && _committedWidgets.isNotEmpty,
              );
            }
            return LineSelection(
              key: ValueKey<String?>(l10n?.activeLocale),
              appendOrder: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  LineSelection(
                    appendOrder: true,
                    slotOrder: 0,
                    child: _committedSubtree,
                  ),
                  if (tailChildren.isNotEmpty)
                    LineSelection(
                      slotOrder: 1,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: tailChildren,
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
