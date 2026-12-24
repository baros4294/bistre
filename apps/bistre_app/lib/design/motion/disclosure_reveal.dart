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
  bool isDone(double time) {
    final dist = (x(time) - _end).abs();
    final vel = dx(time).abs();
    return dist <= tolerance.distance && vel <= tolerance.velocity;
  }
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

/// Zero-`saveLayer` disclosure reveal (DESIGN §6): grows and shrinks on a critically damped
/// spring with GPU-composited clip-and-glide (no full-width `Opacity` offscreen layer).
///
/// Uses [_ClampedStartSimulation] so a heavy first-mount layout spike never eats the spring's
/// elapsed clock or causes a single-frame pop. Toggling mid-flight reverses smoothly from
/// current position and velocity. Reduce motion (including mid-flight changes) snaps immediately.
class DisclosureReveal extends StatefulWidget {
  const DisclosureReveal({
    super.key,
    required this.open,
    this.child,
    this.childBuilder,
    this.reduceMotionOverride = false,
  }) : assert(
         (child != null) != (childBuilder != null),
         'Provide exactly one of child or childBuilder.',
       );

  final bool open, reduceMotionOverride;
  final Widget? child;
  final WidgetBuilder? childBuilder;

  @override
  State<DisclosureReveal> createState() => _DisclosureRevealState();
}

mixin _DisclosureSpringStateMixin<T extends StatefulWidget>
    on State<T>, SingleTickerProviderStateMixin<T> {
  bool get disclosureOpen;
  bool get disclosureReduceMotionOverride;

  late final AnimationController _progress = AnimationController.unbounded(
    vsync: this,
    value: disclosureOpen ? 1 : 0,
  );
  int _runToken = 0;

  double _currentFactor(bool reduced) =>
      reduced ? (disclosureOpen ? 1.0 : 0.0) : _progress.value.clamp(0.0, 1.0);

  bool _reduceMotion() =>
      MediaQuery.disableAnimationsOf(context) || disclosureReduceMotionOverride;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_progress.isAnimating && _reduceMotion()) {
      _runToken++;
      _progress.value = disclosureOpen ? 1.0 : 0.0;
    }
  }

  void _syncDisclosureUpdate({
    required bool wasOpen,
    required bool wasReduceMotionOverride,
  }) {
    if (wasReduceMotionOverride != disclosureReduceMotionOverride &&
        _progress.isAnimating &&
        _reduceMotion()) {
      _runToken++;
      _progress.value = disclosureOpen ? 1.0 : 0.0;
      return;
    }
    if (wasOpen == disclosureOpen) return;
    final target = disclosureOpen ? 1.0 : 0.0;
    final token = ++_runToken;
    if (_reduceMotion()) {
      _progress.value = target;
      return;
    }
    final desc = BistreMotion.disclosureSpring;
    final spring = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: _progress.value,
      end: target,
      velocity: _progress.velocity,
      tolerance: BistreMotion.springTolerance,
    );
    final sim = _ClampedStartSimulation(
      spring,
      firstStepSec: _displayFrameStepSec(context),
    );
    unawaited(
      _progress.animateWith(sim).then((_) {
        if (mounted && token == _runToken) {
          _progress.value = target;
        }
      }),
    );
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
  static const double _glideOffsetPx = 8.0;
  Widget? _lazyChild;

  @override
  bool get disclosureOpen => widget.open;

  @override
  bool get disclosureReduceMotionOverride => widget.reduceMotionOverride;

  @override
  void didUpdateWidget(DisclosureReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncDisclosureUpdate(
      wasOpen: oldWidget.open,
      wasReduceMotionOverride: oldWidget.reduceMotionOverride,
    );
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final reduced = _reduceMotion();
    _lazyChild = null;
    final isolatedChild = widget.child != null
        ? RepaintBoundary(child: widget.child)
        : null;
    return AnimatedBuilder(
      animation: _progress,
      child: isolatedChild,
      builder: (context, child) {
        final t = _currentFactor(reduced);
        if (t == 0 && !widget.open) {
          _lazyChild = null;
          return const SizedBox.shrink();
        }
        final resolvedChild =
            child ??
            (_lazyChild ??= RepaintBoundary(
              child: widget.childBuilder!(context),
            ));
        final dy = reduced ? 0.0 : -_glideOffsetPx * (1.0 - t);
        return ClipRect(
          clipBehavior: t < 1 ? Clip.hardEdge : Clip.none,
          child: _PixelSnappedDisclosureBox(
            factor: t,
            dpr: dpr,
            child: t < 1 && dy != 0.0
                ? Transform.translate(
                    offset: Offset(0, dy),
                    child: resolvedChild,
                  )
                : resolvedChild,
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
    child.layout(constraints.loosen(), parentUsesSize: true);
    final rawH = child.size.height * _factor;
    final snappedH = snapLogicalToPhysicalPixel(rawH, _dpr);
    size = constraints.constrain(Size(child.size.width, snappedH));
    (child.parentData! as BoxParentData).offset = Offset.zero;
  }
}
