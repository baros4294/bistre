part of 'bistre_motion_widgets.dart';

/// GPU-composited scale, fractional-slide, and optional subtle 3D perspective
/// folio settle driven by a unit `0..1` [progress].
Widget bistreScaleSlideTransition({
  required Animation<double> progress,
  required Widget child,
  required Alignment scaleAlignment,
  required double beginScale,
  required double dyBegin,
  double perspectiveTilt = 0.0,
}) => AnimatedBuilder(
  animation: progress,
  child: child,
  builder: (_, c) {
    final t = progress.value.clamp(0.0, 1.0);
    final s = beginScale + (1.0 - beginScale) * t;
    final tilt = perspectiveTilt * (1.0 - t);
    final Matrix4 m;
    if ((s - 1.0).abs() < 1e-4 && tilt.abs() < 1e-4) {
      m = Matrix4.identity();
    } else {
      m = Matrix4.identity();
      if (tilt.abs() >= 1e-4) {
        m
          ..setEntry(3, 2, 0.0012)
          ..rotateX(tilt);
      }
      if ((s - 1.0).abs() >= 1e-4) {
        m.scaleByDouble(s, s, 1, 1);
      }
    }
    return FractionalTranslation(
      translation: Offset(0, dyBegin * (1.0 - t)),
      child: Transform(alignment: scaleAlignment, transform: m, child: c),
    );
  },
);

/// GPU-composited modal scrim + critically damped sheet with Escape dismissal.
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

  bool get _reduce => _reduceMotion(context, widget.reduceMotionOverride);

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

  void _clearRouteAnim() {
    _routeFade?.dispose();
    _routeFade = null;
    _boundRouteAnim = null;
  }

  void _syncDriver() {
    final route = ModalRoute.of(context);
    final routeAnim = route is BistreModalRoute ? route.animation : null;
    if (routeAnim != null) {
      if (_boundRouteAnim != routeAnim) {
        _clearRouteAnim();
        _boundRouteAnim = routeAnim;
        _routeFade = CurvedAnimation(
          parent: routeAnim,
          curve: CriticallyDampedSpringCurve.open,
          reverseCurve: CriticallyDampedSpringCurve.close,
        );
      }
      return;
    }
    if (_boundRouteAnim != null) _clearRouteAnim();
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
      if (drv.target != 0.0 || drv.value > 0.0)
        drv.animateTo(0.0, reduced: false);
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

  Widget _buildMotionChild(
    Animation<double> progress,
    TextDirection? dir,
    bool reduce,
  ) {
    final slideBegin = widget.slideBeginOffset;
    final scaleAlign = widget.scaleAlignment.resolve(dir);
    return FadeTransition(
      opacity: progress,
      alwaysIncludeSemantics: true,
      child: reduce
          ? widget.child
          : slideBegin != null
          ? AnimatedBuilder(
              animation: progress,
              child: widget.child,
              builder: (_, child) {
                final t = 1.0 - progress.value;
                final dx = slideBegin.dx * t;
                return FractionalTranslation(
                  translation: Offset(
                    dir == TextDirection.rtl ? -dx : dx,
                    slideBegin.dy * t,
                  ),
                  child: child,
                );
              },
            )
          : bistreScaleSlideTransition(
              progress: progress,
              child: widget.child,
              scaleAlignment: scaleAlign,
              beginScale: 0.935,
              dyBegin: scaleAlign.y < 0 ? -0.028 : 0.030,
              perspectiveTilt: scaleAlign.y < 0 ? -0.050 : 0.052,
            ),
    );
  }

  Widget _buildScrim(
    BistreThemeData theme,
    Animation<double> progress,
    bool reduce,
  ) {
    final drag = widget.dragDismissProgress;
    if (reduce && drag == null) return ColoredBox(color: theme.scrim);
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: drag == null ? progress : Listenable.merge([progress, drag]),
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
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.maybeOf(context);
    final reduce = _reduce;
    final progress = reduce
        ? kAlwaysCompleteAnimation
        : (_routeFade ?? _driver?.animation ?? kAlwaysCompleteAnimation);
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
                child: _buildScrim(theme, progress, reduce),
              ),
              HoverHint.overlayScope(
                depth: _overlayDepth,
                child: BistreSafeArea(
                  start: widget.safeAreaHorizontal,
                  end: widget.safeAreaHorizontal,
                  bottom: widget.safeAreaBottom,
                  includeKeyboard: widget.safeAreaBottom,
                  child: RepaintBoundary(
                    child: _buildMotionChild(progress, dir, reduce),
                  ).align(widget.alignment),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
