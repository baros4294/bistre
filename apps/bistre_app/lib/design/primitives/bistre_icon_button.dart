import 'dart:async';

import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart';
import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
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
    return AdaptiveTapTarget(compact: widget.dimension <= 34, child: body);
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
  Animation<double>? _scale, _fade;

  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if ((_ctrl?.isAnimating ?? false) && _reduced) {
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
      _ctrl
        ?..stop()
        ..value = 1.0;
      return;
    }
    final ctrl = _ctrl ??=
        AnimationController(vsync: this, duration: BistreMotion.micro)
          ..addStatusListener((s) {
            if (mounted && s == AnimationStatus.completed) setState(() {});
          });
    _curve ??= CurvedAnimation(parent: ctrl, curve: BistreMotion.easeOut);
    _scale ??= Tween<double>(begin: 0.78, end: 1.0).animate(_curve!);
    _fade ??= Tween<double>(begin: 0.45, end: 1.0).animate(_curve!);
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
    final glyph = BistreIcon(
      widget.icon,
      size: widget.size,
      color: widget.color,
      semanticsLabel: widget.semanticsLabel,
    );
    if (_reduced || !(_ctrl?.isAnimating ?? false) || _scale == null) {
      return glyph;
    }
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _fade!,
        child: ScaleTransition(scale: _scale!, child: glyph),
      ),
    );
  }
}
