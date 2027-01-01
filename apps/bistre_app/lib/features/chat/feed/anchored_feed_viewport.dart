import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Cache extent (in logical pixels) pre-laid out beyond the feed viewport so
/// streaming growth up to this height anchors in a single viewport layout pass.
const double kFeedScrollCacheExtent = 420.0;

/// Callback deciding whether a feed scroll position should stay anchored to
/// `maxScrollExtent` when content or viewport dimensions change.
typedef ShouldAnchorToBottom = bool Function(
  ScrollMetrics oldPosition,
  ScrollMetrics newPosition,
);

/// `ScrollController` creating [AnchoredFeedScrollPosition] for `FolioMessageFeed`.
class AnchoredFeedScrollController extends ScrollController {
  AnchoredFeedScrollController({required this.shouldAnchorToBottom});

  final ShouldAnchorToBottom shouldAnchorToBottom;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => AnchoredFeedScrollPosition(
    physics: physics,
    context: context,
    initialPixels: initialScrollOffset,
    keepScrollOffset: keepScrollOffset,
    oldPosition: oldPosition,
    debugLabel: debugLabel,
    shouldAnchorToBottom: shouldAnchorToBottom,
  );
}

/// Bottom-anchored scroll position that coordinates with [RenderAnchoredFeedViewport]
/// to absorb streaming growth within [kFeedScrollCacheExtent] in one layout pass.
class AnchoredFeedScrollPosition extends ScrollPositionWithSingleContext {
  AnchoredFeedScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
    required this.shouldAnchorToBottom,
  });

  final ShouldAnchorToBottom shouldAnchorToBottom;

  double _singlePassMaxDelta = 0.0;
  double _pendingSinglePassDelta = 0.0;

  void beginSinglePassLayout(double maxDelta) {
    _singlePassMaxDelta = maxDelta;
    _pendingSinglePassDelta = 0.0;
  }

  double consumeSinglePassDelta() {
    final delta = _pendingSinglePassDelta;
    _pendingSinglePassDelta = 0.0;
    return delta;
  }

  void endSinglePassLayout() {
    _singlePassMaxDelta = 0.0;
    _pendingSinglePassDelta = 0.0;
  }

  @override
  bool correctForNewDimensions(
    ScrollMetrics oldPosition,
    ScrollMetrics newPosition,
  ) {
    if (shouldAnchorToBottom(oldPosition, newPosition) &&
        !(activity?.isScrolling ?? false) &&
        newPosition.maxScrollExtent - pixels > 0.5) {
      final delta = newPosition.maxScrollExtent - pixels;
      final canSinglePass =
          _singlePassMaxDelta > 0.0 &&
          delta <= _singlePassMaxDelta &&
          (newPosition.viewportDimension - oldPosition.viewportDimension)
                  .abs() <=
              0.5 &&
          (oldPosition.maxScrollExtent - pixels).abs() <= 0.5;
      correctPixels(newPosition.maxScrollExtent);
      if (canSinglePass) {
        _pendingSinglePassDelta = delta;
        return true;
      }
      return false;
    }
    return super.correctForNewDimensions(oldPosition, newPosition);
  }
}

/// `CustomScrollView` subclass whose viewport uses [AnchoredFeedViewport] for
/// single-pass bottom-anchored streaming layout while keeping natural child order.
class AnchoredFeedScrollView extends CustomScrollView {
  const AnchoredFeedScrollView({
    super.key,
    super.controller,
    super.scrollCacheExtent = const ScrollCacheExtent.pixels(
      kFeedScrollCacheExtent,
    ),
    this.singlePassMaxDelta = kFeedScrollCacheExtent,
    super.slivers,
  });

  final double singlePassMaxDelta;

  @override
  Widget buildViewport(
    BuildContext context,
    ViewportOffset offset,
    AxisDirection axisDirection,
    List<Widget> slivers,
  ) => AnchoredFeedViewport(
    axisDirection: axisDirection,
    offset: offset,
    slivers: slivers,
    scrollCacheExtent: scrollCacheExtent,
    center: center,
    anchor: anchor,
    paintOrder: paintOrder,
    clipBehavior: clipBehavior,
    singlePassMaxDelta: singlePassMaxDelta,
  );
}

/// `Viewport` creating [RenderAnchoredFeedViewport].
class AnchoredFeedViewport extends Viewport {
  AnchoredFeedViewport({
    super.key,
    super.axisDirection,
    super.crossAxisDirection,
    super.anchor,
    required super.offset,
    super.center,
    super.scrollCacheExtent,
    super.paintOrder,
    super.clipBehavior,
    super.slivers,
    this.singlePassMaxDelta = kFeedScrollCacheExtent,
  });

  final double singlePassMaxDelta;

  @override
  RenderAnchoredFeedViewport createRenderObject(BuildContext context) =>
      RenderAnchoredFeedViewport(
        axisDirection: axisDirection,
        crossAxisDirection:
            crossAxisDirection ??
            Viewport.getDefaultCrossAxisDirection(context, axisDirection),
        anchor: anchor,
        offset: offset,
        scrollCacheExtent: scrollCacheExtent,
        paintOrder: paintOrder,
        clipBehavior: clipBehavior,
        singlePassMaxDelta: singlePassMaxDelta,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderAnchoredFeedViewport renderObject,
  ) {
    super.updateRenderObject(context, renderObject);
    renderObject.singlePassMaxDelta = singlePassMaxDelta;
  }
}

/// `RenderViewport` subclass that absorbs streaming bottom-anchor growth within
/// [singlePassMaxDelta] in a single `layoutChildSequence` pass by shifting each
/// sliver's [SliverPhysicalParentData.paintOffset] after [AnchoredFeedScrollPosition]
/// advances `pixels` and returns `true` from `applyContentDimensions`.
class RenderAnchoredFeedViewport extends RenderViewport {
  RenderAnchoredFeedViewport({
    super.axisDirection,
    required super.crossAxisDirection,
    required super.offset,
    super.anchor,
    super.children,
    super.center,
    super.scrollCacheExtent,
    super.paintOrder,
    super.clipBehavior,
    double singlePassMaxDelta = kFeedScrollCacheExtent,
  }) : _singlePassMaxDelta = singlePassMaxDelta;

  double _singlePassMaxDelta;
  int _layoutPassCount = 0;
  bool _hitTestReconcileScheduled = false;

  @visibleForTesting
  int debugLastLayoutPassCount = 0;

  double get singlePassMaxDelta => _singlePassMaxDelta;
  set singlePassMaxDelta(double value) {
    if (_singlePassMaxDelta == value) return;
    _singlePassMaxDelta = value;
    markNeedsLayout();
  }

  @override
  double layoutChildSequence({
    required RenderSliver? child,
    required double scrollOffset,
    required double overlap,
    required double layoutOffset,
    required double remainingPaintExtent,
    required double mainAxisExtent,
    required double crossAxisExtent,
    required GrowthDirection growthDirection,
    required RenderSliver? Function(RenderSliver child) advance,
    required double remainingCacheExtent,
    required double cacheOrigin,
  }) {
    _layoutPassCount++;
    return super.layoutChildSequence(
      child: child,
      scrollOffset: scrollOffset,
      overlap: overlap,
      layoutOffset: layoutOffset,
      remainingPaintExtent: remainingPaintExtent,
      mainAxisExtent: mainAxisExtent,
      crossAxisExtent: crossAxisExtent,
      growthDirection: growthDirection,
      advance: advance,
      remainingCacheExtent: remainingCacheExtent,
      cacheOrigin: cacheOrigin,
    );
  }

  @override
  void performLayout() {
    _layoutPassCount = 0;
    final anchoredPos = offset is AnchoredFeedScrollPosition
        ? offset as AnchoredFeedScrollPosition
        : null;
    anchoredPos?.beginSinglePassLayout(_singlePassMaxDelta);
    try {
      super.performLayout();
      final delta = anchoredPos?.consumeSinglePassDelta() ?? 0.0;
      if (delta != 0.0) {
        _shiftSliverPaintOffsets(delta);
        // Single-pass paint shifts leave sliver hitTestExtent at the pre-shift
        // scrollOffset; reconcile on the next frame so newly revealed controls
        // (such as Tool Approval buttons) are immediately hit-testable.
        _scheduleHitTestReconcile();
      }
    } finally {
      anchoredPos?.endSinglePassLayout();
      debugLastLayoutPassCount = _layoutPassCount;
    }
  }

  void _scheduleHitTestReconcile() {
    if (_hitTestReconcileScheduled) return;
    _hitTestReconcileScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _hitTestReconcileScheduled = false;
      if (attached) markNeedsLayout();
    });
  }

  void _shiftSliverPaintOffsets(double delta) {
    final shift = switch (axisDirection) {
      AxisDirection.down => Offset(0.0, -delta),
      AxisDirection.up => Offset(0.0, delta),
      AxisDirection.right => Offset(-delta, 0.0),
      AxisDirection.left => Offset(delta, 0.0),
    };
    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as SliverPhysicalParentData;
      parentData.paintOffset += shift;
      child = childAfter(child);
    }
  }
}
