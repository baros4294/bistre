import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Shared LIFO registry of currently open anchored popovers so Android Back and Escape
/// dismiss the topmost popover before closing panels or exiting the app.
abstract final class AnchoredPopoverRegistry {
  static final List<VoidCallback> _stack = <VoidCallback>[];

  /// Registers [onDismiss] as the topmost active popover.
  static void register(VoidCallback onDismiss) {
    _stack.remove(onDismiss);
    _stack.add(onDismiss);
  }

  /// Removes [onDismiss] when a popover closes or disposes.
  static void unregister(VoidCallback onDismiss) {
    _stack.remove(onDismiss);
  }

  /// Dismisses the topmost open popover and returns `true`, or `false` if none are open.
  static bool dismissTop() {
    if (_stack.isEmpty) return false;
    final top = _stack.removeLast();
    top();
    return true;
  }
}

/// Keeps an anchored popover on screen: a popover that starts (or ends) at its trigger can run
/// past the window edge on a phone. [popoverWidthFor] caps the width to the window, and
/// [popoverShiftFor] returns the horizontal offset that moves the popover back inside.
abstract final class PopoverPlacement {
  /// Space kept between a popover and the window edge.
  static const double margin = 12;

  /// [preferred] capped to the window width less the margins.
  static double popoverWidthFor(BuildContext context, double preferred) =>
      math.max(
        0,
        math.min(preferred, MediaQuery.sizeOf(context).width - 2 * margin),
      );

  /// Horizontal offset for a popover of [width] whose start ([alignStart]) or end edge is
  /// aligned with the same edge of the trigger owning [anchor], so it stays fully on screen.
  /// Zero until the trigger has been laid out.
  static double popoverShiftFor(
    BuildContext anchor, {
    required double width,
    required bool alignStart,
  }) {
    final box = anchor.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return 0;
    final screen = MediaQuery.sizeOf(anchor).width;
    final rtl = Directionality.of(anchor) == TextDirection.rtl;
    final left = box.localToGlobal(Offset.zero).dx;
    final right = left + box.size.width;
    // The popover's left edge as anchored.
    final atLeft = alignStart != rtl;
    final placed = atLeft ? left : right - width;
    final maxLeft = math.max(margin, screen - margin - width);
    final clamped = placed.clamp(margin, maxLeft);
    return clamped - placed;
  }

  /// Vertical placement for a popover anchored to [anchor]: opens above by default, or
  /// flips below when the trigger sits near the middle/top of the window (e.g. centered
  /// empty-chat composer) with more room underneath, and caps height to stay clear of the
  /// soft keyboard (`viewInsets.bottom`) and status bar (`padding.top`).
  static ({bool openBelow, double maxHeight}) verticalPlacementFor(
    BuildContext anchor, {
    double preferredMaxHeight = 460,
    double minAboveBeforeFlip = 360,
  }) {
    final mq = MediaQuery.of(anchor);
    final screenH = mq.size.height;
    final usableBottom = screenH - mq.viewInsets.bottom - mq.padding.bottom;
    final usableTop = mq.padding.top + margin;
    final box = anchor.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) {
      return (
        openBelow: false,
        maxHeight: math.max(
          140.0,
          math.min(preferredMaxHeight, (usableBottom - usableTop) * 0.7),
        ),
      );
    }
    final topY = box.localToGlobal(Offset.zero).dy;
    final bottomY = topY + box.size.height;
    final spaceAbove = math.max(0.0, topY - usableTop - 8);
    final spaceBelow = math.max(0.0, usableBottom - bottomY - margin - 8);
    final openBelow =
        spaceAbove < minAboveBeforeFlip && spaceBelow > spaceAbove;
    final avail = openBelow ? spaceBelow : spaceAbove;
    return (
      openBelow: openBelow,
      maxHeight: math.max(140.0, math.min(preferredMaxHeight, avail)),
    );
  }
}
