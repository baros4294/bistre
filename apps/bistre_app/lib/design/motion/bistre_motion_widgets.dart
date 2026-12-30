import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../overlays/bistre_modal_dialog.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';
import 'disclosure_reveal.dart' show CriticallyDampedSpringSimulation;
import 'drawer_motion_core.dart' show ClampedUnitAnimation;

export '../overlays/bistre_bottom_sheet.dart';
export '../overlays/bistre_modal_dialog.dart';
export 'folio_activity_indicators.dart';
export 'folio_toast_banner.dart';
export 'folio_top_banner.dart';

part 'folio_modal_backdrop.dart';

/// Analytical critically damped spring curve (`b^2 = 4mk`, zero overshoot).
class CriticallyDampedSpringCurve extends Curve {
  const CriticallyDampedSpringCurve({
    required this.stiffness,
    this.mass = 1.0,
    this.settleSeconds = 0.34,
  });

  static const CriticallyDampedSpringCurve open = CriticallyDampedSpringCurve(
    stiffness: 1850.0,
    settleSeconds: 0.14,
  );
  static const CriticallyDampedSpringCurve close = CriticallyDampedSpringCurve(
    stiffness: 2600.0,
    settleSeconds: 0.10,
  );

  final double stiffness, mass, settleSeconds;

  double _raw(double t) {
    final w = math.sqrt(stiffness / mass);
    final u = t * settleSeconds;
    return 1.0 - (1.0 + w * u) * math.exp(-w * u);
  }

  @override
  double transformInternal(double t) {
    final norm = _raw(1.0);
    return norm <= 0.0 ? t.clamp(0.0, 1.0) : (_raw(t) / norm).clamp(0.0, 1.0);
  }
}

/// Shared critically damped spring driver (`0..1` unit progress) with velocity continuity.
class CriticallyDampedMotionDriver {
  CriticallyDampedMotionDriver({
    required TickerProvider vsync,
    double initialValue = 0.0,
    SpringDescription? openSpring,
    SpringDescription? closeSpring,
    this.tolerance = BistreMotion.springTolerance,
    this.onSettled,
  }) : openSpring = openSpring ?? _kDefaultOpenSpring,
       closeSpring = closeSpring ?? _kDefaultCloseSpring,
       _ctrl = AnimationController.unbounded(
         vsync: vsync,
         value: initialValue,
       ) {
    animation = ClampedUnitAnimation(_ctrl);
  }

  static final SpringDescription _kDefaultOpenSpring =
      SpringDescription.withDampingRatio(mass: 1.0, stiffness: 3600.0);
  static final SpringDescription _kDefaultCloseSpring =
      SpringDescription.withDampingRatio(mass: 1.0, stiffness: 5200.0);

  final SpringDescription openSpring, closeSpring;
  final Tolerance tolerance;
  final ValueChanged<double>? onSettled;
  final AnimationController _ctrl;
  late final Animation<double> animation;
  int _generation = 0;
  double _target = 0.0;
  bool _disposed = false;

  double get value => animation.value;
  double get rawValue => _ctrl.value;
  double get target => _target;
  bool get isAnimating => _ctrl.isAnimating;
  bool get isDismissed => !_ctrl.isAnimating && value <= 0.0;

  void snapTo(double target) {
    _generation++;
    _target = target;
    if (_ctrl.isAnimating) _ctrl.stop();
    _ctrl.value = target;
  }

  void animateTo(
    double target, {
    required bool reduced,
    double? from,
    double? velocity,
    SpringDescription? spring,
    bool unbounded = false,
  }) {
    final gen = ++_generation;
    _target = target;
    if (reduced) {
      snapTo(target);
      return;
    }
    final start =
        from ?? (unbounded ? _ctrl.value : _ctrl.value.clamp(0.0, 1.0));
    if (from != null) _ctrl.value = start;
    if ((start - target).abs() <= tolerance.distance &&
        (velocity ?? _ctrl.velocity).abs() <= tolerance.velocity) {
      snapTo(target);
      final settled = onSettled;
      if (settled != null) {
        final settledGen = _generation;
        scheduleMicrotask(() {
          if (!_disposed && settledGen == _generation) settled(target);
        });
      }
      return;
    }
    final desc = spring ?? (target >= start ? openSpring : closeSpring);
    unawaited(
      _ctrl
          .animateWith(
            CriticallyDampedSpringSimulation(
              stiffness: desc.stiffness,
              mass: desc.mass,
              start: start,
              end: target,
              velocity: velocity ?? _ctrl.velocity,
              tolerance: tolerance,
            ),
          )
          .then((_) {
            if (_disposed || gen != _generation) return;
            _ctrl.value = target;
            onSettled?.call(target);
          }),
    );
  }

  void dispose() {
    _disposed = true;
    _generation++;
    _ctrl.dispose();
  }
}

bool _reduceMotion(BuildContext context, bool override) =>
    BistreMotion.shouldReduceMotion(context, reduceMotionOverride: override);

Animation<T> _unitTween<T>(Animation<double> a, T begin, T end) =>
    Tween<T>(begin: begin, end: end).animate(a);

Widget _wrapMotionLayer(
  BuildContext context, {
  required Widget child,
  Animation<double>? scale,
  AlignmentGeometry scaleAlignment = Alignment.center,
  Animation<Offset>? slide,
  Animation<double>? opacity,
}) {
  final dir = Directionality.maybeOf(context);
  var layer = child;
  if (scale != null) {
    layer = ScaleTransition(
      scale: scale,
      alignment: scaleAlignment.resolve(dir),
      child: layer,
    );
  }
  if (slide != null) {
    layer = SlideTransition(position: slide, textDirection: dir, child: layer);
  }
  if (opacity == null) return layer;
  return FadeTransition(
    opacity: opacity,
    alwaysIncludeSemantics: true,
    child: layer,
  );
}

/// GPU-composited critically damped entrance transition (`0 ms` under reduced motion).
class FolioFadeSlide extends StatefulWidget {
  const FolioFadeSlide({
    super.key,
    required this.child,
    this.beginOffset = const Offset(0, 0.035),
    this.beginScale = 1.0,
    this.beginOpacity = 0.0,
    this.scaleAlignment = Alignment.center,
    this.fade = false,
    this.duration,
    this.delay = Duration.zero,
    this.curve,
    this.reduceMotionOverride = false,
  });

  final Widget child;
  final Offset beginOffset;
  final double beginScale, beginOpacity;
  final AlignmentGeometry scaleAlignment;
  final bool fade, reduceMotionOverride;
  final Duration? duration;
  final Duration delay;
  final Curve? curve;

  @override
  State<FolioFadeSlide> createState() => _FolioFadeSlideState();
}

class _FolioFadeSlideState extends State<FolioFadeSlide>
    with SingleTickerProviderStateMixin {
  late final _driver = CriticallyDampedMotionDriver(
    vsync: this,
    onSettled: (_) {
      if (mounted) setState(() {});
    },
  );
  late final _slide = _unitTween(
    _driver.animation,
    widget.beginOffset,
    Offset.zero,
  );
  late final _scale = _unitTween(_driver.animation, widget.beginScale, 1.0);
  late final _opacity = widget.beginOpacity <= 0.0
      ? _driver.animation
      : _unitTween(_driver.animation, widget.beginOpacity, 1.0);
  Timer? _delayTimer;
  bool _started = false;

  bool get _reduce => _reduceMotion(context, widget.reduceMotionOverride);

  void _sync() {
    if (_reduce || widget.duration == Duration.zero) {
      _delayTimer?.cancel();
      _driver.snapTo(1.0);
      _started = true;
      return;
    }
    if (_started) return;
    _started = true;
    if (widget.delay > Duration.zero) {
      _delayTimer = Timer(widget.delay, () {
        if (mounted) _driver.animateTo(1.0, reduced: _reduce);
      });
    } else {
      _driver.animateTo(1.0, reduced: false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant FolioFadeSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduce || (!_driver.isAnimating && _driver.value >= 1.0)) {
      return widget.child;
    }
    return _wrapMotionLayer(
      context,
      child: widget.child,
      scale: widget.beginScale != 1.0 ? _scale : null,
      scaleAlignment: widget.scaleAlignment,
      slide: widget.beginOffset != Offset.zero ? _slide : null,
      opacity: widget.fade ? _opacity : null,
    );
  }
}

/// GPU-composited critically damped entrance/exit wrapper for inline banners.
class FolioBannerMotion extends StatefulWidget {
  const FolioBannerMotion({
    super.key,
    required this.visible,
    required this.child,
    this.beginOffset = const Offset(0, 0.08),
    this.duration,
    this.bottomSpacing = 0,
    this.reduceMotionOverride = false,
  });

  final bool visible, reduceMotionOverride;
  final Widget? child;
  final Offset beginOffset;
  final Duration? duration;
  final double bottomSpacing;

  @override
  State<FolioBannerMotion> createState() => _FolioBannerMotionState();
}

class _FolioBannerMotionState extends State<FolioBannerMotion>
    with SingleTickerProviderStateMixin {
  late final _driver = CriticallyDampedMotionDriver(
    vsync: this,
    onSettled: (t) {
      if (t <= 0.0 && !widget.visible && mounted) {
        setState(() => _lastChild = null);
      }
    },
  );
  late final _slide = _unitTween(
    _driver.animation,
    widget.beginOffset,
    Offset.zero,
  );
  Widget? _lastChild;
  bool _initialized = false;

  bool get _reduce => _reduceMotion(context, widget.reduceMotionOverride);

  void _sync(bool wasVisible) {
    final show = widget.visible && widget.child != null;
    if (show) _lastChild = widget.child;
    if (_reduce || (!show && _lastChild == null)) {
      if (!show) _lastChild = null;
      _driver.snapTo(show ? 1.0 : 0.0);
      return;
    }
    if (show && (!wasVisible || !_initialized)) {
      _driver.animateTo(1.0, reduced: false);
    } else if (!show) {
      _driver.animateTo(0.0, reduced: false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync(_initialized && widget.visible);
    _initialized = true;
  }

  @override
  void didUpdateWidget(covariant FolioBannerMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync(oldWidget.visible && oldWidget.child != null);
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.visible ? widget.child : (widget.child ?? _lastChild);
    if (active == null ||
        (!widget.visible && (_reduce || _driver.isDismissed))) {
      return const SizedBox.shrink();
    }
    final content = widget.bottomSpacing > 0
        ? Padding(
            padding: EdgeInsetsDirectional.only(bottom: widget.bottomSpacing),
            child: active,
          )
        : active;
    if (_reduce) return content;
    return IgnorePointer(
      ignoring: !widget.visible,
      child: RepaintBoundary(
        child: _wrapMotionLayer(
          context,
          child: content,
          slide: _slide,
          opacity: _driver.animation,
        ),
      ),
    );
  }
}

/// GPU-composited critically damped continuity transition starting settled (`1.0`).
class FolioSwitchTransition extends StatefulWidget {
  const FolioSwitchTransition({
    super.key,
    required this.transitionKey,
    required this.child,
    this.beginOffset = const Offset(0, 0.012),
    this.beginOpacity = 0.0,
    this.duration,
    this.reduceMotionOverride = false,
  });

  final Object? transitionKey;
  final Widget child;
  final Offset beginOffset;
  final double beginOpacity;
  final Duration? duration;
  final bool reduceMotionOverride;

  @override
  State<FolioSwitchTransition> createState() => _FolioSwitchTransitionState();
}

class _FolioSwitchTransitionState extends State<FolioSwitchTransition>
    with SingleTickerProviderStateMixin {
  late final _driver = CriticallyDampedMotionDriver(
    vsync: this,
    initialValue: 1.0,
    openSpring: BistreMotion.hoverLiftSpring,
    onSettled: (_) {
      if (mounted) setState(() {});
    },
  );
  late var _slide = _unitTween(
    _driver.animation,
    widget.beginOffset,
    Offset.zero,
  );
  late var _opacity = _unitTween(_driver.animation, widget.beginOpacity, 1.0);

  bool get _reduce => _reduceMotion(context, widget.reduceMotionOverride);

  @override
  void didUpdateWidget(covariant FolioSwitchTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.beginOffset != widget.beginOffset) {
      _slide = _unitTween(_driver.animation, widget.beginOffset, Offset.zero);
    }
    if (oldWidget.beginOpacity != widget.beginOpacity) {
      _opacity = _unitTween(_driver.animation, widget.beginOpacity, 1.0);
    }
    if (oldWidget.transitionKey == widget.transitionKey) return;
    _driver.animateTo(1.0, reduced: _reduce, from: 0.0, velocity: 0.0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_driver.isAnimating && _reduce) _driver.snapTo(1.0);
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_reduce || (!_driver.isAnimating && _driver.value >= 1.0)) {
      return widget.child;
    }
    return _wrapMotionLayer(
      context,
      child: widget.child,
      slide: widget.beginOffset != Offset.zero ? _slide : null,
      opacity: widget.beginOpacity < 1.0 ? _opacity : null,
    );
  }
}
