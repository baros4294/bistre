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
/// out, `0 ms` snap under reduced motion) delegated to [FolioPresence].
class ShellSurfaceTransition extends StatelessWidget {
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
  Widget build(BuildContext context) => FolioPresence(
    visible: visible,
    animateEntrance: animateEntrance,
    beginOffset: beginOffset,
    reduceMotionOverride: reduceMotionOverride,
    onExitComplete: onExitComplete,
    child: child,
  );
}
