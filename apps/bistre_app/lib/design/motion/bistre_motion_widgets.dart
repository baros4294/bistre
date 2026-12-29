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

export '../overlays/bistre_bottom_sheet.dart';
export '../overlays/bistre_modal_dialog.dart';
export 'folio_activity_indicators.dart';
export 'folio_toast_banner.dart';
export 'folio_top_banner.dart';

/// Analytical critically damped spring curve (`b^2 = 4mk`, zero overshoot) for
/// `PageRoute` transitions whose linear `[0, 1]` controller is owned by `Navigator`.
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

class _ClampedUnitSpring extends Animation<double>
    with AnimationWithParentMixin<double> {
  _ClampedUnitSpring(this.parent);

  @override
  final Animation<double> parent;

  @override
  double get value => parent.value.clamp(0.0, 1.0);
}

/// Shared critically damped spring driver (`0..1` unit progress) matching
/// `SidebarDock` physics, with mid-flight velocity continuity and `0 ms` snap
/// under reduced motion.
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
    animation = _ClampedUnitSpring(_ctrl);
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
      if (_ctrl.isAnimating) _ctrl.stop();
      _ctrl.value = target;
      return;
    }
    final start =
        from ?? (unbounded ? _ctrl.value : _ctrl.value.clamp(0.0, 1.0));
    if (from != null) _ctrl.value = start;
    if ((start - target).abs() <= tolerance.distance &&
        (velocity ?? _ctrl.velocity).abs() <= tolerance.velocity) {
      if (_ctrl.isAnimating) _ctrl.stop();
      _ctrl.value = target;
      final settled = onSettled;
      if (settled != null) {
        scheduleMicrotask(() {
          if (_disposed || gen != _generation) return;
          settled(target);
        });
      }
      return;
    }
    final desc = spring ?? (target >= start ? openSpring : closeSpring);
    final sim = CriticallyDampedSpringSimulation(
      stiffness: desc.stiffness,
      mass: desc.mass,
      start: start,
      end: target,
      velocity: velocity ?? _ctrl.velocity,
      tolerance: tolerance,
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
  late final CriticallyDampedMotionDriver _driver =
      CriticallyDampedMotionDriver(vsync: this);
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_driver.animation);
  late final Animation<double> _scale = Tween<double>(
    begin: widget.beginScale,
    end: 1.0,
  ).animate(_driver.animation);
  late final Animation<double> _opacity = widget.beginOpacity <= 0.0
      ? _driver.animation
      : Tween<double>(
          begin: widget.beginOpacity,
          end: 1.0,
        ).animate(_driver.animation);
  Timer? _delayTimer;
  bool _started = false;

  bool get _reduce => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _sync() {
    if (_reduce || widget.duration == Duration.zero) {
      _delayTimer?.cancel();
      _delayTimer = null;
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
      return;
    }
    _driver.animateTo(1.0, reduced: false);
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
    if (_reduce) return widget.child;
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
  late final CriticallyDampedMotionDriver _driver =
      CriticallyDampedMotionDriver(
        vsync: this,
        onSettled: (t) {
          if (t <= 0.0 && !widget.visible && mounted) setState(() {});
        },
      );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_driver.animation);
  bool _initialized = false;

  bool get _reduce => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _sync({required bool wasVisible}) {
    if (widget.child == null) {
      _driver.snapTo(0.0);
      return;
    }
    if (_reduce) {
      _driver.snapTo(widget.visible ? 1.0 : 0.0);
      return;
    }
    if (widget.visible && (!wasVisible || !_initialized)) {
      _driver.animateTo(1.0, reduced: false);
    } else if (!widget.visible && wasVisible) {
      _driver.animateTo(0.0, reduced: false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync(wasVisible: _initialized ? widget.visible : false);
    _initialized = true;
  }

  @override
  void didUpdateWidget(covariant FolioBannerMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync(wasVisible: oldWidget.visible);
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.child;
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
    return _wrapMotionLayer(
      context,
      child: content,
      slide: _slide,
      opacity: _driver.animation,
    );
  }
}

/// GPU-composited modal scrim + critically damped scale/slide/fade sheet with Escape &
/// backdrop dismissal. Animates scrim via direct color alpha (zero full-screen `saveLayer`).
class FolioModalBackdrop extends StatefulWidget {
  const FolioModalBackdrop({
    super.key,
    required this.onDismiss,
    required this.child,
    this.reduceMotionOverride = false,
    this.alignment = AlignmentDirectional.center,
    this.scaleAlignment = Alignment.center,
    this.visible = true,
    this.onExitComplete,
    this.duration,
    this.slideBeginOffset,
    this.debugLabel = 'modal',
    this.registerInPopoverRegistry = false,
    this.safeAreaBottom = true,
    this.safeAreaHorizontal = true,
    this.dragDismissProgress,
  });

  final VoidCallback? onDismiss, onExitComplete;
  final Widget child;
  final bool reduceMotionOverride,
      registerInPopoverRegistry,
      visible,
      safeAreaBottom,
      safeAreaHorizontal;
  final AlignmentGeometry alignment, scaleAlignment;
  final Duration? duration;
  final Offset? slideBeginOffset;
  final String debugLabel;
  final ValueListenable<double>? dragDismissProgress;

  @override
  State<FolioModalBackdrop> createState() => _FolioModalBackdropState();
}

class _FolioModalBackdropState extends State<FolioModalBackdrop>
    with SingleTickerProviderStateMixin {
  CriticallyDampedMotionDriver? _driver;
  CurvedAnimation? _routeFade;
  Animation<double>? _boundRouteAnim;
  bool _standaloneStarted = false, _exitNotified = false;
  late final int _overlayDepth;

  bool get _reduce => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    _overlayDepth = HoverHint.beginOverlay();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncDriver();
  }

  @override
  void didUpdateWidget(covariant FolioModalBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncDriver();
  }

  void _syncDriver() {
    final route = ModalRoute.of(context);
    final routeAnim = route is BistreModalRoute ? route.animation : null;
    if (routeAnim != null) {
      if (_boundRouteAnim != routeAnim) {
        _routeFade?.dispose();
        _boundRouteAnim = routeAnim;
        _routeFade = CurvedAnimation(
          parent: routeAnim,
          curve: CriticallyDampedSpringCurve.open,
          reverseCurve: CriticallyDampedSpringCurve.close,
        );
      }
      return;
    }
    if (_boundRouteAnim != null) {
      _routeFade?.dispose();
      _routeFade = null;
      _boundRouteAnim = null;
    }
    final drv = _driver ??= CriticallyDampedMotionDriver(
      vsync: this,
      onSettled: (t) {
        if (t <= 0.0 && !_exitNotified && mounted && !widget.visible) {
          _exitNotified = true;
          widget.onExitComplete?.call();
        }
      },
    );
    if (_reduce || widget.duration == Duration.zero) {
      drv.snapTo(widget.visible ? 1.0 : 0.0);
      _standaloneStarted = true;
      if (widget.visible) {
        _exitNotified = false;
      } else if (!_exitNotified) {
        _exitNotified = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !widget.visible) widget.onExitComplete?.call();
        });
      }
      return;
    }
    if (!widget.visible) {
      if (drv.target != 0.0 || drv.value > 0.0) {
        drv.animateTo(0.0, reduced: false);
      }
      return;
    }
    _exitNotified = false;
    if (!_standaloneStarted || drv.target != 1.0) {
      _standaloneStarted = true;
      drv.animateTo(1.0, reduced: false);
    }
  }

  @override
  void dispose() {
    _routeFade?.dispose();
    _driver?.dispose();
    HoverHint.endOverlay();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.maybeOf(context);
    final reduce = _reduce;
    final progress = reduce
        ? kAlwaysCompleteAnimation
        : (_routeFade ?? _driver?.animation ?? kAlwaysCompleteAnimation);
    final slideBegin = widget.slideBeginOffset;
    final scaleAlign = widget.scaleAlignment.resolve(dir);
    final dySign = scaleAlign.y < 0 ? -0.018 : 0.018;
    final motionChild = FadeTransition(
      opacity: progress,
      alwaysIncludeSemantics: true,
      child: reduce
          ? widget.child
          : AnimatedBuilder(
              animation: progress,
              child: widget.child,
              builder: (_, child) {
                final t = progress.value;
                if (slideBegin != null) {
                  final dx = slideBegin.dx * (1.0 - t);
                  final dy = slideBegin.dy * (1.0 - t);
                  return FractionalTranslation(
                    translation: Offset(
                      dir == TextDirection.rtl ? -dx : dx,
                      dy,
                    ),
                    child: child,
                  );
                }
                final s = 0.96 + 0.04 * t;
                return FractionalTranslation(
                  translation: Offset(0, dySign * (1.0 - t)),
                  child: Transform(
                    alignment: scaleAlign,
                    transform: s == 1.0
                        ? Matrix4.identity()
                        : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
                    child: child,
                  ),
                );
              },
            ),
    );
    final drag = widget.dragDismissProgress;
    final scrimChild = reduce && drag == null
        ? ColoredBox(color: theme.scrim)
        : RepaintBoundary(
            child: AnimatedBuilder(
              animation: drag == null
                  ? progress
                  : Listenable.merge([progress, drag]),
              builder: (_, _) {
                final dragFade = drag == null
                    ? 1.0
                    : (1.0 - drag.value).clamp(0.0, 1.0);
                return ColoredBox(
                  color: theme.scrim.withValues(
                    alpha: theme.scrim.a * progress.value * dragFade,
                  ),
                );
              },
            ),
          );
    return IgnorePointer(
      ignoring: !widget.visible,
      child: modalRouteSemantics(
        child: BistreOverlayFocusTrap(
          debugLabel: widget.debugLabel,
          registerInPopoverRegistry: widget.registerInPopoverRegistry,
          onDismiss: widget.visible ? widget.onDismiss : null,
          child: Stack(
            fit: StackFit.expand,
            children: [
              overlayDismissBackdrop(
                context,
                onDismiss: widget.visible ? widget.onDismiss : null,
                child: scrimChild,
              ),
              HoverHint.overlayScope(
                depth: _overlayDepth,
                child: BistreSafeArea(
                  start: widget.safeAreaHorizontal,
                  end: widget.safeAreaHorizontal,
                  bottom: widget.safeAreaBottom,
                  includeKeyboard: widget.safeAreaBottom,
                  child: RepaintBoundary(child: motionChild)
                      .align(widget.alignment),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// GPU-composited critically damped continuity transition for onboarding steps,
/// thread switches, and shell destinations. Starts settled (`1.0`) on mount.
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
  late final CriticallyDampedMotionDriver _driver =
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: 1.0,
        openSpring: BistreMotion.hoverLiftSpring,
      );
  late Animation<Offset> _slide = _buildSlide();
  late Animation<double> _opacity = _buildOpacity();

  Animation<Offset> _buildSlide() => Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_driver.animation);

  Animation<double> _buildOpacity() => Tween<double>(
    begin: widget.beginOpacity,
    end: 1.0,
  ).animate(_driver.animation);

  bool get _reduce => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didUpdateWidget(covariant FolioSwitchTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.beginOffset != widget.beginOffset) _slide = _buildSlide();
    if (oldWidget.beginOpacity != widget.beginOpacity)
      _opacity = _buildOpacity();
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
    if (_reduce) return widget.child;
    return _wrapMotionLayer(
      context,
      child: widget.child,
      slide: widget.beginOffset != Offset.zero ? _slide : null,
      opacity: widget.beginOpacity < 1.0 ? _opacity : null,
    );
  }
}
