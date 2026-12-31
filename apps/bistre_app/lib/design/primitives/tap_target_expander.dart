import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';

/// Whether this is a touch-first platform (phone or tablet), where keyboard hints are noise.
bool get isTouchPlatform =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// Smallest tap area for a control: 48 dp on touch screens, 40 px with a pointer.
double get minTapTarget => isTouchPlatform ? 48 : 40;

/// Whether [context] uses touch ergonomics (phone/tablet `< 900 dp`, or touch
/// platforms below the wide desktop class `>= 1200 dp`).
bool isTouchErgonomicsFor(BuildContext context) =>
    ViewportLayoutScope.isTouchViewportOf(context) ||
    (isTouchPlatform &&
        ViewportLayoutScope.windowClassOf(context) != BistreWindowClass.large);

/// Ergonomic hit target size for [context]: `48 dp` (`44 dp` compact) on touch
/// viewports and tablets, and `40 px` (`32 px` compact) on desktop pointers.
double minTapTargetFor(BuildContext context, {bool compact = false}) {
  if (isTouchErgonomicsFor(context)) return compact ? 44.0 : 48.0;
  return compact ? 32.0 : 40.0;
}

/// Wraps [child] in a [TapTargetExpander] whose hit area tracks [minTapTargetFor]
/// without subscribing parent widgets to viewport width breakpoint crossings.
class AdaptiveTapTarget extends StatelessWidget {
  const AdaptiveTapTarget({
    super.key,
    required this.child,
    this.compact = false,
  });

  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) => TapTargetExpander(
    minSize: minTapTargetFor(context, compact: compact),
    child: child,
  );
}

/// Accepts taps within a [minSize] square centred on its child, while laying out and painting
/// at the child's own size, so small icons get a full tap area without growing their rows.
class TapTargetExpander extends SingleChildRenderObjectWidget {
  const TapTargetExpander({super.key, required this.minSize, super.child});

  final double minSize;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderTapTargetExpander(minSize);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderTapTargetExpander renderObject,
  ) {
    renderObject.minSize = minSize;
  }
}

class _RenderTapTargetExpander extends RenderProxyBox {
  _RenderTapTargetExpander(this.minSize);

  double minSize;

  /// Every expander on screen, so a widened target yields to a nearer control.
  static final Set<_RenderTapTargetExpander> _live = {};

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _live.add(this);
  }

  @override
  void detach() {
    _live.remove(this);
    super.detach();
  }

  Rect _area(Rect box) {
    final extraX = ((minSize - box.width) / 2).clamp(0.0, double.infinity);
    final extraY = ((minSize - box.height) / 2).clamp(0.0, double.infinity);
    return Rect.fromLTRB(
      box.left - extraX,
      box.top - extraY,
      box.right + extraX,
      box.bottom + extraY,
    );
  }

  @override
  Rect get semanticBounds => _area(Offset.zero & size);

  Rect get _globalBox =>
      MatrixUtils.transformRect(getTransformTo(null), Offset.zero & size);

  /// The row or wrap that lays this control out beside its neighbours.
  RenderObject? get _row {
    RenderObject? node = parent;
    for (var depth = 0; depth < 12 && node != null; depth++) {
      if (node is RenderFlex || node is RenderWrap) return node;
      node = node.parent;
    }
    return null;
  }

  /// Whether a neighbour in the same row holds [global] in its own box, or is nearer to it.
  bool _nearerControlAt(Offset global) {
    final row = _row;
    if (row == null) return false;
    final mine = _distance(_globalBox, global);
    for (final other in _live) {
      if (identical(other, this) || !other.hasSize || other._row != row) {
        continue;
      }
      final box = other._globalBox;
      if (box.contains(global)) return true;
      if (other._area(box).contains(global) && _distance(box, global) < mine) {
        return true;
      }
    }
    return false;
  }

  static double _distance(Rect box, Offset p) =>
      (p -
              Offset(
                p.dx.clamp(box.left, box.right),
                p.dy.clamp(box.top, box.bottom),
              ))
          .distance;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (size.isEmpty) return false;
    final box = Offset.zero & size;
    if (!_area(box).contains(position)) return false;
    if (!box.contains(position) && _nearerControlAt(localToGlobal(position))) {
      return false;
    }
    // Route the tap to the child's nearest point so its gesture handlers fire.
    final inside = Offset(
      position.dx.clamp(0.0, math.max(0.0, size.width - 0.01)),
      position.dy.clamp(0.0, math.max(0.0, size.height - 0.01)),
    );
    if (hitTestChildren(result, position: inside) || hitTestSelf(inside)) {
      result.add(BoxHitTestEntry(this, inside));
      return true;
    }
    return false;
  }
}
