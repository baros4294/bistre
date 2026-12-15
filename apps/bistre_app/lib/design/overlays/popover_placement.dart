import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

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

  /// Whether at least one anchored popover is currently open.
  static bool get hasOpen => _stack.isNotEmpty;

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
    bool preferAbove = false,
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
    final openBelow = preferAbove
        ? spaceAbove < 140 && spaceBelow > spaceAbove
        : spaceAbove < minAboveBeforeFlip && spaceBelow > spaceAbove;
    final avail = openBelow ? spaceBelow : spaceAbove;
    return (
      openBelow: openBelow,
      maxHeight: math.max(140.0, math.min(preferredMaxHeight, avail)),
    );
  }
}

/// Reusable anchored popover shell owning `LayerLink`, phone scrim, placement math,
/// `FolioFadeSlide`, and elevated `FolioSurface` chrome.
class BistreAnchoredPopover extends StatelessWidget {
  const BistreAnchoredPopover({
    super.key,
    required this.anchorContext,
    required this.link,
    required this.onDismiss,
    required this.preferredWidth,
    required this.child,
    this.minWidth,
    this.preferredMaxHeight = 460,
    this.minAboveBeforeFlip = 360,
    this.alignStart = true,
    this.preferAbove = false,
    this.reduceMotionOverride = false,
    this.padding,
  });

  final BuildContext anchorContext;
  final LayerLink link;
  final VoidCallback onDismiss;
  final double preferredWidth;
  final double? minWidth;
  final double preferredMaxHeight;
  final double minAboveBeforeFlip;
  final bool alignStart;
  final bool preferAbove;
  final bool reduceMotionOverride;
  final EdgeInsetsGeometry? padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final phone = isPhoneWidth(context);
    final maxW = PopoverPlacement.popoverWidthFor(context, preferredWidth);
    final minW = minWidth == null ? maxW : math.min(maxW, minWidth!);
    final shift = PopoverPlacement.popoverShiftFor(
      anchorContext,
      width: maxW,
      alignStart: alignStart,
    );
    final v = PopoverPlacement.verticalPlacementFor(
      anchorContext,
      preferredMaxHeight: preferredMaxHeight,
      minAboveBeforeFlip: minAboveBeforeFlip,
      preferAbove: preferAbove,
    );
    final startEdge = alignStart
        ? (v.openBelow
              ? AlignmentDirectional.bottomStart
              : AlignmentDirectional.topStart)
        : (v.openBelow
              ? AlignmentDirectional.bottomEnd
              : AlignmentDirectional.topEnd);
    final followEdge = alignStart
        ? (v.openBelow
              ? AlignmentDirectional.topStart
              : AlignmentDirectional.bottomStart)
        : (v.openBelow
              ? AlignmentDirectional.topEnd
              : AlignmentDirectional.bottomEnd);

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onDismiss,
            child: phone
                ? ColoredBox(color: theme.scrim.withValues(alpha: 0.45))
                : const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: link,
          showWhenUnlinked: false,
          targetAnchor: startEdge.resolve(dir),
          followerAnchor: followEdge.resolve(dir),
          offset: Offset(shift, v.openBelow ? 8 : -8),
          child: FolioFadeSlide(
            beginOffset: Offset(0, v.openBelow ? -0.06 : 0.06),
            fade: false,
            reduceMotionOverride: reduceMotionOverride,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: minW,
                maxWidth: maxW,
                maxHeight: v.maxHeight,
              ),
              child: FolioSurface(
                tone: FolioTone.elevated,
                borderRadius: BistreRadius.r12,
                padding: padding ?? EdgeInsetsDirectional.zero,
                boxShadow: theme.floatingShadow,
                child: child,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
