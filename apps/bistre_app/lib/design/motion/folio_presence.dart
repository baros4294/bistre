import 'package:flutter/widgets.dart';

import '../overlays/overlay_focus_trap.dart' show excludeInertSubtree;
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart' show CriticallyDampedMotionDriver;

/// Calibrated critically damped enter/exit visibility host (`0 ms` under reduced
/// motion or disabled `TickerMode`), aligned to [BistreMotion] tokens.
class FolioPresence extends StatefulWidget {
  const FolioPresence({
    super.key,
    required this.visible,
    required this.child,
    this.animateEntrance = true,
    this.enterDuration = BistreMotion.open,
    this.exitDuration = BistreMotion.close,
    this.beginOpacity = 0.0,
    this.beginOffset = Offset.zero,
    this.beginScale = 1.0,
    this.scaleAlignment = Alignment.center,
    this.clipSize = false,
    this.clipAxis = Axis.vertical,
    this.reduceMotionOverride = false,
    this.onEntered,
    this.onExitComplete,
    this.progressBuilder,
  });

  final bool visible, animateEntrance, clipSize, reduceMotionOverride;
  final Widget? child;
  final Duration enterDuration, exitDuration;
  final double beginOpacity, beginScale;
  final Offset beginOffset;
  final AlignmentGeometry scaleAlignment;
  final Axis clipAxis;
  final VoidCallback? onEntered, onExitComplete;
  final Widget Function(BuildContext, Animation<double>, Widget)?
  progressBuilder;

  @override
  State<FolioPresence> createState() => _FolioPresenceState();
}

class _FolioPresenceState extends State<FolioPresence>
    with SingleTickerProviderStateMixin {
  late final _driver = CriticallyDampedMotionDriver(
    vsync: this,
    initialValue: (widget.visible && !widget.animateEntrance) ? 1.0 : 0.0,
    openSpring: _spring(widget.enterDuration),
    closeSpring: _spring(widget.exitDuration),
    onSettled: _onSettled,
  );
  Widget? _retained;
  bool _started = false, _exitNotified = false;

  static SpringDescription _spring(Duration d) =>
      CriticallyDampedMotionDriver.springForDuration(d);
  bool get _show => widget.visible && widget.child != null;
  bool get _snap =>
      BistreMotion.shouldReduceMotion(
        context,
        reduceMotionOverride: widget.reduceMotionOverride,
      ) ||
      !TickerMode.valuesOf(context).enabled;

  void _onSettled(double target) {
    if (!mounted) return;
    if (target >= 1.0 && _show) return widget.onEntered?.call();
    if (target > 0.0 || _show) return;
    if (_retained != null) setState(() => _retained = null);
    if (!_exitNotified) {
      _exitNotified = true;
      widget.onExitComplete?.call();
    }
  }

  void _animate(double target) => _driver.animateTo(
    target,
    reduced: false,
    spring: _spring(target >= 1.0 ? widget.enterDuration : widget.exitDuration),
  );

  void _sync() {
    if (_show) _retained = widget.child;
    if (_snap || (!_show && _retained == null)) {
      _started = true;
      _driver.snapTo(_show ? 1.0 : 0.0);
      if (_show) {
        _exitNotified = false;
      } else {
        _retained = null;
        if (!_exitNotified && widget.onExitComplete != null) {
          _exitNotified = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_show) widget.onExitComplete?.call();
          });
        }
      }
      return;
    }
    if (!_show) {
      if (_driver.target != 0.0 || _driver.value > 0.0) _animate(0.0);
      return;
    }
    _exitNotified = false;
    if (!_started) {
      _started = true;
      widget.animateEntrance ? _animate(1.0) : _driver.snapTo(1.0);
    } else if (_driver.target != 1.0) {
      _animate(1.0);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant FolioPresence old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  Widget _wrapMotion(BuildContext ctx, Widget out) {
    final dir = Directionality.maybeOf(ctx);
    final anim = _driver.animation;
    if (widget.beginScale != 1.0) {
      out = ScaleTransition(
        scale: Tween<double>(begin: widget.beginScale, end: 1.0).animate(anim),
        alignment: widget.scaleAlignment.resolve(dir),
        child: out,
      );
    }
    if (widget.beginOffset != Offset.zero) {
      out = SlideTransition(
        position: Tween<Offset>(
          begin: widget.beginOffset,
          end: Offset.zero,
        ).animate(anim),
        textDirection: dir,
        child: out,
      );
    }
    if (widget.clipSize) {
      final vert = widget.clipAxis == Axis.vertical;
      out = AnimatedBuilder(
        animation: anim,
        child: out,
        builder: (_, c) => ClipRect(
          child: Align(
            alignment: AlignmentDirectional.topStart,
            heightFactor: vert ? _driver.value : null,
            widthFactor: vert ? null : _driver.value,
            child: c,
          ),
        ),
      );
    }
    if (widget.beginOpacity < 1.0) {
      out = FadeTransition(
        opacity: widget.beginOpacity <= 0.0
            ? anim
            : Tween<double>(begin: widget.beginOpacity, end: 1.0).animate(anim),
        alwaysIncludeSemantics: _show,
        child: out,
      );
    }
    return RepaintBoundary(child: out);
  }

  @override
  Widget build(BuildContext context) {
    final active = _show ? widget.child : (widget.child ?? _retained);
    if (active == null || (!_show && (_snap || _driver.isDismissed))) {
      return const SizedBox.shrink();
    }
    final progress = _snap ? kAlwaysCompleteAnimation : _driver.animation;
    final scoped =
        widget.progressBuilder?.call(context, progress, active) ?? active;
    final body = IgnorePointer(
      ignoring: !_show,
      child: excludeInertSubtree(excluding: !_show, child: scoped),
    );
    // Always preserve the motion wrapper shape so toggling TickerMode or
    // reduceMotion (e.g. desktop window focus changes) never unmounts child
    // subtrees or resets scroll/form/subpage state.
    return _wrapMotion(context, body);
  }
}
