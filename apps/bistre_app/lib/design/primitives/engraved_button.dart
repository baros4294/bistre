import 'package:flutter/widgets.dart';

import '../controls/bistre_interactive.dart';
import '../controls/press_feedback.dart';
import '../overlays/hover_hint.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_icons.dart';
import 'engraved_icon.dart';
import 'ink_text.dart';

/// 4. `EngravedButton`: Keyboard-focusable, zero-latency primary/secondary action button.
class EngravedButton extends StatefulWidget {
  const EngravedButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.primary = false,
    this.destructive = false,
    this.dangerHint = false,
    this.tonal = false,
    this.borderless = false,
    this.quiet = false,
    this.leading,
    this.icon,
    this.iconSize,
    this.iconColor,
    this.trailing,
    this.compact = false,
    this.pill = false,
    this.expand = false,
    this.padding,
    this.semanticsLabel,
    this.tooltip,
    this.shortcut,
    this.expanded,
    this.selected,
    this.inMutuallyExclusiveGroup,
    this.focusNode,
  });

  final String label;
  final String? semanticsLabel, tooltip, shortcut;
  final Widget? leading, trailing;
  final VoidCallback? onPressed;
  final bool primary,
      destructive,
      dangerHint,
      tonal,
      borderless,
      quiet,
      compact,
      pill,
      expand;
  final BistreUiIcon? icon;
  final double? iconSize;
  final Color? iconColor;
  final bool? expanded, selected, inMutuallyExclusiveGroup;
  final FocusNode? focusNode;
  final EdgeInsetsGeometry? padding;

  @override
  State<EngravedButton> createState() => _EngravedButtonState();
}

typedef _ButtonPalette = ({Color bg, Color fg, Color outline});

class _EngravedButtonState extends State<EngravedButton> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (!mounted) return;
    if (_pressed != v) setState(() => _pressed = v);
  }

  _ButtonPalette _resolvePalette(
    BistreThemeData theme, {
    required bool enabled,
    required bool hovered,
  }) {
    // Disabled buttons stay legible with distinct tonal fills and zero saveLayer.
    final disabledPrimaryBg = BistreHsv.blendOver(
      theme.accentWax.withValues(alpha: theme.isDark ? 0.18 : 0.14),
      theme.bgElevated,
    );
    final disabledPrimaryOutline = BistreHsv.blendOver(
      theme.accentWax.withValues(alpha: theme.isDark ? 0.36 : 0.28),
      theme.bgElevated,
    );
    final disabledSecondaryBg = BistreHsv.blendOver(
      theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.65),
      theme.bgElevated,
    );
    final dangerHintBg = hovered || _pressed
        ? BistreHsv.blendOver(
            theme.statusErr.withValues(
              alpha: _pressed
                  ? (theme.isDark ? 0.16 : 0.10)
                  : (theme.isDark ? 0.10 : 0.05),
            ),
            theme.bgElevated,
          )
        : theme.bgElevated;
    final dangerHintOutline = theme.reducedEffects || hovered || _pressed
        ? theme.statusErr
        : BistreHsv.blendOver(
            theme.statusErr.withValues(alpha: theme.isDark ? 0.42 : 0.34),
            theme.bgElevated,
          );
    final destructiveTint = BistreHsv.blendOver(
      theme.statusErr.withValues(
        alpha: _pressed
            ? (theme.isDark ? 0.22 : 0.14)
            : hovered
            ? (theme.isDark ? 0.16 : 0.10)
            : (theme.isDark ? 0.10 : 0.05),
      ),
      theme.bgElevated,
    );
    final pressTint = theme.hoverTint.withValues(
      alpha: (theme.hoverTint.a * (_pressed ? 1.45 : 1.0)).clamp(0.0, 1.0),
    );
    final bg = !enabled
        ? (widget.borderless
              ? const Color(0x00000000)
              : widget.primary
              ? disabledPrimaryBg
              : disabledSecondaryBg)
        : widget.borderless
        ? (hovered || _pressed ? pressTint : const Color(0x00000000))
        : widget.primary
        ? (_pressed || hovered
              ? opaqueStateFill(
                  theme.accentWax,
                  onFill: theme.onAccentWax,
                  amount: _pressed ? 0.14 : 0.07,
                  minRatio: theme.reducedEffects ? 7.0 : 4.5,
                )
              : theme.accentWax)
        : widget.destructive
        ? destructiveTint
        : widget.dangerHint
        ? dangerHintBg
        : widget.quiet
        ? (hovered || _pressed ? pressTint : const Color(0x00000000))
        : widget.tonal
        ? (_pressed
              ? BistreHsv.blendOver(pressTint, theme.bgElevated)
              : hovered
              ? theme.bgElevated
              : BistreHsv.blendOver(
                  theme.bgCanvas.withValues(alpha: theme.isDark ? 0.55 : 0.65),
                  theme.bgSurface,
                ))
        : (hovered || _pressed
              ? BistreHsv.blendOver(pressTint, theme.bgElevated)
              : theme.bgElevated);
    final destructiveFg = BistreAccentOption.readableInk(
      theme.statusErr,
      <Color>[destructiveTint],
      theme.inkPrimary,
    );
    final baseFg = !enabled
        ? (widget.primary
              ? (theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary)
              : theme.inkMuted)
        : widget.primary
        ? theme.onAccentWax
        : widget.destructive
        ? destructiveFg
        : widget.dangerHint && (hovered || _pressed)
        ? BistreAccentOption.readableInk(theme.statusErr, <Color>[
            dangerHintBg,
          ], theme.inkPrimary)
        : widget.quiet && !hovered && !_pressed
        ? theme.inkSecondary
        : theme.inkPrimary;
    final fg =
        !enabled ||
            widget.primary ||
            widget.destructive ||
            (!_pressed && !hovered)
        ? baseFg
        : baseFg.withValues(alpha: baseFg.a * (_pressed ? 0.84 : 0.93));
    final outline = widget.borderless && !theme.reducedEffects
        ? const Color(0x00000000)
        : !enabled
        ? (widget.primary
              ? disabledPrimaryOutline
              : (theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline))
        : widget.primary
        ? bg
        : widget.destructive
        ? theme.statusErr
        : widget.dangerHint
        ? dangerHintOutline
        : widget.quiet
        ? (theme.reducedEffects
              ? (hovered || _pressed
                    ? theme.borderControl
                    : theme.borderHairline)
              : const Color(0x00000000))
        : (widget.tonal || widget.pill) && !theme.reducedEffects
        ? (hovered || _pressed ? theme.borderControl : theme.borderHairline)
        : theme.borderControl;
    return (bg: bg, fg: fg, outline: outline);
  }

  Widget _buildContent(
    BuildContext context,
    BistreThemeData theme, {
    required bool enabled,
    required Color fg,
  }) {
    final leadingWidget =
        widget.leading ??
        BistreIcon.optional(
          widget.icon,
          size: widget.iconSize ?? (widget.compact ? 13 : 14),
          color:
              widget.iconColor ??
              (widget.primary
                  ? fg
                  : widget.destructive
                  ? theme.statusErr
                  : theme.inkSecondary),
        );
    Widget tint(Widget w) =>
        enabled ? w : BistreIconTintScope(color: fg, child: w);
    final padding =
        widget.padding ??
        (widget.pill
            ? BistreSpacing.xy(10, 4.0 * textScaleOf(context).clamp(1.0, 2.0))
            : BistreSpacing.xy(
                widget.compact ? 12 : 14,
                widget.compact
                    ? 6.0 * textScaleOf(context).clamp(1.0, 2.0)
                    : 8.0,
              ));
    final row = bistreRow([
      if (leadingWidget != null) ...[
        tint(leadingWidget),
        if (widget.label.isNotEmpty) const SizedBox(width: 7),
      ],
      if (widget.label.isNotEmpty)
        widget.expand
            ? (widget.pill
                      ? InkText.caption(
                          widget.label,
                          color: fg,
                          fontWeight: FontWeight.w600,
                          singleLine: true,
                          softWrap: false,
                        )
                      : InkText.label(
                          widget.label,
                          color: fg,
                          singleLine: true,
                          softWrap: false,
                        ))
                  .exp
            : (widget.pill
                      ? InkText.caption(
                          widget.label,
                          color: fg,
                          fontWeight: FontWeight.w600,
                          singleLine: true,
                          softWrap: false,
                        )
                      : InkText.label(
                          widget.label,
                          color: fg,
                          singleLine: true,
                          softWrap: false,
                        ))
                  .flexible,
      if (widget.trailing != null) ...[
        const SizedBox(width: 6),
        tint(widget.trailing!),
      ],
    ], max: widget.expand);
    return padding.pad(
      widget.expand ? row : Center(widthFactor: 1, heightFactor: 1, child: row),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        enabled = widget.onPressed != null,
        minH = widget.pill ? 26.0 : (widget.compact ? 34.0 : 38.0);

    final hintMessage =
        widget.tooltip ??
        (widget.semanticsLabel != null && widget.semanticsLabel != widget.label
            ? widget.semanticsLabel!
            : '');

    // Compact controls still take taps across the minimum target (DESIGN.md §7).
    return AdaptiveTapTarget(
      compact: widget.compact || widget.pill,
      child: HoverHint(
        message: hintMessage,
        shortcut: widget.shortcut,
        child: BistreInteractive(
          enabled: enabled,
          focusNode: widget.focusNode,
          showDefaultFocusRing: false,
          onTap: widget.onPressed,
          semanticsLabel: widget.semanticsLabel ?? widget.label,
          expanded: widget.expanded,
          selected: widget.selected,
          inMutuallyExclusiveGroup: widget.inMutuallyExclusiveGroup,
          pressScale: 0.96,
          hoverScale: 1.012,
          builder: (context, hovered, focused) {
            final palette = _resolvePalette(
              theme,
              enabled: enabled,
              hovered: hovered,
            );
            final baseShadows = enabled && widget.primary
                ? theme.cardShadow
                : const <BoxShadow>[];
            return Listener(
              onPointerDown: enabled ? (_) => _setPressed(true) : null,
              onPointerUp: (_) => _setPressed(false),
              onPointerCancel: (_) => _setPressed(false),
              child: EaseDecoration(
                decoration: bistreBox(
                  color: palette.bg,
                  radius: widget.pill
                      ? BistreRadius.full
                      : BistreRadius.control,
                  borderColor: palette.outline,
                  boxShadow: enabled && focused
                      ? dualFocusRingShadows(theme, baseShadows: baseShadows)
                      : (baseShadows.isEmpty ? null : baseShadows),
                ),
                child: _buildContent(
                  context,
                  theme,
                  enabled: enabled,
                  fg: palette.fg,
                ),
              ).constrain(minHeight: minH, minWidth: 40),
            );
          },
        ),
      ),
    );
  }
}
