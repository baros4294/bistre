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
  bool _pressed = false;
  late bool _chromePromoted = !widget.deferChrome;
  FocusNode? _internalFocusNode;

  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_internalFocusNode ??= FocusNode());

  void _setPressed(bool v) =>
      _pressed != v ? setState(() => _pressed = v) : null;

  void _promoteChrome({bool pointer = false}) {
    if (pointer) BistreFocusModality.markPointer();
    if (!_chromePromoted) setState(() => _chromePromoted = true);
  }

  @override
  void didUpdateWidget(covariant BistreIconButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.deferChrome) _chromePromoted = true;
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

    // Taps up to the minimum target land on this button without changing layout (DESIGN §7).
    // Keeping `SizedBox.square` outside the hover/press wrappers makes the fixed button a
    // relayout boundary so sibling layout changes never re-lay out its subtree.
    final Widget body;
    if (!_chromePromoted && !isActive) {
      final baseFg = widget.color ?? theme.inkSecondary;
      final fg = enabled ? baseFg : baseFg.withValues(alpha: baseFg.a * 0.40);
      body = MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => _promoteChrome(),
        child: Focus(
          focusNode: _effectiveFocusNode,
          canRequestFocus: enabled,
          onFocusChange: (f) => f ? _promoteChrome() : null,
          child: Semantics(
            button: true,
            enabled: enabled,
            toggled: toggled,
            expanded: widget.expanded,
            selected: widget.selected,
            excludeSemantics: true,
            label: widget.semanticsLabel,
            onTap: enabled ? widget.onPressed : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: enabled ? (_) => _promoteChrome(pointer: true) : null,
              onTap: enabled ? widget.onPressed : null,
              child: _buildGlyph(fg),
            ),
          ),
        ),
      );
    } else {
      body = HoverHint(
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
          builder: (context, hovered, focused) {
            final baseFg =
                widget.color ??
                (isActive
                    ? theme.accentBrass
                    : hovered || _pressed
                    ? theme.inkPrimary
                    : theme.inkSecondary);
            final fgAlpha = !enabled ? 0.40 : 1.0;
            final fg = fgAlpha == 1.0
                ? baseFg
                : baseFg.withValues(alpha: baseFg.a * fgAlpha);
            final pressBgMul = !enabled ? 0.40 : (_pressed ? 1.75 : 1.0);
            Color scaleBg(Color c) =>
                c.withValues(alpha: (c.a * pressBgMul).clamp(0.0, 1.0));
            final bg = isActive && widget.activeBackgroundColor != null
                ? scaleBg(widget.activeBackgroundColor!)
                : (isActive || hovered || _pressed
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
                : _pressed
                ? theme.borderControl
                : hovered
                ? (theme.reducedEffects
                      ? theme.borderControl
                      : theme.borderHairline)
                : null;
            return Listener(
              onPointerDown: enabled ? (_) => _setPressed(true) : null,
              onPointerUp: (_) => _setPressed(false),
              onPointerCancel: (_) => _setPressed(false),
              child: EaseDecoration(
                decoration: bistreBox(
                  color: bg,
                  borderColor: borderColor,
                  radius: widget.borderRadius,
                  boxShadow: focused ? calibratedFocusRingShadows(theme) : null,
                ),
                child: _buildGlyph(fg),
              ),
            );
          },
        ),
      );
    }
    return AdaptiveTapTarget(
      child: SizedBox.square(
        dimension: widget.dimension * iconScaleOf(context),
        child: body,
      ),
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
