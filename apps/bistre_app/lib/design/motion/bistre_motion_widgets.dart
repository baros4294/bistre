import 'package:flutter/widgets.dart';

import '../layout/bistre_safe_area.dart';
import '../overlays/hover_hint.dart';
import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';

export '../overlays/bistre_modal_dialog.dart';
export 'folio_activity_indicators.dart';
export 'folio_toast_banner.dart';
export 'folio_top_banner.dart';

/// Smooth GPU-composited entrance animation (transform + optional opacity, zero layout passes).
/// Defaults to [fade] = `false` to avoid `OpacityLayer` `saveLayer` allocations.
/// Automatically resolves to instant render when system reduced motion or user override is active.
class FolioFadeSlide extends StatefulWidget {
  const FolioFadeSlide({
    super.key,
    required this.child,
    this.beginOffset = const Offset(0, 0.035),
    this.beginScale = 1.0,
    this.fade = false,
    this.reduceMotionOverride = false,
  });

  final Widget child;
  final Offset beginOffset;

  /// Pop-in pills (toasts, Jump to latest) also grow from this scale (DESIGN §6: 0.90).
  final double beginScale;
  final bool fade, reduceMotionOverride;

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
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_opacity);
  late final Animation<double> _scale = Tween<double>(
    begin: widget.beginScale,
    end: 1,
  ).animate(_opacity);

  @override
  bool get overlayReduceMotionOverride => widget.reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final slid = SlideTransition(
      position: _slide,
      // A sideways start offset is measured from the reading start, so RTL mirrors it.
      textDirection: Directionality.maybeOf(context),
      child: widget.beginScale == 1.0
          ? widget.child
          : ScaleTransition(scale: _scale, child: widget.child),
    );
    if (!widget.fade) return slid;
    return FadeTransition(opacity: _opacity, child: slid);
  }
}

/// GPU-composited modal scrim + scale/slide sheet with Escape & backdrop dismissal.
/// Animates the backdrop scrim via direct color alpha (zero full-screen `saveLayer`).
class FolioModalBackdrop extends StatefulWidget {
  const FolioModalBackdrop({
    super.key,
    required this.onDismiss,
    required this.child,
    this.reduceMotionOverride = false,
    this.alignment = AlignmentDirectional.center,
    this.duration,
    this.slideBeginOffset,
    this.debugLabel = 'modal',
    this.registerInPopoverRegistry = false,
  });

  final VoidCallback? onDismiss;
  final Widget child;
  final bool reduceMotionOverride, registerInPopoverRegistry;
  final AlignmentGeometry alignment;
  final Duration? duration;
  final Offset? slideBeginOffset;
  final String debugLabel;

  @override
  State<FolioModalBackdrop> createState() => _FolioModalBackdropState();
}

class _FolioModalBackdropState extends State<FolioModalBackdrop>
    with SingleTickerProviderStateMixin, _OverlayMotionMixin {
  late final Animation<double> _fade = CurvedAnimation(
    parent: _controller,
    curve: BistreMotion.easeOut,
  );
  late final Animation<double> _scale = Tween<double>(
    begin: 0.96,
    end: 1.0,
  ).animate(_fade);
  late final int _overlayDepth;

  @override
  void initState() {
    super.initState();
    _overlayDepth = HoverHint.beginOverlay();
  }

  @override
  void dispose() {
    HoverHint.endOverlay();
    super.dispose();
  }

  @override
  bool get overlayReduceMotionOverride => widget.reduceMotionOverride;

  @override
  Duration get overlayMotionDuration =>
      widget.duration ?? BistreMotion.arriving;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final slideBegin = widget.slideBeginOffset;
    final motionChild = slideBegin != null
        ? SlideTransition(
            position: Tween<Offset>(
              begin: slideBegin,
              end: Offset.zero,
            ).animate(_fade),
            textDirection: Directionality.maybeOf(context),
            child: widget.child,
          )
        : ScaleTransition(scale: _scale, child: widget.child);
    return modalRouteSemantics(
      child: BistreOverlayFocusTrap(
        debugLabel: widget.debugLabel,
        registerInPopoverRegistry: widget.registerInPopoverRegistry,
        onDismiss: widget.onDismiss,
        child: Stack(
          fit: StackFit.expand,
          children: [
            overlayDismissBackdrop(
              context,
              onDismiss: widget.onDismiss,
              child: AnimatedBuilder(
                animation: _fade,
                builder: (context, _) => ColoredBox(
                  color: theme.scrim.withValues(
                    alpha: theme.scrim.a * _fade.value,
                  ),
                ),
              ),
            ),
            HoverHint.overlayScope(
              depth: _overlayDepth,
              child: BistreSafeArea(
                includeKeyboard: true,
                child: RepaintBoundary(child: motionChild)
                    .align(widget.alignment),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
