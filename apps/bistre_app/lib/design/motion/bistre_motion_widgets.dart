import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../overlays/bistre_modal_dialog.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';
import 'disclosure_reveal.dart'
    show ClampedStartSimulation, CriticallyDampedSpringSimulation;
import 'drawer_motion_core.dart' show ClampedUnitAnimation;
import 'folio_presence.dart';

export '../overlays/bistre_bottom_sheet.dart';
export '../overlays/bistre_modal_dialog.dart';
export 'folio_activity_indicators.dart';
export 'folio_presence.dart';
export 'folio_surface_deck.dart';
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
    stiffness: 1550.0,
    settleSeconds: 0.18,
  );
  static const CriticallyDampedSpringCurve close = CriticallyDampedSpringCurve(
    stiffness: 2350.0,
    settleSeconds: 0.13,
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
      SpringDescription.withDampingRatio(mass: 1.0, stiffness: 2200.0);
  static final SpringDescription _kDefaultCloseSpring =
      SpringDescription.withDampingRatio(mass: 1.0, stiffness: 4100.0);

  /// Returns a critically damped (`ratio = 1.0`) spring calibrated to reach visual
  /// settlement (`omega * t = 8.4`, ~99.8%) at [duration].
  static SpringDescription springForDuration(Duration duration) {
    final sec = (duration.inMicroseconds / 1e6).clamp(0.04, 1.0);
    final omega = 8.4 / sec;
    return SpringDescription.withDampingRatio(
      mass: 1.0,
      stiffness: omega * omega,
    );
  }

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
    final sim = ClampedStartSimulation(
      CriticallyDampedSpringSimulation(
        stiffness: desc.stiffness,
        mass: desc.mass,
        start: start,
        end: target,
        velocity: velocity ?? _ctrl.velocity,
        tolerance: tolerance,
      ),
      firstStepSec: 1.0 / 60.0,
    );
    unawaited(
      _ctrl.animateWith(sim).then((_) {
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
    this.beginPerspectiveTilt = 0.0,
    this.scaleAlignment = Alignment.center,
    this.fade = false,
    this.duration,
    this.delay = Duration.zero,
    this.curve,
    this.reduceMotionOverride = false,
  });

  final Widget child;
  final Offset beginOffset;
  final double beginScale, beginOpacity, beginPerspectiveTilt;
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
    openSpring: CriticallyDampedMotionDriver.springForDuration(
      widget.duration ?? BistreMotion.open,
    ),
  );
  late var _slide = _unitTween(
    _driver.animation,
    widget.beginOffset,
    Offset.zero,
  );
  late var _scale = _unitTween(_driver.animation, widget.beginScale, 1.0);
  late var _opacity = _makeOpacity(widget.beginOpacity);
  Timer? _delayTimer;
  bool _started = false;

  Animation<double> _makeOpacity(double begin) => begin <= 0.0
      ? _driver.animation
      : _unitTween(_driver.animation, begin, 1.0);

  bool get _snap =>
      _reduceMotion(context, widget.reduceMotionOverride) ||
      widget.duration == Duration.zero ||
      !TickerMode.valuesOf(context).enabled;

  SpringDescription get _spring =>
      CriticallyDampedMotionDriver.springForDuration(
        widget.duration ?? BistreMotion.open,
      );

  void _sync() {
    if (_snap) {
      _delayTimer?.cancel();
      _driver.snapTo(1.0);
      _started = true;
      return;
    }
    if (_started) return;
    _started = true;
    if (widget.delay > Duration.zero) {
      _delayTimer = Timer(widget.delay, () {
        if (mounted) _driver.animateTo(1.0, reduced: _snap, spring: _spring);
      });
    } else {
      _driver.animateTo(1.0, reduced: false, spring: _spring);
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
    if (oldWidget.beginOffset != widget.beginOffset) {
      _slide = _unitTween(_driver.animation, widget.beginOffset, Offset.zero);
    }
    if (oldWidget.beginScale != widget.beginScale) {
      _scale = _unitTween(_driver.animation, widget.beginScale, 1.0);
    }
    if (oldWidget.beginOpacity != widget.beginOpacity) {
      _opacity = _makeOpacity(widget.beginOpacity);
    }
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
    // Keep the motion wrapper shape stable when `_snap` flips on TickerMode or
    // reduceMotion changes (`_driver` is already snapped to `1.0`).
    if (widget.beginPerspectiveTilt != 0.0) {
      final dir = Directionality.maybeOf(context);
      final settled = bistreScaleSlideTransition(
        progress: _driver.animation,
        child: widget.child,
        scaleAlignment: widget.scaleAlignment.resolve(dir),
        beginScale: widget.beginScale,
        dyBegin: widget.beginOffset.dy,
        perspectiveTilt: widget.beginPerspectiveTilt,
      );
      return widget.fade
          ? FadeTransition(
              opacity: _opacity,
              alwaysIncludeSemantics: true,
              child: settled,
            )
          : settled;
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
class FolioBannerMotion extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final active = child;
    final content = active != null && bottomSpacing > 0
        ? Padding(
            padding: EdgeInsetsDirectional.only(bottom: bottomSpacing),
            child: active,
          )
        : active;
    return FolioPresence(
      visible: visible && content != null,
      enterDuration: duration ?? BistreMotion.open,
      exitDuration: duration ?? BistreMotion.close,
      beginOffset: beginOffset,
      reduceMotionOverride: reduceMotionOverride,
      child: content,
    );
  }
}

/// GPU-composited critically damped continuity transition starting settled (`1.0`).
///
/// Keeps single-child opacity solid (`1.0`, zero alpha-drop blink) and drives
/// directional slide at calibrated [duration] (`BistreMotion.travelling` default).
class FolioSwitchTransition extends StatefulWidget {
  const FolioSwitchTransition({
    super.key,
    required this.transitionKey,
    required this.child,
    this.beginOffset = const Offset(0, 0.012),
    this.duration,
    this.reduceMotionOverride = false,
  });

  final Object? transitionKey;
  final Widget child;
  final Offset beginOffset;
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
    openSpring: CriticallyDampedMotionDriver.springForDuration(
      widget.duration ?? BistreMotion.travelling,
    ),
  );
  late var _slide = _unitTween(
    _driver.animation,
    widget.beginOffset,
    Offset.zero,
  );

  bool get _snap =>
      _reduceMotion(context, widget.reduceMotionOverride) ||
      widget.duration == Duration.zero ||
      !TickerMode.valuesOf(context).enabled;

  @override
  void didUpdateWidget(covariant FolioSwitchTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.beginOffset != widget.beginOffset) {
      _slide = _unitTween(_driver.animation, widget.beginOffset, Offset.zero);
    }
    if (oldWidget.transitionKey == widget.transitionKey) return;
    _driver.animateTo(
      1.0,
      reduced: _snap,
      from: 0.0,
      velocity: 0.0,
      spring: CriticallyDampedMotionDriver.springForDuration(
        widget.duration ?? BistreMotion.travelling,
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_driver.isAnimating && _snap) _driver.snapTo(1.0);
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.beginOffset == Offset.zero) return widget.child;
    return _wrapMotionLayer(context, child: widget.child, slide: _slide);
  }
}
