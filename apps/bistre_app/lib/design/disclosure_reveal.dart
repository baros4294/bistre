import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'bistre_theme.dart';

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
    required this.child,
    this.reduceMotionOverride = false,
  });

  final bool open;
  final Widget child;
  final bool reduceMotionOverride;

  @override
  State<DisclosureReveal> createState() => _DisclosureRevealState();
}

class _DisclosureRevealState extends State<DisclosureReveal>
    with SingleTickerProviderStateMixin {
  static const double _glideOffsetPx = 8.0;

  late final AnimationController _progress = AnimationController.unbounded(
    vsync: this,
    value: widget.open ? 1 : 0,
  );
  int _runToken = 0;

  bool _reduceMotion() => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_progress.isAnimating && _reduceMotion()) {
      _runToken++;
      _progress.value = widget.open ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(DisclosureReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _progress.isAnimating &&
        _reduceMotion()) {
      _runToken++;
      _progress.value = widget.open ? 1.0 : 0.0;
      return;
    }
    if (oldWidget.open == widget.open) return;
    final target = widget.open ? 1.0 : 0.0;
    final token = ++_runToken;
    if (_reduceMotion()) {
      _progress.value = target;
      return;
    }
    final spring = SpringSimulation(
      BistreMotion.disclosureSpring,
      _progress.value,
      target,
      _progress.velocity,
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

  @override
  Widget build(BuildContext context) {
    final isolatedChild = RepaintBoundary(child: widget.child);
    return AnimatedBuilder(
      animation: _progress,
      child: isolatedChild,
      builder: (context, child) {
        final t = _progress.value.clamp(0.0, 1.0);
        if (t == 0 && !widget.open) return const SizedBox.shrink();
        final dy = -_glideOffsetPx * (1.0 - t);
        return ClipRect(
          clipBehavior: t < 1 ? Clip.hardEdge : Clip.none,
          child: Align(
            alignment: AlignmentDirectional.topStart,
            heightFactor: t,
            child: t < 1
                ? Transform.translate(offset: Offset(0, dy), child: child)
                : child,
          ),
        );
      },
    );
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
    with SingleTickerProviderStateMixin {
  late final AnimationController _progress = AnimationController.unbounded(
    vsync: this,
    value: widget.open ? 1 : 0,
  );
  int _runToken = 0;

  bool _reduceMotion() => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_progress.isAnimating && _reduceMotion()) {
      _runToken++;
      _progress.value = widget.open ? 1.0 : 0.0;
    }
  }

  @override
  void didUpdateWidget(SliverDisclosureReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.reduceMotionOverride != widget.reduceMotionOverride &&
        _progress.isAnimating &&
        _reduceMotion()) {
      _runToken++;
      _progress.value = widget.open ? 1.0 : 0.0;
      return;
    }
    if (oldWidget.open == widget.open) return;
    final target = widget.open ? 1.0 : 0.0;
    final token = ++_runToken;
    if (_reduceMotion()) {
      _progress.value = target;
      return;
    }
    final spring = SpringSimulation(
      BistreMotion.disclosureSpring,
      _progress.value,
      target,
      _progress.velocity,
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

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _progress,
      child: widget.sliver,
      builder: (context, sliverChild) {
        final t = _progress.value.clamp(0.0, 1.0);
        if (t == 0 && !widget.open) {
          return const SliverToBoxAdapter(child: SizedBox.shrink());
        }
        return _SliverClipReveal(factor: t, sliver: sliverChild!);
      },
    );
  }
}

class _SliverClipReveal extends SingleChildRenderObjectWidget {
  const _SliverClipReveal({required this.factor, required Widget sliver})
    : super(child: sliver);

  final double factor;

  @override
  _RenderSliverClipReveal createRenderObject(BuildContext context) =>
      _RenderSliverClipReveal(factor: factor);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSliverClipReveal renderObject,
  ) {
    renderObject.factor = factor;
  }
}

class _RenderSliverClipReveal extends RenderProxySliver {
  _RenderSliverClipReveal({required double factor}) : _factor = factor;

  static const double _glideOffsetPx = 8.0;
  final LayerHandle<ClipRectLayer> _clipHandle = LayerHandle<ClipRectLayer>();

  double _factor;
  set factor(double value) {
    final clamped = value.clamp(0.0, 1.0);
    if (_factor == clamped) return;
    _factor = clamped;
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
    final scrollExtent = childGeo.scrollExtent * _factor;
    final maxPaintExtent = childGeo.maxPaintExtent * _factor;
    final paintExtent = math.min(
      (childGeo.paintExtent * _factor).clamp(
        0.0,
        constraints.remainingPaintExtent,
      ),
      maxPaintExtent,
    );
    final layoutExtent = math.min(childGeo.layoutExtent * _factor, paintExtent);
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
