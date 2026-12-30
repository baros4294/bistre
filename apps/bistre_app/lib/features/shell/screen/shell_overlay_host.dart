import 'package:flutter/widgets.dart';

import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/theme/bistre_theme.dart';

/// Retains a shell overlay payload [T] through its critically damped exit
/// transition (`100 ms`), snapping in `0 ms` under reduced motion.
class ShellOverlayHost<T extends Object> extends StatefulWidget {
  const ShellOverlayHost({
    super.key,
    required this.listenable,
    required this.resolvePayload,
    required this.reduceMotionOverride,
    required this.builder,
  });

  final Listenable listenable;
  final T? Function() resolvePayload;
  final bool Function() reduceMotionOverride;
  final Widget Function(T payload, bool visible, VoidCallback onExitComplete)
  builder;

  @override
  State<ShellOverlayHost<T>> createState() => _ShellOverlayHostState<T>();
}

class _ShellOverlayHostState<T extends Object>
    extends State<ShellOverlayHost<T>> {
  T? _retained;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    _retained = widget.resolvePayload();
    _visible = _retained != null;
    widget.listenable.addListener(_sync);
  }

  @override
  void didUpdateWidget(covariant ShellOverlayHost<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenable != widget.listenable) {
      oldWidget.listenable.removeListener(_sync);
      widget.listenable.addListener(_sync);
    }
    _sync();
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    final next = widget.resolvePayload();
    if (next != null) {
      if (_retained != next || !_visible) {
        setState(() {
          _retained = next;
          _visible = true;
        });
      }
      return;
    }
    if (_retained == null) return;
    final reduced =
        mounted &&
        BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: widget.reduceMotionOverride(),
        );
    if (!_visible && !reduced) return;
    setState(() {
      _visible = false;
      if (reduced) _retained = null;
    });
  }

  void _onExitComplete() {
    if (mounted && !_visible && _retained != null) {
      setState(() => _retained = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final payload = _retained;
    if (payload == null) return const SizedBox.shrink();
    return widget.builder(payload, _visible, _onExitComplete);
  }
}

/// Boolean-specialized [ShellOverlayHost] for open/closed chrome overlays.
class PaletteOverlayHost extends StatelessWidget {
  const PaletteOverlayHost({
    super.key,
    required this.listenable,
    required this.isOpen,
    required this.reduceMotionOverride,
    required this.builder,
  });

  final Listenable listenable;
  final bool Function() isOpen;
  final bool Function() reduceMotionOverride;
  final Widget Function(bool visible, VoidCallback onExitComplete) builder;

  @override
  Widget build(BuildContext context) => ShellOverlayHost<bool>(
    listenable: listenable,
    resolvePayload: () => isOpen() ? true : null,
    reduceMotionOverride: reduceMotionOverride,
    builder: (_, visible, onExitComplete) => builder(visible, onExitComplete),
  );
}

/// Critically damped GPU-composited open/close transition (`140 ms` in / `100 ms`
/// out, `0 ms` snap under reduced motion) for full-surface overlays (Settings)
/// and modals that animate their own entrance (`animateEntrance: false`).
class ShellSurfaceTransition extends StatefulWidget {
  const ShellSurfaceTransition({
    super.key,
    required this.visible,
    required this.onExitComplete,
    required this.reduceMotionOverride,
    required this.child,
    this.animateEntrance = true,
    this.beginOffset = const Offset(0, 0.015),
  });

  final bool visible, reduceMotionOverride, animateEntrance;
  final VoidCallback onExitComplete;
  final Offset beginOffset;
  final Widget child;

  @override
  State<ShellSurfaceTransition> createState() => _ShellSurfaceTransitionState();
}

class _ShellSurfaceTransitionState extends State<ShellSurfaceTransition>
    with SingleTickerProviderStateMixin {
  late final CriticallyDampedMotionDriver _driver =
      CriticallyDampedMotionDriver(
        vsync: this,
        initialValue: widget.animateEntrance ? 0.0 : 1.0,
        onSettled: (t) {
          if (t <= 0.0 && !_exitNotified && mounted && !widget.visible) {
            _exitNotified = true;
            widget.onExitComplete();
          }
        },
      );
  late final Animation<Offset> _slide = Tween<Offset>(
    begin: widget.beginOffset,
    end: Offset.zero,
  ).animate(_driver.animation);
  bool _exitNotified = false;
  bool _started = false;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  void _sync() {
    if (_reduced) {
      _driver.snapTo(widget.visible ? 1.0 : 0.0);
      _started = true;
      if (widget.visible) {
        _exitNotified = false;
      } else if (!_exitNotified) {
        _exitNotified = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !widget.visible) widget.onExitComplete();
        });
      }
      return;
    }
    if (!widget.visible) {
      if (_driver.target != 0.0 || _driver.value > 0.0) {
        _driver.animateTo(0.0, reduced: false);
      }
      return;
    }
    _exitNotified = false;
    if (!_started) {
      _started = true;
      if (widget.animateEntrance) {
        _driver.animateTo(1.0, reduced: false);
      } else {
        _driver.snapTo(1.0);
      }
    } else if (_driver.target != 1.0) {
      _driver.animateTo(1.0, reduced: false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant ShellSurfaceTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _driver.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final exiting = !widget.visible;
    final body = exiting
        ? IgnorePointer(
            child: ExcludeFocus(child: ExcludeSemantics(child: widget.child)),
          )
        : widget.child;
    if (_reduced ||
        (widget.visible && !_driver.isAnimating && _driver.value >= 1.0)) {
      return body;
    }
    final layer = widget.beginOffset != Offset.zero
        ? SlideTransition(
            position: _slide,
            textDirection: Directionality.maybeOf(context),
            child: body,
          )
        : body;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _driver.animation,
        alwaysIncludeSemantics: !exiting,
        child: layer,
      ),
    );
  }
}
