import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../design/layout/label_control_layout.dart'
    show BistreMultiChildRenderBox, MultiChildBoxParentData;
import '../../../design/theme/bistre_theme.dart';
import '../feed/streaming_frame_scheduler.dart' show LiveTextRope;

/// Cached highlighted line bands accumulated by `RenderStreamingCodeBlock` for
/// zero-re-tokenization handoff when promoting to `FencedCodeCard`.
final class StreamingCodeSpanCache {
  LiveTextRope? rope;
  int codeStart = 0, completeLineOffset = 0;
  BistreThemeData? theme;
  String language = '';
  final List<({TextSpan span, int lineCount})> bands = [];

  void reset() {
    rope = null;
    codeStart = completeLineOffset = 0;
    theme = null;
    language = '';
    bands.clear();
  }

  bool matchesRope(
    LiveTextRope otherRope,
    int start,
    BistreThemeData otherTheme,
    String otherLanguage,
  ) =>
      bands.isNotEmpty &&
      rope != null &&
      otherRope.sameSource(rope) &&
      codeStart == start &&
      theme == otherTheme &&
      language == otherLanguage;
}

/// Vertical block stack caching committed prefix geometry in O(1).
class StreamingBlockStack extends MultiChildRenderObjectWidget {
  const StreamingBlockStack({
    super.key,
    required this.committedChildCount,
    required this.textScaler,
    required super.children,
  });

  final int committedChildCount;
  final TextScaler textScaler;

  @override
  RenderStreamingBlockStack createRenderObject(BuildContext context) =>
      RenderStreamingBlockStack(
        committedChildCount: committedChildCount,
        textScaler: textScaler,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderStreamingBlockStack renderObject,
  ) => renderObject.update(committedChildCount, textScaler);
}

/// Tracks layout invalidations on an individual block child so
/// [RenderStreamingBlockStack] invalidates its cached prefix only when a
/// committed prefix child itself marks needs layout.
class StreamingBlockSlot extends SingleChildRenderObjectWidget {
  const StreamingBlockSlot({super.key, required super.child});

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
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

/// Prefix-caching [BistreMultiChildRenderBox] for `MarkdownStreamingBody`.
class RenderStreamingBlockStack extends BistreMultiChildRenderBox {
  RenderStreamingBlockStack({
    required int committedChildCount,
    required TextScaler textScaler,
  }) : _committedChildCount = committedChildCount,
       _textScaler = textScaler;

  int _committedChildCount;
  TextScaler _textScaler;
  bool _prefixDirty = false;
  BoxConstraints? _lastChildConstraints;
  int _cachedPrefixCount = 0;
  RenderBox? _lastPrefixChild;
  double _cachedPrefixHeight = 0.0;
  double _cachedPrefixMaxWidth = 0.0;

  @visibleForTesting
  int debugLastLaidOutChildCount = 0;

  @visibleForTesting
  int debugPerformLayoutCount = 0;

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

  void update(int committedChildCount, TextScaler textScaler) {
    if (committedChildCount < _cachedPrefixCount || _textScaler != textScaler) {
      _invalidatePrefix();
    }
    final changed =
        _committedChildCount != committedChildCount ||
        _textScaler != textScaler;
    _committedChildCount = committedChildCount;
    _textScaler = textScaler;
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
    debugPerformLayoutCount++;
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
