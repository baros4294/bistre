import 'package:flutter/widgets.dart';

import '../theme/bistre_theme.dart';

export 'bistre_interactive.dart' show PressableArea;

/// Press scale for wide rows (sidebar chats, list rows, tabs): the full 0.96 would shrink a
/// 300 px row by 12 px, which reads as a jump rather than a press.
const double kRowPressScale = 0.985;

final Map<(int, int, bool, bool), Color> _surfaceStateCache =
    <(int, int, bool, bool), Color>{};

/// Composites interactive state layers using `text.primary` opacity overlays
/// (`+6-8%` hover, `+10-12%` pressed; stepped in High Contrast) per `docs/UI_DESIGN.md` §1.
Color oklchSurfaceState(
  Color base,
  BistreThemeData theme, {
  bool hovered = false,
  bool pressed = false,
}) {
  if (!hovered && !pressed) return base;
  final baseArgb = base.toARGB32();
  final inkArgb = theme.inkPrimary.toARGB32();
  final key = (baseArgb, inkArgb, theme.reducedEffects, pressed);
  if (_surfaceStateCache[key] case final cached?) return cached;
  if (_surfaceStateCache.length >= 48) _surfaceStateCache.clear();
  final alpha = theme.reducedEffects
      ? (pressed ? 0.18 : 0.12)
      : (pressed ? (theme.isDark ? 0.12 : 0.11) : (theme.isDark ? 0.08 : 0.07));
  final tint = theme.inkPrimary.withValues(alpha: alpha);
  return _surfaceStateCache[key] = BistreHsv.blendOver(tint, base);
}

/// Hover/press state-layer tint (`+7-8%` hover, `+11-12%` pressed; opaque in High Contrast).
Color hoverPressTint(BistreThemeData theme, {required bool pressed}) =>
    theme.reducedEffects
    ? (pressed
          ? BistreHsv.blendOver(
              theme.inkPrimary.withValues(alpha: 0.18),
              theme.bgSurface,
            )
          : theme.hoverTint)
    : theme.inkPrimary.withValues(
        alpha: pressed
            ? (theme.isDark ? 0.12 : 0.11)
            : (theme.isDark ? 0.08 : 0.07),
      );

/// Responsive press and hover feedback (`docs/UI_DESIGN.md` §6):
/// pressing snaps immediately (`0 ms`, zero bounce/overshoot), while hovering eases
/// deterministically over `BistreMotion.hover` (`80 ms`). Reduced motion disables transforms.
class PressFeedback extends StatefulWidget {
  const PressFeedback({
    super.key,
    required this.child,
    this.enabled = true,
    this.pressScale = 0.98,
    this.hoverScale = 1.0,
    this.hovered,
    this.pressed,
  });

  final Widget child;
  final bool enabled;
  final double pressScale, hoverScale;
  final bool? hovered, pressed;

  @override
  State<PressFeedback> createState() => _PressFeedbackState();
}

final Matrix4 _kIdentityMatrix = Matrix4.identity();

class _PressFeedbackState extends State<PressFeedback>
    with SingleTickerProviderStateMixin {
  AnimationController? _hoverCtrl;
  bool _hovered = false, _pressed = false;

  bool get _external => widget.hovered != null || widget.pressed != null;
  bool get _effectiveHovered => widget.hovered ?? _hovered;
  bool get _effectivePressed => widget.pressed ?? _pressed;

  AnimationController _ensureHoverCtrl() => _hoverCtrl ??= AnimationController(
    vsync: this,
    duration: BistreMotion.hover,
  );

  void _resetHover() {
    _hoverCtrl
      ?..stop()
      ..value = 0.0;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_hoverCtrl != null && BistreMotion.shouldReduceMotion(context)) {
      _resetHover();
    }
  }

  @override
  void didUpdateWidget(PressFeedback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled && !widget.enabled) {
      _hovered = _pressed = false;
      if (_hoverCtrl != null) _sync(isPressChange: true);
      return;
    }
    if (_external) {
      final pressChanged = oldWidget.pressed != widget.pressed;
      final hoverChanged = oldWidget.hovered != widget.hovered;
      if (pressChanged) {
        _sync(isPressChange: true);
      } else if (hoverChanged) {
        _sync(isPressChange: false);
      }
    }
  }

  @override
  void dispose() {
    _hoverCtrl?.dispose();
    super.dispose();
  }

  void _sync({required bool isPressChange}) {
    if (!widget.enabled || BistreMotion.shouldReduceMotion(context)) {
      _resetHover();
      return;
    }
    final hovered = _effectiveHovered;
    final pressed = _effectivePressed;
    if (isPressChange) {
      if (pressed) {
        _resetHover();
      } else if (hovered) {
        _ensureHoverCtrl()
          ..stop()
          ..value = 1.0;
      } else {
        _resetHover();
      }
      return;
    }
    if (pressed || (_hoverCtrl == null && !hovered)) return;
    final ctrl = _ensureHoverCtrl()..duration = BistreMotion.hover;
    if (hovered) {
      ctrl.forward().ignore();
    } else {
      ctrl.reverse().ignore();
    }
  }

  void _set(bool hover, bool v) {
    if (hover ? _hovered == v : _pressed == v) return;
    hover ? _hovered = v : _pressed = v;
    final hadCtrl = _hoverCtrl != null;
    _sync(isPressChange: !hover);
    if (mounted && (!hover || hadCtrl != (_hoverCtrl != null))) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final reduced = BistreMotion.shouldReduceMotion(context);
    final ctrl = _hoverCtrl;
    final transformed = AnimatedBuilder(
      animation: ctrl ?? kAlwaysDismissedAnimation,
      child: widget.child,
      builder: (_, child) {
        final double s;
        if (reduced || !widget.enabled) {
          s = 1.0;
        } else if (_effectivePressed) {
          s = widget.pressScale;
        } else {
          final t = BistreMotion.easeOut.transform(ctrl?.value ?? 0.0);
          s = 1.0 + (widget.hoverScale - 1.0) * t;
        }
        return Transform(
          alignment: Alignment.center,
          transform: s == 1.0
              ? _kIdentityMatrix
              : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
          child: child,
        );
      },
    );
    if (_external) return transformed;
    return MouseRegion(
      opaque: false,
      onEnter: (_) => _set(true, true),
      onExit: (_) => _set(true, false),
      child: Listener(
        onPointerDown: (_) => _set(false, true),
        onPointerUp: (_) => _set(false, false),
        onPointerCancel: (_) => _set(false, false),
        child: transformed,
      ),
    );
  }
}

/// A [DecoratedBox] whose colour and border cross-fade over `BistreMotion.micro` when the
/// decoration changes (DESIGN §6: selection, toggle, chip, and hover colours never snap).
/// Instant under Reduce motion or when [snap] is active; allocates zero animation controllers while idle.
class EaseDecoration extends StatefulWidget {
  const EaseDecoration({
    super.key,
    required this.decoration,
    required this.child,
    this.position = DecorationPosition.background,
    this.snap = false,
  });

  final Decoration decoration;
  final Widget child;
  final DecorationPosition position;
  final bool snap;

  @override
  State<EaseDecoration> createState() => _EaseDecorationState();
}

class _EaseDecorationState extends State<EaseDecoration>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  DecorationTween? _tween;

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
    if (widget.snap ||
        oldWidget.snap ||
        BistreMotion.shouldReduceMotion(context) ||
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
    )).forward(from: 0);
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller ?? kAlwaysCompleteAnimation,
    child: widget.child,
    builder: (_, child) => DecoratedBox(
      position: widget.position,
      decoration: _current(widget.decoration),
      child: child,
    ),
  );
}
