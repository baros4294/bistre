import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

/// Analytical closed-form critically damped spring (`b^2 = 4mk`, zero overshoot).
///
/// Preserves C1 position & velocity continuity on mid-flight interruptions across arbitrary
/// frame deltas via `x(t) = target + (y0 + (v0 + w * y0) * t) * exp(-w * t)`.
class CriticallyDampedSpringSimulation extends Simulation {
  CriticallyDampedSpringSimulation({
    required double stiffness,
    required double start,
    required double end,
    required double velocity,
    double mass = 1.0,
    super.tolerance = const Tolerance(distance: 1e-4),
  }) : _end = end,
       _omega = math.sqrt(stiffness / mass),
       _y0 = start - end,
       _b = velocity + math.sqrt(stiffness / mass) * (start - end);

  final double _end, _omega, _y0, _b;

  @override
  double x(double time) {
    if (time <= 0.0) return _end + _y0;
    final decay = math.exp(-_omega * time);
    return _end + (_y0 + _b * time) * decay;
  }

  @override
  double dx(double time) {
    if (time <= 0.0) return _b - _omega * _y0;
    final decay = math.exp(-_omega * time);
    return (_b - _omega * (_y0 + _b * time)) * decay;
  }

  @override
  bool isDone(double time) =>
      (x(time) - _end).abs() <= tolerance.distance &&
      dx(time).abs() <= tolerance.velocity;
}

/// Snaps a logical-pixel extent to the nearest physical pixel boundary for [dpr].
double snapLogicalToPhysicalPixel(double logicalPx, double dpr) {
  if (!logicalPx.isFinite || logicalPx <= 0.0) return 0.0;
  final safeDpr = dpr > 0.0 && dpr.isFinite ? dpr : 1.0;
  return (logicalPx * safeDpr).roundToDouble() / safeDpr;
}

/// Wraps a [Simulation] so a heavy first-mount frame stall (`> 45 ms`) never consumes the
/// simulation's elapsed clock and pops the disclosure open in a single jump.
class _ClampedStartSimulation extends Simulation {
  _ClampedStartSimulation(
    this._inner, {
    required double firstStepSec,
    double stallThresholdSec = 0.045,
  }) : _firstStepSec = firstStepSec,
       _stallThresholdSec = stallThresholdSec,
       super(tolerance: _inner.tolerance);

  final Simulation _inner;
  final double _firstStepSec, _stallThresholdSec;
  double? _timeOffset;

  double _adjust(double time) {
    if (time <= 0.0) return 0.0;
    final offset = _timeOffset;
    if (offset != null) return math.max(0.0, time - offset);
    if (time > _stallThresholdSec) {
      _timeOffset = time - _firstStepSec;
      return _firstStepSec;
    }
    _timeOffset = 0.0;
    return time;
  }

  @override
  double x(double time) => _inner.x(_adjust(time));

  @override
  double dx(double time) => _inner.dx(_adjust(time));

  @override
  bool isDone(double time) => _inner.isDone(_adjust(time));
}

double _displayFrameStepSec(BuildContext context) {
  final hz = View.maybeOf(context)?.display.refreshRate ?? 60.0;
  return 1.0 / hz.clamp(60.0, 240.0);
}

abstract class _DisclosureWidget extends StatefulWidget {
  const _DisclosureWidget({
    super.key,
    required this.open,
    this.initialOpen,
    this.reduceMotionOverride = false,
  });

  final bool open, reduceMotionOverride;
  final bool? initialOpen;
}

/// Zero-`saveLayer` disclosure reveal (DESIGN §6): grows and shrinks on a critically damped
/// spring with GPU-composited clip-and-glide (no full-width `Opacity` offscreen layer).
///
/// Uses [_ClampedStartSimulation] so a heavy first-mount layout spike never eats the spring's
/// elapsed clock or causes a single-frame pop. Toggling mid-flight reverses smoothly from
/// current position and velocity. Reduce motion (including mid-flight changes) snaps immediately.
class DisclosureReveal extends _DisclosureWidget {
  const DisclosureReveal({
    super.key,
    required super.open,
    super.initialOpen,
    this.child,
    this.childBuilder,
    super.reduceMotionOverride = false,
  }) : assert(
         (child != null) != (childBuilder != null),
         'Provide exactly one of child or childBuilder.',
       );

  final Widget? child;
  final WidgetBuilder? childBuilder;

  @override
  State<DisclosureReveal> createState() => _DisclosureRevealState();
}

mixin _DisclosureSpringStateMixin<T extends _DisclosureWidget>
    on State<T>, SingleTickerProviderStateMixin<T> {
  late final AnimationController _progress = AnimationController.unbounded(
    vsync: this,
    value: (widget.initialOpen ?? widget.open) ? 1 : 0,
  );
  int _runToken = 0;
  bool _initialTransitionStarted = false;

  double get _target => widget.open ? 1.0 : 0.0;

  double _currentFactor(bool reduced) =>
      reduced ? _target : _progress.value.clamp(0.0, 1.0);

  bool _reduceMotion() => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  bool _snapIfReduced() {
    if (!_reduceMotion() ||
        (!_progress.isAnimating && _progress.value == _target)) {
      return false;
    }
    _runToken++;
    _progress
      ..stop()
      ..value = _target;
    return true;
  }

  void _animateToTarget() {
    final target = _target;
    final token = ++_runToken;
    if (_reduceMotion()) {
      _progress.value = target;
      return;
    }
    final desc = BistreMotion.disclosureSpring;
    final sim = _ClampedStartSimulation(
      CriticallyDampedSpringSimulation(
        stiffness: desc.stiffness,
        mass: desc.mass,
        start: _progress.value,
        end: target,
        velocity: _progress.velocity,
        tolerance: BistreMotion.springTolerance,
      ),
      firstStepSec: _displayFrameStepSec(context),
    );
    unawaited(
      _progress.animateWith(sim).then((_) {
        if (mounted && token == _runToken) _progress.value = target;
      }),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialTransitionStarted &&
        widget.initialOpen != null &&
        widget.initialOpen != widget.open) {
      _initialTransitionStarted = true;
      _animateToTarget();
      return;
    }
    _snapIfReduced();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _snapIfReduced()) {
      return;
    }
    if (oldWidget.open == widget.open) return;
    _animateToTarget();
  }

  @override
  void dispose() {
    _runToken++;
    _progress.dispose();
    super.dispose();
  }
}

class _DisclosureRevealState extends State<DisclosureReveal>
    with SingleTickerProviderStateMixin, _DisclosureSpringStateMixin {
  static const double _glideOffsetPx = 14.0;
  final GlobalKey _childKey = GlobalKey(debugLabel: 'disclosure_reveal_child');
  Widget? _lazyChild;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final reduced = _reduceMotion();
    _lazyChild = null;
    return AnimatedBuilder(
      animation: _progress,
      child: widget.child,
      builder: (context, child) {
        final t = _currentFactor(reduced);
        if (t == 0 && !widget.open) {
          _lazyChild = null;
          return const SizedBox.shrink();
        }
        final resolvedChild =
            child ?? (_lazyChild ??= widget.childBuilder!(context));
        final Widget keyedChild = KeyedSubtree(
          key: _childKey,
          child: resolvedChild,
        );
        if (t >= 1.0) return keyedChild;
        final dy = reduced ? 0.0 : -_glideOffsetPx * (1.0 - t);
        final sx = reduced ? 1.0 : 0.986 + 0.014 * t;
        final sy = reduced ? 1.0 : 0.96 + 0.04 * t;
        final m = Matrix4.identity()
          ..translateByDouble(0.0, dy, 0.0, 1.0)
          ..scaleByDouble(sx, sy, 1.0, 1.0);
        return ClipRect(
          child: _PixelSnappedDisclosureBox(
            factor: t,
            dpr: dpr,
            child: RepaintBoundary(
              child: Transform(
                alignment: Alignment.topCenter,
                transform: m,
                child: keyedChild,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PixelSnappedDisclosureBox extends SingleChildRenderObjectWidget {
  const _PixelSnappedDisclosureBox({
    required this.factor,
    required this.dpr,
    required super.child,
  });

  final double factor, dpr;

  @override
  _RenderPixelSnappedDisclosureBox createRenderObject(BuildContext context) =>
      _RenderPixelSnappedDisclosureBox(factor: factor, dpr: dpr);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPixelSnappedDisclosureBox renderObject,
  ) => renderObject.updateClipMetrics(factor, dpr);
}

mixin _DisclosureClipMetrics on RenderObject {
  double _factor = 0.0, _dpr = 1.0;

  void updateClipMetrics(double factor, double dpr) {
    final nextFactor = factor.clamp(0.0, 1.0);
    if (_factor == nextFactor && _dpr == dpr) return;
    _factor = nextFactor;
    _dpr = dpr;
    markNeedsLayout();
  }
}

class _RenderPixelSnappedDisclosureBox extends RenderShiftedBox
    with _DisclosureClipMetrics {
  _RenderPixelSnappedDisclosureBox({
    required double factor,
    required double dpr,
  }) : super(null) {
    _factor = factor;
    _dpr = dpr;
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints.copyWith(minHeight: 0.0), parentUsesSize: true);
    final rawH = child.size.height * _factor;
    final snappedH = snapLogicalToPhysicalPixel(rawH, _dpr);
    size = constraints.constrain(Size(child.size.width, snappedH));
    (child.parentData! as BoxParentData).offset = Offset.zero;
  }
}
