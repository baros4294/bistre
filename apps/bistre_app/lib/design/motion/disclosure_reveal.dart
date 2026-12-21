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

  final double _end;
  final double _omega;
  final double _y0;
  final double _b;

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
  final double _firstStepSec;
  final double _stallThresholdSec;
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

  final bool open;
  final Widget? child;
  final WidgetBuilder? childBuilder;
  final bool reduceMotionOverride;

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
        final t = reduced
            ? (widget.open ? 1.0 : 0.0)
            : _progress.value.clamp(0.0, 1.0);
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

  final double factor;
  final double dpr;

  @override
  _RenderPixelSnappedDisclosureBox createRenderObject(BuildContext context) =>
      _RenderPixelSnappedDisclosureBox(factor: factor, dpr: dpr);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPixelSnappedDisclosureBox renderObject,
  ) {
    renderObject
      ..factor = factor
      ..dpr = dpr;
  }
}

class _RenderPixelSnappedDisclosureBox extends RenderShiftedBox {
  _RenderPixelSnappedDisclosureBox({
    required double factor,
    required double dpr,
  }) : _factor = factor,
       _dpr = dpr,
       super(null);

  double _factor;
  set factor(double value) {
    final next = value.clamp(0.0, 1.0);
    if (_factor == next) return;
    _factor = next;
    markNeedsLayout();
  }

  double _dpr;
  set dpr(double value) {
    if (_dpr == value) return;
    _dpr = value;
    markNeedsLayout();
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

/// Lazy sliver counterpart to [DisclosureReveal] for `CustomScrollView` trees.
///
/// Wraps any sliver (such as `SliverList.builder` or `SliverMainAxisGroup`) so expanding a
/// long disclosure builds only the items inside the viewport + cacheExtent on frame 1 instead
/// of mounting the entire hidden subtree synchronously, with zero `Opacity` `saveLayer`.
class SliverDisclosureReveal extends StatefulWidget {
  const SliverDisclosureReveal({
    super.key,
    required this.open,
    required this.sliver,
    this.reduceMotionOverride = false,
  });

  final bool open;
  final Widget sliver;
  final bool reduceMotionOverride;

  @override
  State<SliverDisclosureReveal> createState() => _SliverDisclosureRevealState();
}

class _SliverDisclosureRevealState extends State<SliverDisclosureReveal>
    with SingleTickerProviderStateMixin, _DisclosureSpringStateMixin {
  @override
  bool get disclosureOpen => widget.open;

  @override
  bool get disclosureReduceMotionOverride => widget.reduceMotionOverride;

  @override
  void didUpdateWidget(SliverDisclosureReveal oldWidget) {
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
    return AnimatedBuilder(
      animation: _progress,
      child: widget.sliver,
      builder: (context, sliverChild) {
        final t = reduced
            ? (widget.open ? 1.0 : 0.0)
            : _progress.value.clamp(0.0, 1.0);
        if (t == 0 && !widget.open) {
          return const SliverToBoxAdapter(child: SizedBox.shrink());
        }
        return _SliverClipReveal(factor: t, dpr: dpr, sliver: sliverChild!);
      },
    );
  }
}

class _SliverClipReveal extends SingleChildRenderObjectWidget {
  const _SliverClipReveal({
    required this.factor,
    required this.dpr,
    required Widget sliver,
  }) : super(child: sliver);

  final double factor;
  final double dpr;

  @override
  _RenderSliverClipReveal createRenderObject(BuildContext context) =>
      _RenderSliverClipReveal(factor: factor, dpr: dpr);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSliverClipReveal renderObject,
  ) {
    renderObject
      ..factor = factor
      ..dpr = dpr;
  }
}

class _RenderSliverClipReveal extends RenderProxySliver {
  _RenderSliverClipReveal({required double factor, required double dpr})
    : _factor = factor,
      _dpr = dpr;

  static const double _glideOffsetPx = 8.0;
  final LayerHandle<ClipRectLayer> _clipHandle = LayerHandle<ClipRectLayer>();

  double _factor;
  set factor(double value) {
    final clamped = value.clamp(0.0, 1.0);
    if (_factor == clamped) return;
    _factor = clamped;
    markNeedsLayout();
  }

  double _dpr;
  set dpr(double value) {
    if (_dpr == value) return;
    _dpr = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final sliver = child;
    if (sliver == null) {
      geometry = SliverGeometry.zero;
      return;
    }
    sliver.layout(constraints, parentUsesSize: true);
    final childGeo = sliver.geometry!;
    if (_factor >= 1.0) {
      geometry = childGeo;
      return;
    }
    if (_factor <= 0.0) {
      geometry = SliverGeometry.zero;
      return;
    }
    final scrollExtent = snapLogicalToPhysicalPixel(
      childGeo.scrollExtent * _factor,
      _dpr,
    );
    final maxPaintExtent = snapLogicalToPhysicalPixel(
      childGeo.maxPaintExtent * _factor,
      _dpr,
    );
    final paintExtent = math.min(
      snapLogicalToPhysicalPixel(
        (childGeo.paintExtent * _factor).clamp(
          0.0,
          constraints.remainingPaintExtent,
        ),
        _dpr,
      ),
      maxPaintExtent,
    );
    final layoutExtent = math.min(
      snapLogicalToPhysicalPixel(childGeo.layoutExtent * _factor, _dpr),
      paintExtent,
    );
    final cacheExtent = math.min(
      childGeo.cacheExtent * _factor,
      constraints.remainingCacheExtent,
    );
    geometry = SliverGeometry(
      scrollExtent: scrollExtent,
      paintExtent: paintExtent,
      layoutExtent: layoutExtent,
      maxPaintExtent: maxPaintExtent,
      cacheExtent: cacheExtent,
      hitTestExtent: paintExtent,
      visible: paintExtent > 0,
      hasVisualOverflow: true,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final sliver = child;
    final geo = geometry;
    if (sliver == null || geo == null || !geo.visible) {
      _clipHandle.layer = null;
      return;
    }
    if (_factor >= 1.0) {
      _clipHandle.layer = null;
      context.paintChild(sliver, offset);
      return;
    }
    final clipRect = Rect.fromLTWH(
      0,
      0,
      constraints.crossAxisExtent,
      geo.paintExtent,
    );
    final glideOffset = Offset(0, -_glideOffsetPx * (1.0 - _factor));
    _clipHandle.layer = context.pushClipRect(
      needsCompositing,
      offset,
      clipRect,
      (innerContext, innerOffset) {
        innerContext.paintChild(sliver, innerOffset + glideOffset);
      },
      oldLayer: _clipHandle.layer,
    );
  }

  @override
  void dispose() {
    _clipHandle.layer = null;
    super.dispose();
  }
}
