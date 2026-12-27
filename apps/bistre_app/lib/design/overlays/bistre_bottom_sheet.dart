import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../motion/bistre_motion_widgets.dart';
import '../motion/disclosure_reveal.dart' show CriticallyDampedSpringSimulation;
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Architectural editorial bottom sheet with top grab-handle rubric, 1 px top hairline,
/// safe-area insets, keyboard lift, and critically damped 60/120 Hz drag-to-dismiss detents.
class BistreBottomSheet extends StatefulWidget {
  const BistreBottomSheet({
    super.key,
    required this.onDismiss,
    required this.child,
    this.header,
    this.footer,
    this.showDivider = false,
    this.maxHeight,
    this.padding = const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 16),
    this.reduceMotionOverride = false,
    this.debugLabel = 'bottom_sheet',
    this.registerInPopoverRegistry = false,
  });

  final VoidCallback? onDismiss;
  final Widget child;
  final Widget? header, footer;
  final bool showDivider, reduceMotionOverride, registerInPopoverRegistry;
  final double? maxHeight;
  final EdgeInsetsGeometry padding;
  final String debugLabel;

  /// Downward flick velocity threshold (logical px/s) that commits dismissal.
  static const double flingDismissVelocityPxPerSec = 420.0;

  /// Fractional sheet height drag threshold that commits dismissal when released slowly.
  static const double dismissHeightFraction = 0.28;

  /// Maximum logical px drag distance required to commit dismissal on tall sheets.
  static const double maxDismissThresholdPx = 120.0;

  @override
  State<BistreBottomSheet> createState() => _BistreBottomSheetState();
}

class _BistreBottomSheetState extends State<BistreBottomSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _dragOffset = AnimationController.unbounded(
    vsync: this,
  );
  final GlobalKey _sheetKey = GlobalKey(debugLabel: 'bistre_bottom_sheet_box');
  bool _dragging = false, _dismissing = false;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  double _measuredSheetHeight() {
    final box = _sheetKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize && box.size.height > 0) {
      return box.size.height;
    }
    return 320.0;
  }

  void _springTo(double target, {double velocity = 0.0}) {
    if (!mounted) return;
    if (_reduced) {
      _dragOffset
        ..stop()
        ..value = target;
      return;
    }
    const desc = BistreMotion.drawerSettleSpring;
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: _dragOffset.value,
      end: target,
      velocity: velocity,
      tolerance: const Tolerance(distance: 0.5, velocity: 1.0),
    );
    unawaited(
      _dragOffset.animateWith(sim).then((_) {
        if (!mounted) return;
        if (!_dragging) _dragOffset.value = target;
      }),
    );
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    if (_dismissing || widget.onDismiss == null) return;
    final delta = details.primaryDelta ?? 0.0;
    if (!_dragging) {
      if (_dragOffset.value <= 0.0 && delta <= 0.0) return;
      _dragging = true;
      _dragOffset.stop();
    }
    final maxDrag = _measuredSheetHeight();
    _dragOffset.value = (_dragOffset.value + delta).clamp(0.0, maxDrag);
  }

  void _handleDragEnd(DragEndDetails details) {
    if (!_dragging) return;
    _dragging = false;
    final sheetH = _measuredSheetHeight();
    final vy = details.velocity.pixelsPerSecond.dy;
    final threshold = math.min(
      BistreBottomSheet.maxDismissThresholdPx,
      sheetH * BistreBottomSheet.dismissHeightFraction,
    );
    final shouldDismiss =
        widget.onDismiss != null &&
        (vy > BistreBottomSheet.flingDismissVelocityPxPerSec ||
            _dragOffset.value >= threshold);
    if (shouldDismiss) {
      _dismissing = true;
      widget.onDismiss?.call();
      _springTo(sheetH, velocity: math.max(0.0, vy));
      return;
    }
    _springTo(0.0, velocity: vy);
  }

  void _handleDragCancel() {
    if (!_dragging) return;
    _dragging = false;
    _springTo(0.0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_dragOffset.isAnimating && _reduced) {
      _dragging = false;
      _dragOffset
        ..stop()
        ..value = _dismissing ? _measuredSheetHeight() : 0.0;
    }
  }

  @override
  void dispose() {
    _dragOffset.dispose();
    super.dispose();
  }

  Widget _buildGrabHandle(BistreThemeData theme) => ExcludeSemantics(
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragUpdate: _handleDragUpdate,
      onVerticalDragEnd: _handleDragEnd,
      onVerticalDragCancel: _handleDragCancel,
      child: SizedBox(
        width: double.infinity,
        height: 22,
        child: Center(
          child: AnimatedBuilder(
            animation: _dragOffset,
            builder: (_, _) {
              final drag = _dragOffset.value;
              final detent = math.min(
                BistreBottomSheet.maxDismissThresholdPx,
                _measuredSheetHeight() *
                    BistreBottomSheet.dismissHeightFraction,
              );
              final t = detent > 0 ? (drag / detent).clamp(0.0, 1.0) : 0.0;
              final active = _dragging || drag > 0.5;
              final restColor = theme.reducedEffects
                  ? theme.inkSecondary
                  : theme.inkMuted.withValues(alpha: 0.42);
              final activeColor = t >= 1.0
                  ? theme.accentWax
                  : theme.inkSecondary;
              final bar = DecoratedBox(
                key: const Key('bistre_sheet_grab_handle'),
                decoration: BoxDecoration(
                  color: active ? activeColor : restColor,
                  borderRadius: const BorderRadius.all(Radius.circular(1.5)),
                ),
                child: const SizedBox(width: 36, height: 3),
              );
              if (_reduced || !active) return bar;
              return Transform.scale(
                scaleX: 1.0 + 0.14 * t,
                scaleY: 1.0,
                child: bar,
              );
            },
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final media = MediaQuery.of(context);
    final keyboardBottom = media.viewInsets.bottom;
    final availableH = math.max(
      180.0,
      media.size.height - media.padding.top - keyboardBottom - 24.0,
    );
    final capH = widget.maxHeight == null
        ? availableH * 0.88
        : math.min(widget.maxHeight!, availableH * 0.92);
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    const topRadius = BorderRadius.vertical(
      top: Radius.circular(BistreRadius.r16),
    );

    final surface = GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: () {},
      onVerticalDragUpdate: _handleDragUpdate,
      onVerticalDragEnd: _handleDragEnd,
      onVerticalDragCancel: _handleDragCancel,
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: _dragOffset,
          builder: (_, child) => Transform.translate(
            offset: Offset(0, _dragOffset.value),
            child: child,
          ),
          child: ClipRRect(
            key: _sheetKey,
            borderRadius: topRadius,
            child: DecoratedBox(
              key: const Key('bistre_bottom_sheet_surface'),
              decoration: BoxDecoration(
                color: theme.bgElevated,
                borderRadius: topRadius,
                border: Border(top: BorderSide(color: hairline)),
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: double.infinity,
                  maxHeight: capH,
                ),
                child: BistreSafeArea(
                  top: false,
                  start: false,
                  end: false,
                  child: bistreColumn([
                    _buildGrabHandle(theme),
                    Padding(
                      padding: widget.padding,
                      child: bistreColumn([
                        if (widget.header != null) widget.header!,
                        if (widget.showDivider && widget.header != null)
                          const FolioDivider(),
                        widget.child.flexible,
                        if (widget.footer != null) ...[
                          if (widget.showDivider) const FolioDivider(),
                          widget.footer!,
                        ],
                      ], spacing: BistreSpacing.s12),
                    ).flexible,
                  ]),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    return FolioModalBackdrop(
      debugLabel: widget.debugLabel,
      registerInPopoverRegistry: widget.registerInPopoverRegistry,
      onDismiss: widget.onDismiss,
      reduceMotionOverride: widget.reduceMotionOverride,
      alignment: AlignmentDirectional.bottomCenter,
      slideBeginOffset: const Offset(0, 1.0),
      safeAreaBottom: false,
      child: keyboardBottom > 0
          ? Padding(
              padding: EdgeInsetsDirectional.only(bottom: keyboardBottom),
              child: surface,
            )
          : surface,
    );
  }
}
