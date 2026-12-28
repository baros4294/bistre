import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../overlays/bistre_modal_dialog.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';

export '../overlays/bistre_bottom_sheet.dart';
export '../overlays/bistre_modal_dialog.dart';
export 'folio_activity_indicators.dart';
export 'folio_toast_banner.dart';
export 'folio_top_banner.dart';

/// Smooth GPU-composited entrance animation (transform + optional opacity, zero layout passes).
/// Isolates the animated layer in a [RepaintBoundary] only while in flight.
/// Automatically resolves to instant render when reduced motion or reducedEffects is active.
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

  /// Pop-in pills (toasts, Jump to latest) also grow from this scale (DESIGN §6: 0.90).
  final double beginScale, beginOpacity;
  final AlignmentGeometry scaleAlignment;
  final bool fade, reduceMotionOverride;
  final Duration? duration;
  final Duration delay;
  final Curve? curve;

  @override
  State<FolioFadeSlide> createState() => _FolioFadeSlideState();
}

mixin _OverlayMotionMixin<T extends StatefulWidget>
    on State<T>, SingleTickerProviderStateMixin<T> {
  bool get overlayReduceMotionOverride;
  Duration get overlayMotionDuration => BistreMotion.arriving;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: overlayMotionDuration,
  );
  bool _started = false;

  void _syncMotion() {
    final dur =
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: overlayReduceMotionOverride,
        )
        ? Duration.zero
        : overlayMotionDuration;
    if (dur == Duration.zero) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 1.0;
      _started = true;
      return;
    }
    if (_started) return;
    _started = true;
    _controller.duration = dur;
    _controller.forward().ignore();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}

class _FolioFadeSlideState extends State<FolioFadeSlide>
    with SingleTickerProviderStateMixin, _OverlayMotionMixin {
  Curve get _effectiveCurve {
    final baseCurve = widget.curve ?? BistreMotion.easeOut;
    if (widget.delay <= Duration.zero) return baseCurve;
    final totalMs = overlayMotionDuration.inMilliseconds;
    if (totalMs <= 0) return baseCurve;
    final begin = (widget.delay.inMilliseconds / totalMs).clamp(0.0, 0.92);
    return Interval(begin, 1.0, curve: baseCurve);
  }

  late final CurvedAnimation _progress = CurvedAnimation(
    parent: _controller,
    curve: _effectiveCurve,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_progress);
  late final Animation<double> _scale = Tween<double>(
    begin: widget.beginScale,
    end: 1,
  ).animate(_progress);
  late final Animation<double> _opacity = widget.beginOpacity <= 0.0
      ? _progress
      : Tween<double>(begin: widget.beginOpacity, end: 1.0).animate(_progress);

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  bool get overlayReduceMotionOverride => widget.reduceMotionOverride;

  @override
  Duration get overlayMotionDuration =>
      (widget.duration ?? BistreMotion.arriving) + widget.delay;

  @override
  Widget build(BuildContext context) {
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return widget.child;
    }
    final dir = Directionality.maybeOf(context);
    Widget layer = widget.child;
    if (widget.beginScale != 1.0) {
      layer = ScaleTransition(
        scale: _scale,
        alignment: widget.scaleAlignment.resolve(dir),
        child: layer,
      );
    }
    if (widget.beginOffset != Offset.zero) {
      layer = SlideTransition(
        position: _slide,
        // A sideways start offset is measured from the reading start, so RTL mirrors it.
        textDirection: dir,
        child: layer,
      );
    }
    if (!widget.fade) return layer;
    return FadeTransition(
      opacity: _opacity,
      alwaysIncludeSemantics: true,
      child: layer,
    );
  }
}

/// GPU-composited entrance/exit wrapper for inline composer banners (`SlideTransition` +
/// `FadeTransition`, zero `saveLayer`). Omits transition wrappers altogether when
/// [BistreMotion.shouldReduceMotion] is active, and applies [bottomSpacing] only while mounted.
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
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration ?? BistreMotion.arriving,
    reverseDuration: BistreMotion.close,
  );
  late final CurvedAnimation _progress = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
    reverseCurve: BistreMotion.easeIn,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_progress);

  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !widget.visible && mounted) {
      setState(() {});
    }
  }

  void _syncMotion({required bool wasVisible}) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (widget.child == null) {
      _controller
        ..stop()
        ..value = 0.0;
      return;
    }
    if (reduce) {
      _controller
        ..stop()
        ..value = widget.visible ? 1.0 : 0.0;
      return;
    }
    _controller.duration = widget.duration ?? BistreMotion.arriving;
    if (widget.visible && (!wasVisible || !_initialized)) {
      _controller.forward().ignore();
    } else if (!widget.visible && wasVisible) {
      _controller.reverse().ignore();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion(wasVisible: _initialized ? widget.visible : false);
    _initialized = true;
  }

  @override
  void didUpdateWidget(covariant FolioBannerMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion(wasVisible: oldWidget.visible);
  }

  @override
  void dispose() {
    _progress.dispose();
    _controller
      ..removeStatusListener(_onStatus)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final active = widget.child;
    if (active == null ||
        (!widget.visible && (reduce || _controller.isDismissed))) {
      return const SizedBox.shrink();
    }
    final content = widget.bottomSpacing > 0
        ? Padding(
            padding: EdgeInsetsDirectional.only(bottom: widget.bottomSpacing),
            child: active,
          )
        : active;
    if (reduce) return content;
    return FadeTransition(
      opacity: _progress,
      alwaysIncludeSemantics: true,
      child: SlideTransition(
        position: _slide,
        textDirection: Directionality.maybeOf(context),
        child: content,
      ),
    );
  }
}

/// GPU-composited modal scrim + scale/slide/fade sheet with Escape & backdrop dismissal.
/// Animates the backdrop scrim via direct color alpha (zero full-screen `saveLayer`).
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
  AnimationController? _controller;
  CurvedAnimation? _standaloneFade;
  CurvedAnimation? _routeFade;
  Animation<double>? _boundRouteAnim;
  bool _standaloneStarted = false;
  bool _exitNotified = false;
  late final int _overlayDepth;

  void _onControllerStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed &&
        !widget.visible &&
        !_exitNotified &&
        mounted) {
      _exitNotified = true;
      widget.onExitComplete?.call();
    }
  }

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
          curve: BistreMotion.easeOut,
          reverseCurve: BistreMotion.easeIn,
        );
      }
      return;
    }
    if (_boundRouteAnim != null) {
      _routeFade?.dispose();
      _routeFade = null;
      _boundRouteAnim = null;
    }
    final dur =
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )
        ? Duration.zero
        : (widget.duration ?? BistreMotion.arriving);
    final ctrl = _controller ??= AnimationController(
      vsync: this,
      duration: dur == Duration.zero ? BistreMotion.arriving : dur,
      reverseDuration: BistreMotion.leaving,
    )..addStatusListener(_onControllerStatus);
    _standaloneFade ??= CurvedAnimation(
      parent: ctrl,
      curve: BistreMotion.easeOut,
      reverseCurve: BistreMotion.easeIn,
    );
    if (dur == Duration.zero) {
      if (ctrl.isAnimating) ctrl.stop();
      ctrl.value = widget.visible ? 1.0 : 0.0;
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
    ctrl.duration = dur;
    if (!widget.visible) {
      if (ctrl.status != AnimationStatus.reverse &&
          ctrl.status != AnimationStatus.dismissed) {
        ctrl.reverse().ignore();
      }
      return;
    }
    _exitNotified = false;
    if (!_standaloneStarted || ctrl.status == AnimationStatus.reverse) {
      _standaloneStarted = true;
      ctrl.forward().ignore();
    }
  }

  @override
  void dispose() {
    _routeFade?.dispose();
    _standaloneFade?.dispose();
    _controller
      ?..removeStatusListener(_onControllerStatus)
      ..dispose();
    HoverHint.endOverlay();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.maybeOf(context);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final progress = reduce
        ? kAlwaysCompleteAnimation
        : (_routeFade ?? _standaloneFade ?? kAlwaysCompleteAnimation);
    final slideBegin = widget.slideBeginOffset;
    final resolvedScaleAlign = widget.scaleAlignment.resolve(dir);
    final defaultDySign = resolvedScaleAlign.y < 0 ? -0.018 : 0.018;
    final Widget motionChild = FadeTransition(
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
                  final offset = Offset(
                    slideBegin.dx * (1.0 - t),
                    slideBegin.dy * (1.0 - t),
                  );
                  return FractionalTranslation(
                    translation: dir == TextDirection.rtl
                        ? Offset(-offset.dx, offset.dy)
                        : offset,
                    child: child,
                  );
                }
                final s = 0.96 + 0.04 * t;
                final dy = defaultDySign * (1.0 - t);
                return FractionalTranslation(
                  translation: Offset(0, dy),
                  child: Transform(
                    alignment: resolvedScaleAlign,
                    transform: s == 1.0
                        ? Matrix4.identity()
                        : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
                    child: child,
                  ),
                );
              },
            ),
    );
    final Widget scrimChild = reduce && widget.dragDismissProgress == null
        ? ColoredBox(color: theme.scrim)
        : RepaintBoundary(
            child: AnimatedBuilder(
              animation: widget.dragDismissProgress == null
                  ? progress
                  : Listenable.merge([progress, widget.dragDismissProgress]),
              builder: (context, _) {
                final dragFade = widget.dragDismissProgress == null
                    ? 1.0
                    : (1.0 - widget.dragDismissProgress!.value).clamp(0.0, 1.0);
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

/// GPU-composited VSYNC continuity transition for thread switches and shell destinations.
/// Starts settled (`1.0`) on initial mount so cold-start frames never flash blank, and runs
/// a crisp `FadeTransition` + micro-offset `SlideTransition` only when [transitionKey] changes.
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
  late final AnimationController _controller = AnimationController(
    vsync: this,
    value: 1.0,
    duration: widget.duration ?? BistreMotion.micro,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
  );
  late Animation<Offset> _slide = _buildSlide();
  late Animation<double> _opacity = _buildOpacity();

  Animation<Offset> _buildSlide() => Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_curved);

  Animation<double> _buildOpacity() =>
      Tween<double>(begin: widget.beginOpacity, end: 1.0).animate(_curved);

  @override
  void didUpdateWidget(covariant FolioSwitchTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.beginOffset != widget.beginOffset) _slide = _buildSlide();
    if (oldWidget.beginOpacity != widget.beginOpacity) {
      _opacity = _buildOpacity();
    }
    if (oldWidget.transitionKey == widget.transitionKey) return;
    final reduced = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    if (reduced) {
      _controller
        ..stop()
        ..value = 1.0;
      return;
    }
    _controller
      ..duration = widget.duration ?? BistreMotion.micro
      ..forward(from: 0.0).ignore();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller.isAnimating &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride,
        )) {
      _controller
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return widget.child;
    }
    Widget layer = widget.child;
    if (widget.beginOffset != Offset.zero) {
      layer = SlideTransition(
        position: _slide,
        textDirection: Directionality.maybeOf(context),
        child: layer,
      );
    }
    if (widget.beginOpacity >= 1.0) return layer;
    return FadeTransition(
      opacity: _opacity,
      alwaysIncludeSemantics: true,
      child: layer,
    );
  }
}
