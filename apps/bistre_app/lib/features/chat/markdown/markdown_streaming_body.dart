import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../bridge/display_frame.dart';
import '../../../design/layout/label_control_layout.dart'
    show BistreMultiChildRenderBox, MultiChildBoxParentData;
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
  int _builtCommittedCount = 0;
  Object? _committedVisualKey;

  @override
  void dispose() {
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
      _appendStreamingBlockWidget(
        _committedWidgets,
        innerContext,
        theme,
        l10n,
        blocks[i],
        index: i,
      );
    }
    _builtCommittedCount = committedCount;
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
    final blockKey = ValueKey<String>(
      'streaming_block:$index:${block.runtimeType}',
    );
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
    target.add(_StreamingBlockSlot(key: blockKey, child: w));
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
    final textScaler = MediaQuery.textScalerOf(context);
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
            final children = List<Widget>.of(_committedWidgets);
            for (var i = _tracker.committedCount; i < blocks.length; i++) {
              _appendStreamingBlockWidget(
                children,
                innerContext,
                theme,
                l10n,
                blocks[i],
                index: i,
              );
            }
            if (children.isEmpty) return const SizedBox.shrink();
            return LineSelection(
              key: ValueKey<String?>(l10n?.activeLocale),
              appendOrder: true,
              child: StreamingBlockStack(
                committedChildCount: _committedWidgets.length,
                textScaler: textScaler,
                streamVersion: widget.streamVersion,
                children: children,
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Unified vertical block stack keeping committed and live tail blocks under one
/// parent so fence close never reparents `FencedCodeCard` and steady-state layout
/// resumes from the cached committed prefix height in O(1).
class StreamingBlockStack extends MultiChildRenderObjectWidget {
  const StreamingBlockStack({
    super.key,
    required this.committedChildCount,
    required this.textScaler,
    required this.streamVersion,
    required super.children,
  });

  final int committedChildCount;
  final TextScaler textScaler;
  final int streamVersion;

  @override
  RenderStreamingBlockStack createRenderObject(BuildContext context) =>
      RenderStreamingBlockStack(
        committedChildCount: committedChildCount,
        textScaler: textScaler,
        streamVersion: streamVersion,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderStreamingBlockStack renderObject,
  ) => renderObject.update(committedChildCount, textScaler, streamVersion);
}

/// Tracks layout invalidations on an individual block child so
/// [RenderStreamingBlockStack] invalidates its cached prefix only when a
/// committed prefix child itself marks needs layout.
class _StreamingBlockSlot extends SingleChildRenderObjectWidget {
  const _StreamingBlockSlot({super.key, required super.child});

  @override
  _RenderStreamingBlockSlot createRenderObject(BuildContext context) =>
      _RenderStreamingBlockSlot();
}

class _RenderStreamingBlockSlot extends RenderProxyBox {
  @override
  void markNeedsLayout() {
    if (parent case final RenderStreamingBlockStack stack) {
      stack.markChildDirty(this);
    }
    super.markNeedsLayout();
  }
}

class _StreamingBlockParentData extends MultiChildBoxParentData {
  int childIndex = -1;
}

/// Prefix-caching [BistreMultiChildRenderBox] for [MarkdownStreamingBody].
class RenderStreamingBlockStack extends BistreMultiChildRenderBox {
  RenderStreamingBlockStack({
    required int committedChildCount,
    required TextScaler textScaler,
    required int streamVersion,
  }) : _committedChildCount = committedChildCount,
       _textScaler = textScaler,
       _streamVersion = streamVersion;

  int _committedChildCount;
  TextScaler _textScaler;
  int _streamVersion;
  bool _prefixDirty = false;
  BoxConstraints? _lastChildConstraints;
  int _cachedPrefixCount = 0;
  RenderBox? _lastPrefixChild;
  double _cachedPrefixHeight = 0.0;
  double _cachedPrefixMaxWidth = 0.0;

  @visibleForTesting
  int debugLastLaidOutChildCount = 0;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _StreamingBlockParentData) {
      child.parentData = _StreamingBlockParentData();
    }
  }

  void markChildDirty(RenderBox child) {
    final idx = (child.parentData as _StreamingBlockParentData?)?.childIndex;
    if (idx != null && idx >= 0 && idx < _cachedPrefixCount) {
      _prefixDirty = true;
    }
  }

  void update(
    int committedChildCount,
    TextScaler textScaler,
    int streamVersion,
  ) {
    if (committedChildCount < _cachedPrefixCount || _textScaler != textScaler) {
      _invalidatePrefix();
    }
    final changed =
        _committedChildCount != committedChildCount ||
        _textScaler != textScaler ||
        _streamVersion != streamVersion;
    _committedChildCount = committedChildCount;
    _textScaler = textScaler;
    _streamVersion = streamVersion;
    if (changed) markNeedsLayout();
  }

  void _invalidatePrefix() {
    _cachedPrefixCount = 0;
    _lastPrefixChild = null;
    _cachedPrefixHeight = _cachedPrefixMaxWidth = 0.0;
    _prefixDirty = false;
  }

  @override
  void remove(RenderBox child) {
    _invalidatePrefix();
    super.remove(child);
  }

  @override
  void move(RenderBox child, {RenderBox? after}) {
    _invalidatePrefix();
    super.move(child, after: after);
  }

  @override
  void performLayout() {
    final childConstraints = constraints.hasBoundedWidth
        ? BoxConstraints.tightFor(width: constraints.maxWidth)
        : BoxConstraints(maxWidth: constraints.maxWidth);
    final canResume =
        !_prefixDirty &&
        _lastChildConstraints == childConstraints &&
        _cachedPrefixCount > 0 &&
        _cachedPrefixCount <= _committedChildCount &&
        _lastPrefixChild != null &&
        _lastPrefixChild!.parent == this;
    if (!canResume) _invalidatePrefix();
    _prefixDirty = false;

    var child = canResume ? childAfter(_lastPrefixChild!) : firstChild;
    var index = _cachedPrefixCount;
    var y = _cachedPrefixHeight;
    var maxW = _cachedPrefixMaxWidth;
    var laidOut = 0;
    while (child != null) {
      child.layout(childConstraints, parentUsesSize: true);
      final pd = child.parentData! as _StreamingBlockParentData;
      pd.offset = Offset(0.0, y);
      pd.childIndex = index;
      y += child.size.height;
      maxW = math.max(maxW, child.size.width);
      index++;
      laidOut++;
      if (index == _committedChildCount) {
        _cachedPrefixCount = index;
        _lastPrefixChild = child;
        _cachedPrefixHeight = y;
        _cachedPrefixMaxWidth = maxW;
      }
      child = childAfter(child);
    }
    _lastChildConstraints = childConstraints;
    debugLastLaidOutChildCount = laidOut;
    size = constraints.constrain(Size(maxW, y));
  }
}
