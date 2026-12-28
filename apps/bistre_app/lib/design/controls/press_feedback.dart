import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

export 'bistre_interactive.dart' show PressableArea;

/// Press scale for wide rows (sidebar chats, list rows, tabs): the full 0.96 would shrink a
/// 300 px row by 12 px, which reads as a jump rather than a press.
const double kRowPressScale = 0.985;

/// Spring press and hover feedback for every clickable control (`docs/DESIGN.md` §6).
/// `kissClickable`): pressing scales to 0.96, hovering scales to 1.012 and lifts 0.75 px.
/// Pointer events pass through untouched, so the action still fires on the event; the motion
/// only describes it. Reduced motion (system or in-app setting) makes it instant.
class PressFeedback extends StatefulWidget {
  const PressFeedback({
    super.key,
    required this.child,
    this.enabled = true,
    this.pressScale = 0.96,
    this.hoverScale = 1.012,
  });

  final Widget child;
  final bool enabled;
  final double pressScale, hoverScale;

  @override
  State<PressFeedback> createState() => _PressFeedbackState();
}

final Matrix4 _kIdentityMatrix = Matrix4.identity();

class _PressFeedbackState extends State<PressFeedback>
    with TickerProviderStateMixin {
  AnimationController? _scale, _lift;
  bool _hovered = false, _pressed = false;

  void _tick() {
    if (mounted) setState(() {});
  }

  void _spring(AnimationController c, SpringDescription d, double target) =>
      c.animateWith(
        SpringSimulation(
          d,
          c.value,
          target,
          c.velocity,
          tolerance: BistreMotion.springTolerance,
        ),
      );

  void _reset() {
    _scale?.value = 1;
    _lift?.value = 0;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scale != null && BistreMotion.shouldReduceMotion(context)) _reset();
  }

  @override
  void didUpdateWidget(PressFeedback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled && !widget.enabled) {
      _hovered = _pressed = false;
      if (_scale != null) _sync();
    }
  }

  @override
  void dispose() {
    _scale?.dispose();
    _lift?.dispose();
    super.dispose();
  }

  void _sync() {
    final enabled = widget.enabled;
    final scale = !enabled
        ? 1.0
        : _pressed
        ? widget.pressScale
        : (_hovered ? widget.hoverScale : 1.0);
    final lift = enabled && _hovered && !_pressed ? -0.75 : 0.0;
    if (BistreMotion.shouldReduceMotion(context)) {
      _reset();
      return;
    }
    if (_scale == null && scale == 1.0 && lift == 0.0) return;
    _scale ??= AnimationController.unbounded(vsync: this, value: 1)
      ..addListener(_tick);
    _lift ??= AnimationController.unbounded(vsync: this)..addListener(_tick);
    _spring(_scale!, BistreMotion.pressScaleSpring, scale);
    _spring(_lift!, BistreMotion.hoverLiftSpring, lift);
  }

  void _set(bool hover, bool v) {
    if (hover ? _hovered == v : _pressed == v) return;
    hover ? _hovered = v : _pressed = v;
    _sync();
  }

  @override
  Widget build(BuildContext context) {
    final s = _scale?.value ?? 1.0, y = _lift?.value ?? 0.0;
    return MouseRegion(
      opaque: false,
      onEnter: (_) => _set(true, true),
      onExit: (_) => _set(true, false),
      child: Listener(
        onPointerDown: (_) => _set(false, true),
        onPointerUp: (_) => _set(false, false),
        onPointerCancel: (_) => _set(false, false),
        child: Transform(
          alignment: Alignment.center,
          transform: s == 1.0 && y == 0.0
              ? _kIdentityMatrix
              : (Matrix4.translationValues(0, y, 0)..scaleByDouble(s, s, 1, 1)),
          child: widget.child,
        ),
      ),
    );
  }
}

/// A [DecoratedBox] whose colour and border cross-fade over `BistreMotion.micro` when the
/// decoration changes (DESIGN §6: selection, toggle, chip, and hover colours never snap).
/// Instant under Reduce motion; allocates zero animation controllers while idle.
class EaseDecoration extends StatefulWidget {
  const EaseDecoration({
    super.key,
    required this.decoration,
    required this.child,
    this.position = DecorationPosition.background,
  });

  final Decoration decoration;
  final Widget child;
  final DecorationPosition position;

  @override
  State<EaseDecoration> createState() => _EaseDecorationState();
}

class _EaseDecorationState extends State<EaseDecoration>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  DecorationTween? _tween;

  void _tick() {
    if (mounted) setState(() {});
  }

  Decoration _current(Decoration fallback) =>
      _controller == null || _tween == null
      ? fallback
      : _tween!.transform(BistreMotion.easeOut.transform(_controller!.value));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller != null &&
        (BistreMotion.shouldReduceMotion(context) ||
            !TickerMode.valuesOf(context).enabled)) {
      _controller!.stop();
      _controller!.value = 1.0;
      _tween = null;
    }
  }

  @override
  void didUpdateWidget(EaseDecoration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.decoration == widget.decoration) return;
    if (BistreMotion.shouldReduceMotion(context) ||
        !TickerMode.valuesOf(context).enabled) {
      _controller?.stop();
      _tween = null;
      return;
    }
    _tween = DecorationTween(
      begin: _current(oldWidget.decoration),
      end: widget.decoration,
    );
    (_controller ??= AnimationController(
      vsync: this,
      duration: BistreMotion.micro,
    )..addListener(_tick)).forward(from: 0);
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DecoratedBox(
    position: widget.position,
    decoration: _current(widget.decoration),
    child: widget.child,
  );
}
