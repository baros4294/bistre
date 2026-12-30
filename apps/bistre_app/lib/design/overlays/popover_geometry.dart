import 'dart:math' as math;

import 'package:flutter/painting.dart';

/// Pure-core placement geometry for anchored popovers, side rails, context menus,
/// and hover hints. Operates strictly on immutable viewport and anchor rectangles
/// with zero `BuildContext` or `RenderBox` dependencies.
abstract final class PopoverGeometry {
  /// Caps [preferredWidth] to stay within [viewportWidth] minus symmetric [margin].
  static double popoverWidth({
    required double preferredWidth,
    required double viewportWidth,
    required double margin,
  }) => math.max(0.0, math.min(preferredWidth, viewportWidth - 2.0 * margin));

  /// Horizontal offset shifting an anchored popover of [popoverWidth] back inside
  /// `[margin, viewportWidth - margin]` in both LTR and RTL.
  static double horizontalShift({
    required double anchorLeft,
    required double anchorWidth,
    required double popoverWidth,
    required double viewportWidth,
    required double margin,
    required bool alignStart,
    required bool rtl,
  }) {
    final anchorRight = anchorLeft + anchorWidth;
    final atLeft = alignStart != rtl;
    final placed = atLeft ? anchorLeft : anchorRight - popoverWidth;
    final maxLeft = math.max(margin, viewportWidth - margin - popoverWidth);
    return placed.clamp(margin, maxLeft) - placed;
  }

  /// Resolves above/below direction and max height for an anchored popover within
  /// `[usableTop, usableBottom]`.
  static ({bool openBelow, double maxHeight}) verticalPlacement({
    required double usableTop,
    required double usableBottom,
    required double? anchorTop,
    required double? anchorBottom,
    double? verticalAnchorTop,
    required double preferredMaxHeight,
    required double minAboveBeforeFlip,
    required bool preferAbove,
    required bool preferBelow,
    required double verticalGap,
    required double margin,
  }) {
    if (anchorTop == null || anchorBottom == null) {
      return (
        openBelow: preferBelow,
        maxHeight: math.min(
          preferredMaxHeight,
          math.max(0.0, (usableBottom - usableTop) * 0.7),
        ),
      );
    }
    final aboveTopY = verticalAnchorTop ?? anchorTop;
    final spaceAbove = math.max(0.0, aboveTopY - usableTop - verticalGap);
    final spaceBelow = math.max(
      0.0,
      usableBottom - anchorBottom - margin - verticalGap,
    );
    final openBelow = preferBelow
        ? (spaceBelow >= math.min(preferredMaxHeight, 360.0) ||
              spaceBelow >= spaceAbove)
        : preferAbove
        ? spaceAbove < 140.0 && spaceBelow > spaceAbove
        : spaceAbove < minAboveBeforeFlip && spaceBelow > spaceAbove;
    final avail = openBelow ? spaceBelow : spaceAbove;
    return (
      openBelow: openBelow,
      maxHeight: math.min(preferredMaxHeight, math.max(0.0, avail)),
    );
  }

  /// Places a popover beside a vertical rail anchor, clamped to safe viewport bounds.
  static ({double width, double maxHeight, Offset offset}) sidePlacement({
    required Size viewportSize,
    required EdgeInsets viewportPadding,
    required double keyboardInset,
    required TextDirection direction,
    required Rect? anchorRect,
    required double preferredWidth,
    required double minBesideWidth,
    required double preferredMaxHeight,
    required double gap,
    required double margin,
  }) {
    final rtl = direction == TextDirection.rtl;
    final minX = math.max(margin, viewportPadding.left + margin);
    final maxX = math.max(
      minX,
      viewportSize.width - math.max(margin, viewportPadding.right + margin),
    );
    final fullW = math.max(0.0, maxX - minX);
    final minY = viewportPadding.top + margin;
    final maxY = math.max(
      minY,
      viewportSize.height -
          math.max(viewportPadding.bottom, keyboardInset) -
          margin,
    );
    final maxH = math.min(preferredMaxHeight, math.max(0.0, maxY - minY));
    final baseDx = rtl ? gap : -gap;
    if (anchorRect == null) {
      return (
        width: math.min(preferredWidth, fullW),
        maxHeight: maxH,
        offset: Offset(baseDx, 0.0),
      );
    }
    final beside = rtl
        ? maxX - (anchorRect.right + gap)
        : anchorRect.left - gap - minX;
    final width = math.min(
      preferredWidth,
      beside >= minBesideWidth ? beside : fullW,
    );
    final placedX = rtl
        ? anchorRect.right + gap
        : anchorRect.left - gap - width;
    final clampedX = placedX.clamp(minX, math.max(minX, maxX - width));
    final centerY = anchorRect.center.dy;
    final clampedY = maxY - minY >= maxH
        ? centerY.clamp(minY + maxH / 2.0, maxY - maxH / 2.0)
        : (minY + maxY) / 2.0;
    return (
      width: width,
      maxHeight: maxH,
      offset: Offset(baseDx + clampedX - placedX, clampedY - centerY),
    );
  }

  /// Clamps a pointer-anchored context menu inside [viewportSize] with [margin].
  static Offset contextMenuPosition({
    required Offset pointer,
    required Size viewportSize,
    required Size menuSize,
    required TextDirection direction,
    double margin = 8.0,
  }) {
    double clampAxis(double v, double max) =>
        v.clamp(margin, math.max(margin, max - margin));
    final rawX = direction == TextDirection.rtl
        ? pointer.dx - menuSize.width
        : pointer.dx;
    return Offset(
      clampAxis(rawX, viewportSize.width - menuSize.width),
      clampAxis(pointer.dy, viewportSize.height - menuSize.height),
    );
  }

  /// Clamps a [targetRect]-centered hover hint inside [viewportSize] above or below.
  static Offset hoverHintPosition({
    required Rect targetRect,
    required Size viewportSize,
    required Size hintSize,
    required bool preferAbove,
    required double clearance,
    required double edgeMargin,
  }) {
    final maxX = math.max(
      edgeMargin,
      viewportSize.width - edgeMargin - hintSize.width,
    );
    final dx = (targetRect.center.dx - hintSize.width / 2.0).clamp(
      edgeMargin,
      maxX,
    );
    final belowY = targetRect.bottom + clearance;
    final aboveY = targetRect.top - clearance - hintSize.height;
    final fitsBelow =
        belowY + hintSize.height <= viewportSize.height - edgeMargin;
    final fitsAbove = aboveY >= edgeMargin;
    final rawY = preferAbove
        ? (fitsAbove ? aboveY : belowY)
        : (fitsBelow ? belowY : aboveY);
    final maxY = math.max(
      edgeMargin,
      viewportSize.height - edgeMargin - hintSize.height,
    );
    return Offset(dx, rawY.clamp(edgeMargin, maxY));
  }
}
