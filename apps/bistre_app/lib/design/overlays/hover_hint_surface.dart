import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Viewport edge-clamping layout delegate for [HoverHint] tooltips in LTR and Arabic RTL.
class HoverHintPositionDelegate extends SingleChildLayoutDelegate {
  const HoverHintPositionDelegate({
    required this.targetRect,
    required this.preferAbove,
    required this.clearance,
    required this.edgeMargin,
  });

  final Rect targetRect;
  final bool preferAbove;
  final double clearance, edgeMargin;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        maxWidth: math.min(
          260.0,
          math.max(0.0, constraints.maxWidth - edgeMargin * 2),
        ),
        maxHeight: math.max(0.0, constraints.maxHeight - edgeMargin * 2),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final maxX = math.max(
      edgeMargin,
      size.width - edgeMargin - childSize.width,
    );
    final dx = (targetRect.center.dx - childSize.width / 2).clamp(
      edgeMargin,
      maxX,
    );
    final belowY = targetRect.bottom + clearance;
    final aboveY = targetRect.top - clearance - childSize.height;
    final fitsBelow = belowY + childSize.height <= size.height - edgeMargin;
    final fitsAbove = aboveY >= edgeMargin;
    final rawY = preferAbove
        ? (fitsAbove ? aboveY : belowY)
        : (fitsBelow ? belowY : aboveY);
    final maxY = math.max(
      edgeMargin,
      size.height - edgeMargin - childSize.height,
    );
    return Offset(dx, rawY.clamp(edgeMargin, maxY));
  }

  @override
  bool shouldRelayout(HoverHintPositionDelegate oldDelegate) =>
      oldDelegate.targetRect != targetRect ||
      oldDelegate.preferAbove != preferAbove ||
      oldDelegate.clearance != clearance ||
      oldDelegate.edgeMargin != edgeMargin;
}

/// GPU-composited VSYNC fade + subtle 2 px directional slide-in/out wrapper for [HoverHint].
/// Snaps instantaneously (`0 ms`) under reduced motion with zero `saveLayer`.
class HoverHintMotionSurface extends StatelessWidget {
  const HoverHintMotionSurface({
    super.key,
    required this.progress,
    required this.slideDy,
    required this.reducedMotion,
    required this.child,
  });

  final Animation<double> progress;
  final double slideDy;
  final bool reducedMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reducedMotion) return child;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: progress,
        child: AnimatedBuilder(
          animation: progress,
          child: child,
          builder: (_, inner) => Transform.translate(
            offset: Offset(0, slideDy * (1.0 - progress.value)),
            child: inner,
          ),
        ),
      ),
    );
  }
}
