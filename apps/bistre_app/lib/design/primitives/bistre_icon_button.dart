import 'dart:async';

import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart';
import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../motion/bistre_motion_widgets.dart' show CriticallyDampedSpringCurve;
import '../overlays/hover_hint.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';

/// Keyboard-accessible tactile icon button with brass focus ring and subtle hover surface.
class BistreIconButton extends StatefulWidget {
  const BistreIconButton({
    super.key,
    this.icon,
    this.iconBuilder,
    required this.semanticsLabel,
    required this.onPressed,
    this.tooltip,
    this.shortcut,
    this.size = 17,
    this.dimension = 34,
    this.minTapSize,
    this.color,
    this.active,
    this.toggled,
    this.expanded,
    this.selected,
    this.focusNode,
    this.deferChrome = false,
    this.morphIcon = false,
    this.activeBackgroundColor,
    this.activeBorderColor,
    this.borderRadius = BistreRadius.control,
  }) : assert(icon != null || iconBuilder != null);

  final BistreUiIcon? icon;
  final Widget Function(Color color)? iconBuilder;
  final String semanticsLabel;
  final String? tooltip, shortcut;
  final VoidCallback? onPressed;
  final double size, dimension;
  final double? minTapSize;
  final Color? color, activeBackgroundColor, activeBorderColor;
  final BorderRadius borderRadius;
  final bool? active, toggled, expanded, selected;
  final FocusNode? focusNode;
  final bool deferChrome, morphIcon;

  @override
  State<BistreIconButton> createState() => _BistreIconButtonState();
}

class _BistreIconButtonState extends State<BistreIconButton> {
  FocusNode? _internalFocusNode;

  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_internalFocusNode ??= FocusNode());

  @override
  void didUpdateWidget(covariant BistreIconButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.focusNode != null && _internalFocusNode != null) {
      _internalFocusNode = (_internalFocusNode!..dispose(), null).$2;
    }
  }

  @override
  void dispose() {
    _internalFocusNode?.dispose();
    super.dispose();
  }

  Widget _buildGlyph(Color fg) =>
      (widget.iconBuilder?.call(fg) ??
              (widget.morphIcon
                  ? BistreMorphIcon(widget.icon!, size: widget.size, color: fg)
                  : BistreIcon(widget.icon!, size: widget.size, color: fg)))
          .centered;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = widget.onPressed != null;
    final isActive = widget.active == true;
    final toggled =
        widget.toggled ??
        (widget.expanded == null && widget.selected == null
            ? widget.active
            : null);

    final visualDimension = widget.dimension * iconScaleOf(context);
    final body = HoverHint(
      message: widget.tooltip ?? widget.semanticsLabel,
      shortcut: widget.shortcut,
      child: BistreInteractive(
        enabled: enabled,
        focusNode: _effectiveFocusNode,
        showDefaultFocusRing: false,
        onTap: widget.onPressed,
        semanticsLabel: widget.semanticsLabel,
        toggled: toggled,
        expanded: widget.expanded,
        selected: widget.selected,
        pressScale: 0.96,
        hoverScale: 1.012,
        stateBuilder: (context, hovered, focused, pressed) {
          final fg = !enabled
              ? theme.disabledInk
              : (widget.color ??
                    (isActive
                        ? theme.accentBrass
                        : hovered || pressed
                        ? theme.inkPrimary
                        : theme.inkSecondary));
          final pressBgMul = !enabled ? 0.40 : (pressed ? 1.5 : 1.0);
          Color scaleBg(Color c) =>
              c.withValues(alpha: (c.a * pressBgMul).clamp(0.0, 1.0));
          final bg = isActive && widget.activeBackgroundColor != null
              ? scaleBg(widget.activeBackgroundColor!)
              : (isActive || hovered || pressed
                    ? scaleBg(theme.hoverTint)
                    : null);
          final borderColor = focused
              ? calibratedFocusRingColor(theme)
              : !enabled
              ? null
              : isActive
              ? (widget.activeBorderColor ??
                    (theme.reducedEffects
                        ? theme.accentBrass
                        : theme.accentBrass.withValues(
                            alpha: theme.isDark ? 0.42 : 0.34,
                          )))
              : pressed
              ? theme.borderControl
              : hovered
              ? (theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline)
              : null;
          return Center(
            widthFactor: 1.0,
            heightFactor: 1.0,
            child: SizedBox.square(
              dimension: visualDimension,
              child: EaseDecoration(
                snap: pressed,
                decoration: bistreBox(
                  color: bg,
                  borderColor: borderColor,
                  radius: widget.borderRadius,
                  boxShadow: focused ? calibratedFocusRingShadows(theme) : null,
                ),
                child: _buildGlyph(fg),
              ),
            ),
          );
        },
      ),
    );
    return AdaptiveTapTarget(
      compact: widget.dimension <= 34,
      minSize: widget.minTapSize,
      child: body,
    );
  }
}

/// Standard close/dismiss icon button using [BistreUiIcon.close].
BistreIconButton bistreCloseButton(
  String semanticsLabel,
  VoidCallback? onPressed, {
  Key? key,
  double size = 13,
  double dimension = 28,
}) => BistreIconButton(
  key: key,
  icon: BistreUiIcon.close,
  size: size,
  dimension: dimension,
  semanticsLabel: semanticsLabel,
  onPressed: onPressed,
);

/// GPU-composited VSYNC icon morph for stateful glyph transitions.
class BistreMorphIcon extends StatefulWidget {
  const BistreMorphIcon(
    this.icon, {
    super.key,
    this.size = 16,
    this.color,
    this.semanticsLabel = '',
    this.reduceMotionOverride = false,
  });

  final BistreUiIcon icon;
  final double size;
  final Color? color;
  final String semanticsLabel;
  final bool reduceMotionOverride;

  @override
  State<BistreMorphIcon> createState() => _BistreMorphIconState();
}

class _BistreMorphIconState extends State<BistreMorphIcon>
    with SingleTickerProviderStateMixin {
  AnimationController? _ctrl;
  CurvedAnimation? _curve;
  BistreUiIcon? _outgoingIcon;
  Color? _outgoingColor;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if ((_ctrl?.isAnimating ?? false) && _reduced) {
      _outgoingIcon = null;
      _ctrl!
        ..stop()
        ..value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant BistreMorphIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.icon == widget.icon) return;
    if (_reduced) {
      _outgoingIcon = null;
      _ctrl
        ?..stop()
        ..value = 1.0;
      return;
    }
    _outgoingIcon = oldWidget.icon;
    _outgoingColor = oldWidget.color;
    final ctrl = _ctrl ??=
        AnimationController(vsync: this, duration: BistreMotion.arriving)
          ..addStatusListener((s) {
            if (mounted && s == AnimationStatus.completed) {
              setState(() => _outgoingIcon = null);
            }
          });
    _curve ??= CurvedAnimation(
      parent: ctrl,
      curve: CriticallyDampedSpringCurve.open,
    );
    unawaited(ctrl.forward(from: 0.0));
  }

  @override
  void dispose() {
    _curve?.dispose();
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final baseColor = widget.color ?? theme.inkSecondary;
    final incoming = BistreIcon(
      widget.icon,
      size: widget.size,
      color: widget.color,
      semanticsLabel: widget.semanticsLabel,
    );
    final curve = _curve;
    if (_reduced || !(_ctrl?.isAnimating ?? false) || curve == null) {
      return incoming;
    }
    final out = _outgoingIcon;
    final outBase = _outgoingColor ?? baseColor;
    Widget layer(
      BistreUiIcon icon,
      Color c,
      double t,
      double angle, [
      String label = '',
    ]) => Transform.rotate(
      angle: angle,
      child: Transform.scale(
        scale: 0.65 + 0.35 * t,
        child: BistreIcon(
          icon,
          size: widget.size,
          color: c.withValues(alpha: c.a * t),
          semanticsLabel: label,
        ),
      ),
    );
    return AnimatedBuilder(
      animation: curve,
      builder: (_, _) {
        final t = curve.value.clamp(0.0, 1.0);
        final inLayer = layer(
          widget.icon,
          baseColor,
          t,
          (1.0 - t) * 0.62,
          widget.semanticsLabel,
        );
        if (out == null) return inLayer;
        return Stack(
          alignment: Alignment.center,
          children: [
            layer(out, outBase, (1.0 - t).clamp(0.0, 1.0), -t * 0.62),
            inLayer,
          ],
        );
      },
    );
  }
}
