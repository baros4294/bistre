import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../motion/bistre_motion_widgets.dart';
import '../motion/disclosure_reveal.dart' show CriticallyDampedSpringSimulation;
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart'
    show Folio3DBevelOverlay, folioCardSurfaceGradient;
import '../theme/bistre_theme.dart';

/// Hairline-framed bottom sheet with optically centered grab-handle rubric,
/// 1 px top hairline, tablet max-width framing, safe-area + keyboard avoidance,
/// scroll-to-drag handoff, and critically damped 60/120 Hz spring detents.
class BistreBottomSheet extends StatefulWidget {
  const BistreBottomSheet({
    super.key,
    required this.onDismiss,
    required this.child,
    this.header,
    this.footer,
    this.showDivider = false,
    this.showFooterDivider = true,
    this.recessedHeader = false,
    this.maxHeight,
    this.detents,
    this.initialDetentIndex = 0,
    this.padding = const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 16),
    this.reduceMotionOverride = false,
    this.debugLabel = 'bottom_sheet',
    this.registerInPopoverRegistry = false,
    this.visible = true,
    this.onExitComplete,
  });

  final VoidCallback? onDismiss, onExitComplete;
  final Widget child;
  final Widget? header, footer;
  final bool showDivider,
      showFooterDivider,
      recessedHeader,
      reduceMotionOverride,
      registerInPopoverRegistry,
      visible;
  final double? maxHeight;
  final List<double>? detents;
  final int initialDetentIndex;
  final EdgeInsetsGeometry padding;
  final String debugLabel;

  /// Downward flick velocity threshold (logical px/s) that commits dismissal.
  static const double flingDismissVelocityPxPerSec = 420.0;
  static const double dismissHeightFraction = 0.28;
  static const double maxDismissThresholdPx = 120.0;
  static const double maxUpwardOverscrollPx = 14.0;
  static const double tabletMaxWidth = 560.0;

  @override
  State<BistreBottomSheet> createState() => _BistreBottomSheetState();
}

class _BistreBottomSheetState extends State<BistreBottomSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _dragOffset = AnimationController.unbounded(
    vsync: this,
  );
  final ValueNotifier<double> _dragDismissProgress = ValueNotifier<double>(0.0);
  final GlobalKey _sheetKey = GlobalKey(debugLabel: 'bistre_bottom_sheet_box');
  bool _dragging = false, _dismissing = false;
  late int _detentIndex = _clampDetentIndex(widget.initialDetentIndex);

  int _clampDetentIndex(int idx) {
    final detents = widget.detents;
    if (detents == null || detents.isEmpty) return 0;
    return idx.clamp(0, detents.length - 1);
  }

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    _dragOffset.addListener(_syncDismissProgress);
  }

  void _syncDismissProgress() {
    final sheetH = _measuredSheetHeight();
    final next = sheetH > 0
        ? (_dragOffset.value / sheetH).clamp(0.0, 1.0)
        : 0.0;
    if ((next - _dragDismissProgress.value).abs() > 0.001) {
      _dragDismissProgress.value = next;
    }
  }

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

  void _applyDragDelta(double delta) {
    if (_dismissing || widget.onDismiss == null) return;
    if (!_dragging) {
      _dragging = true;
      _dragOffset.stop();
    }
    final maxDrag = _measuredSheetHeight();
    final current = _dragOffset.value;
    if (current + delta < 0.0) {
      final overscroll = -(current + delta);
      final damped = current + delta * (1.0 / (1.0 + overscroll / 18.0));
      _dragOffset.value = damped.clamp(
        -BistreBottomSheet.maxUpwardOverscrollPx,
        maxDrag,
      );
      return;
    }
    _dragOffset.value = (current + delta).clamp(0.0, maxDrag);
  }

  void _handleDragUpdate(DragUpdateDetails details) =>
      _applyDragDelta(details.primaryDelta ?? 0.0);

  bool _stepDetent(double vy) {
    final detents = widget.detents;
    if (detents == null || detents.length < 2) return false;
    final pullingUp =
        vy < -BistreBottomSheet.flingDismissVelocityPxPerSec ||
        _dragOffset.value <= -BistreBottomSheet.maxUpwardOverscrollPx * 0.55;
    if (pullingUp && _detentIndex < detents.length - 1) {
      setState(() => _detentIndex++);
      _springTo(0.0);
      return true;
    }
    final pullingDown =
        vy > BistreBottomSheet.flingDismissVelocityPxPerSec ||
        _dragOffset.value >= 56.0;
    if (pullingDown && _detentIndex > 0) {
      setState(() => _detentIndex--);
      _springTo(0.0);
      return true;
    }
    return false;
  }

  void _handleDragEnd(DragEndDetails details) {
    if (!_dragging) return;
    _dragging = false;
    final sheetH = _measuredSheetHeight();
    final vy = details.velocity.pixelsPerSecond.dy;
    if (_stepDetent(vy)) return;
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
      final inModalRoute = ModalRoute.of(context) is BistreModalRoute;
      widget.onDismiss?.call();
      if (!inModalRoute) {
        _springTo(sheetH, velocity: math.max(0.0, vy));
      }
      return;
    }
    _springTo(0.0, velocity: vy);
  }

  void _handleDragCancel() {
    if (!_dragging) return;
    _dragging = false;
    _springTo(0.0);
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (_dismissing || widget.onDismiss == null) return false;
    if (notification is OverscrollNotification &&
        notification.metrics.axis == Axis.vertical &&
        notification.overscroll < 0 &&
        notification.metrics.pixels <= 0.5) {
      _applyDragDelta(-notification.overscroll);
      return false;
    }
    if (notification is ScrollUpdateNotification &&
        notification.metrics.axis == Axis.vertical &&
        notification.dragDetails != null &&
        notification.metrics.pixels < 0) {
      final dy = notification.dragDetails?.primaryDelta ?? 0.0;
      if (dy > 0) _applyDragDelta(dy);
      return false;
    }
    if (notification is ScrollEndNotification && _dragging) {
      _handleDragEnd(DragEndDetails());
    }
    return false;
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
    _dragOffset
      ..removeListener(_syncDismissProgress)
      ..dispose();
    _dragDismissProgress.dispose();
    super.dispose();
  }

  Widget _buildGrabHandle(BistreThemeData theme) => ExcludeSemantics(
    child: AdaptiveTapTarget(
      minSize: 48.0,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: _handleDragUpdate,
        onVerticalDragEnd: _handleDragEnd,
        onVerticalDragCancel: _handleDragCancel,
        child: SizedBox(
          width: double.infinity,
          height: 26,
          child: Center(
            child: AnimatedBuilder(
              animation: _dragOffset,
              builder: (_, _) {
                final drag = _dragOffset.value.abs();
                final detent = math.min(
                  BistreBottomSheet.maxDismissThresholdPx,
                  _measuredSheetHeight() *
                      BistreBottomSheet.dismissHeightFraction,
                );
                final t = detent > 0 ? (drag / detent).clamp(0.0, 1.0) : 0.0;
                final active = _dragging || drag > 0.5;
                final restColor = theme.reducedEffects
                    ? theme.inkSecondary
                    : theme.borderControl;
                final activeColor = _dragOffset.value >= detent && detent > 0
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
    ),
  );

  double _resolveMaxHeight(double availableH) {
    final detents = widget.detents;
    if (detents != null && detents.isNotEmpty) {
      final frac = detents[_clampDetentIndex(_detentIndex)].clamp(0.25, 0.94);
      final target = availableH * frac;
      return widget.maxHeight == null
          ? target
          : math.min(widget.maxHeight!, target);
    }
    return widget.maxHeight == null
        ? availableH * 0.88
        : math.min(widget.maxHeight!, availableH * 0.92);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final viewportSize = MediaQuery.sizeOf(context);
    final topPadding = MediaQuery.paddingOf(context).top;
    final keyboardBottom = MediaQuery.viewInsetsOf(context).bottom;
    final availableH = math.max(
      180.0,
      viewportSize.height - topPadding - keyboardBottom - 24.0,
    );
    final capH = _resolveMaxHeight(availableH);
    final constrainedTablet = viewportSize.width >= BistreBreakpoints.tablet;
    final hairline = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final borderSide = BorderSide(color: hairline);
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
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: topRadius,
              boxShadow: theme.reducedEffects
                  ? null
                  : <BoxShadow>[
                      BoxShadow(
                        color: (theme.isDark ? theme.scrim : theme.inkPrimary)
                            .withValues(alpha: theme.isDark ? 0.56 : 0.14),
                        blurRadius: 24,
                        spreadRadius: -2,
                        offset: const Offset(0, -6),
                      ),
                    ],
            ),
            child: ClipRRect(
              key: _sheetKey,
              borderRadius: topRadius,
              child: DecoratedBox(
                key: const Key('bistre_bottom_sheet_surface'),
                decoration: BoxDecoration(
                  color: theme.reducedEffects ? theme.bgElevated : null,
                  gradient: folioCardSurfaceGradient(theme),
                  borderRadius: topRadius,
                  border: constrainedTablet
                      ? BorderDirectional(
                          top: borderSide,
                          start: borderSide,
                          end: borderSide,
                        )
                      : Border(top: borderSide),
                ),
                child: Folio3DBevelOverlay(
                  radius: topRadius,
                  topOnly: true,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minWidth: constrainedTablet ? 0.0 : double.infinity,
                      maxWidth: constrainedTablet
                          ? BistreBottomSheet.tabletMaxWidth
                          : double.infinity,
                      maxHeight: capH,
                    ),
                    child: BistreSafeArea(
                      top: false,
                      bottom: keyboardBottom == 0,
                      start: !constrainedTablet,
                      end: !constrainedTablet,
                      child: NotificationListener<ScrollNotification>(
                        onNotification: _handleScrollNotification,
                        child: bistreColumn([
                          if (widget.recessedHeader &&
                              widget.header != null) ...[
                            DecoratedBox(
                              key: const Key('bistre_sheet_recessed_header'),
                              decoration: BoxDecoration(
                                color: theme.reducedEffects
                                    ? theme.bgElevated
                                    : theme.recessedSurfaceOn(
                                        theme.bgElevated,
                                        lightDepth: 0.035,
                                      ),
                              ),
                              child: bistreColumn([
                                _buildGrabHandle(theme),
                                BistreSpacing.steb(
                                  16,
                                  2,
                                  10,
                                  10,
                                ).pad(widget.header!),
                              ]),
                            ),
                            const FolioDivider(),
                          ] else ...[
                            _buildGrabHandle(theme),
                            if (widget.header != null) ...[
                              BistreSpacing.steb(
                                16,
                                2,
                                10,
                                10,
                              ).pad(widget.header!),
                              if (widget.showDivider) const FolioDivider(),
                            ],
                          ],
                          Padding(
                            padding: widget.padding,
                            child: widget.child,
                          ).flexible,
                          if (widget.footer != null) ...[
                            if (widget.showDivider || widget.showFooterDivider)
                              const FolioDivider(),
                            BistreSpacing.steb(
                              16,
                              10,
                              16,
                              12,
                            ).pad(widget.footer!),
                          ],
                        ]),
                      ),
                    ),
                  ),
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
      visible: widget.visible,
      onExitComplete: widget.onExitComplete,
      reduceMotionOverride: widget.reduceMotionOverride,
      alignment: AlignmentDirectional.bottomCenter,
      slideBeginOffset: const Offset(0, 1.0),
      safeAreaBottom: false,
      safeAreaHorizontal: false,
      dragDismissProgress: _dragDismissProgress,
      child: keyboardBottom > 0
          ? Padding(
              padding: EdgeInsetsDirectional.only(bottom: keyboardBottom),
              child: surface,
            )
          : surface,
    );
  }
}
