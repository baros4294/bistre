import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart' show CriticallyDampedMotionDriver;

/// Fades the leading or trailing edge of a scrolling [child] where more content lies beyond
/// it, using lightweight edge-gradient overlays (zero `ShaderMask` / `saveLayer` passes).
/// The overlays glide in and out with critically damped motion (`0 ms` under reduced motion).
class ScrollEdgeFade extends StatefulWidget {
  const ScrollEdgeFade({
    super.key,
    required this.child,
    this.axis = Axis.vertical,
    this.fadeColor,
    this.controller,
    this.reduceMotionOverride = false,
  });

  /// Wraps [child] in a `SingleChildScrollView` with matching [axis] and edge fades.
  factory ScrollEdgeFade.singleChild({
    Key? key,
    Axis axis = Axis.vertical,
    Color? fadeColor,
    ScrollController? controller,
    EdgeInsetsGeometry? padding,
    bool reduceMotionOverride = false,
    required Widget child,
  }) => ScrollEdgeFade(
    key: key,
    axis: axis,
    fadeColor: fadeColor,
    controller: controller,
    reduceMotionOverride: reduceMotionOverride,
    child: SingleChildScrollView(
      scrollDirection: axis,
      controller: controller,
      padding: padding,
      child: child,
    ),
  );

  final Widget child;
  final Axis axis;

  /// Background surface color that the edge fades into; defaults to `theme.bgSurface`.
  final Color? fadeColor;

  /// Optional controller used to seed edge-fade visibility when mounted after initial layout.
  final ScrollController? controller;
  final bool reduceMotionOverride;

  @override
  State<ScrollEdgeFade> createState() => _ScrollEdgeFadeState();
}

class _ScrollEdgeFadeState extends State<ScrollEdgeFade>
    with TickerProviderStateMixin {
  /// How far into the view the fade reaches, in logical pixels.
  static const double _extentPx = 22;

  CriticallyDampedMotionDriver? _beforeDriver;
  CriticallyDampedMotionDriver? _afterDriver;
  bool _moreBefore = false, _moreAfter = false;

  CriticallyDampedMotionDriver _makeDriver(double initialValue) =>
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: initialValue,
        onSettled: (_) {
          if (mounted) setState(() {});
        },
      );

  bool _reduce(BuildContext ctx) => BistreMotion.shouldReduceMotion(
    ctx,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _snapAllocatedDrivers() {
    _beforeDriver?.snapTo(_moreBefore ? 1.0 : 0.0);
    _afterDriver?.snapTo(_moreAfter ? 1.0 : 0.0);
  }

  @override
  void initState() {
    super.initState();
    _syncFromController();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduce(context)) _snapAllocatedDrivers();
  }

  @override
  void didUpdateWidget(covariant ScrollEdgeFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.axis != widget.axis) {
      _syncFromController();
      _snapAllocatedDrivers();
    } else if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _reduce(context)) {
      _snapAllocatedDrivers();
    }
  }

  @override
  void dispose() {
    _beforeDriver?.dispose();
    _afterDriver?.dispose();
    super.dispose();
  }

  void _syncFromController() {
    final c = widget.controller;
    if (c == null || !c.hasClients) return;
    final m = c.position;
    if (m.axis != widget.axis || !m.hasContentDimensions) return;
    _moreBefore = m.pixels > m.minScrollExtent + 0.5;
    _moreAfter = m.pixels < m.maxScrollExtent - 0.5;
  }

  bool _onMetrics(ScrollMetrics m) {
    if (m.axis != widget.axis) return false;
    final before = m.pixels > m.minScrollExtent + 0.5;
    final after = m.pixels < m.maxScrollExtent - 0.5;
    if (before != _moreBefore || after != _moreAfter) {
      // Metrics arrive during layout; the fade changes on the next frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final reduced = _reduce(context);
        final prevBefore = _moreBefore;
        final prevAfter = _moreAfter;
        final beforeChanged = before != prevBefore;
        final afterChanged = after != prevAfter;
        if (!beforeChanged && !afterChanged) return;
        setState(() {
          _moreBefore = before;
          _moreAfter = after;
        });
        if (beforeChanged) {
          if (reduced) {
            _beforeDriver?.snapTo(before ? 1.0 : 0.0);
          } else {
            (_beforeDriver ??= _makeDriver(
              prevBefore ? 1.0 : 0.0,
            )).animateTo(before ? 1.0 : 0.0, reduced: false);
          }
        }
        if (afterChanged) {
          if (reduced) {
            _afterDriver?.snapTo(after ? 1.0 : 0.0);
          } else {
            (_afterDriver ??= _makeDriver(
              prevAfter ? 1.0 : 0.0,
            )).animateTo(after ? 1.0 : 0.0, reduced: false);
          }
        }
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final reduced = _reduce(context);
    final extent = (_extentPx * textScaleOf(context)).clamp(_extentPx, 26.0);
    final horizontal = widget.axis == Axis.horizontal;
    final solid = (widget.fadeColor ?? theme.bgSurface).withValues(alpha: 1);
    final clear = solid.withValues(alpha: 0);

    final listener = NotificationListener<ScrollMetricsNotification>(
      onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) => n.depth == 0 && _onMetrics(n.metrics),
        child: widget.child,
      ),
    );

    Widget? buildEdge({
      required bool before,
      required bool visible,
      required CriticallyDampedMotionDriver? driver,
    }) {
      if (!visible && (reduced || driver == null || driver.isDismissed)) {
        return null;
      }
      final gradient = IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: horizontal
                  ? AlignmentDirectional.centerStart
                  : AlignmentDirectional.topCenter,
              end: horizontal
                  ? AlignmentDirectional.centerEnd
                  : AlignmentDirectional.bottomCenter,
              colors: before ? <Color>[solid, clear] : <Color>[clear, solid],
            ),
          ),
        ),
      );
      final child =
          reduced ||
              driver == null ||
              (!driver.isAnimating && driver.value >= 0.999)
          ? gradient
          : FadeTransition(opacity: driver.animation, child: gradient);
      return PositionedDirectional(
        top: horizontal || before ? 0 : null,
        bottom: horizontal || !before ? 0 : null,
        start: !horizontal || before ? 0 : null,
        end: !horizontal || !before ? 0 : null,
        width: horizontal ? extent : null,
        height: horizontal ? null : extent,
        child: child,
      );
    }

    final leadingEdge = buildEdge(
      before: true,
      visible: _moreBefore,
      driver: _beforeDriver,
    );
    final trailingEdge = buildEdge(
      before: false,
      visible: _moreAfter,
      driver: _afterDriver,
    );

    return Stack(
      fit: StackFit.passthrough,
      children: [listener, ?leadingEdge, ?trailingEdge],
    );
  }
}

final Paint _horizontalEdgeFadePaint = Paint();

/// Paints the horizontal [ScrollEdgeFade] gradients directly onto [canvas]
/// for custom `RenderBox` scroll surfaces without widget tree overhead.
void paintHorizontalScrollEdgeFade(
  Canvas canvas, {
  required double left,
  required double top,
  required double viewportWidth,
  required double height,
  required double scrollOffsetX,
  required double maxScrollExtentX,
  required double textScale,
  required Color fadeColor,
}) {
  final extent = (22.0 * textScale).clamp(22.0, 26.0);
  final solid = fadeColor.withValues(alpha: 1.0);
  final clear = solid.withValues(alpha: 0.0);
  final w = extent < viewportWidth ? extent : viewportWidth;
  if (scrollOffsetX > 0.5) {
    final rect = Rect.fromLTWH(left, top, w, height);
    _horizontalEdgeFadePaint.shader = ui.Gradient.linear(
      Offset(left, top),
      Offset(left + w, top),
      <Color>[solid, clear],
    );
    canvas.drawRect(rect, _horizontalEdgeFadePaint);
  }
  if (scrollOffsetX < maxScrollExtentX - 0.5) {
    final edgeLeft = left + viewportWidth - w;
    final rect = Rect.fromLTWH(edgeLeft, top, w, height);
    _horizontalEdgeFadePaint.shader = ui.Gradient.linear(
      Offset(edgeLeft, top),
      Offset(edgeLeft + w, top),
      <Color>[clear, solid],
    );
    canvas.drawRect(rect, _horizontalEdgeFadePaint);
  }
}
