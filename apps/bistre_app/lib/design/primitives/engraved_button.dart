import 'package:flutter/widgets.dart';

import '../controls/bistre_focus_ring.dart';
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
  Color _destructiveTint(
    BistreThemeData theme, {
    required bool hovered,
    required bool pressed,
  }) => BistreHsv.blendOver(
    theme.statusErr.withValues(
      alpha: pressed
          ? (theme.isDark ? 0.22 : 0.14)
          : hovered
          ? (theme.isDark ? 0.16 : 0.10)
          : (theme.isDark ? 0.10 : 0.05),
    ),
    theme.bgElevated,
  );

  Color _dangerHintBg(
    BistreThemeData theme, {
    required bool hovered,
    required bool pressed,
  }) => hovered || pressed
      ? BistreHsv.blendOver(
          theme.statusErr.withValues(
            alpha: pressed
                ? (theme.isDark ? 0.16 : 0.10)
                : (theme.isDark ? 0.10 : 0.05),
          ),
          theme.bgElevated,
        )
      : theme.bgElevated;

  _ButtonPalette _resolvePalette(
    BistreThemeData theme, {
    required bool enabled,
    required bool hovered,
    required bool pressed,
  }) {
    // Disabled buttons stay legible with distinct tonal fills and zero saveLayer.
    Color? cachedDestructiveTint;
    Color destructiveTint() => cachedDestructiveTint ??= _destructiveTint(
      theme,
      hovered: hovered,
      pressed: pressed,
    );
    Color? cachedDangerHintBg;
    Color dangerHintBg() => cachedDangerHintBg ??= _dangerHintBg(
      theme,
      hovered: hovered,
      pressed: pressed,
    );

    final Color bg;
    if (!enabled) {
      if (widget.borderless) {
        bg = const Color(0x00000000);
      } else if (widget.primary) {
        bg = BistreHsv.blendOver(
          theme.accentWax.withValues(alpha: theme.isDark ? 0.18 : 0.14),
          theme.bgElevated,
        );
      } else {
        bg = BistreHsv.blendOver(
          theme.bgCanvas.withValues(alpha: theme.isDark ? 0.72 : 0.78),
          theme.bgSurface,
        );
      }
    } else if (widget.borderless || widget.quiet) {
      bg = hovered || pressed
          ? hoverPressTint(theme, pressed: pressed)
          : const Color(0x00000000);
    } else if (widget.primary) {
      bg = pressed || hovered
          ? opaqueStateFill(
              theme.accentWax,
              onFill: theme.onAccentWax,
              amount: pressed ? 0.17 : 0.09,
              minRatio: theme.reducedEffects ? 7.0 : 4.5,
            )
          : theme.accentWax;
    } else if (widget.destructive) {
      bg = destructiveTint();
    } else if (widget.dangerHint) {
      bg = dangerHintBg();
    } else if (widget.tonal) {
      final tonalBase = BistreHsv.blendOver(
        theme.bgCanvas.withValues(alpha: theme.isDark ? 0.55 : 0.65),
        theme.bgSurface,
      );
      bg = oklchSurfaceState(
        tonalBase,
        theme,
        hovered: hovered,
        pressed: pressed,
      );
    } else {
      bg = oklchSurfaceState(
        theme.bgElevated,
        theme,
        hovered: hovered,
        pressed: pressed,
      );
    }

    final fg = !enabled
        ? (widget.primary
              ? (theme.reducedEffects ? theme.inkPrimary : theme.inkSecondary)
              : theme.inkMuted)
        : widget.primary
        ? theme.onAccentWax
        : widget.destructive
        ? BistreAccentOption.readableInk(theme.statusErr, <Color>[
            destructiveTint(),
          ], theme.inkPrimary)
        : widget.dangerHint && (hovered || pressed)
        ? BistreAccentOption.readableInk(theme.statusErr, <Color>[
            dangerHintBg(),
          ], theme.inkPrimary)
        : widget.quiet && !hovered && !pressed
        ? theme.inkSecondary
        : theme.inkPrimary;

    final outline = widget.borderless && !theme.reducedEffects
        ? const Color(0x00000000)
        : !enabled
        ? (widget.primary
              ? BistreHsv.blendOver(
                  theme.accentWax.withValues(alpha: theme.isDark ? 0.36 : 0.28),
                  theme.bgElevated,
                )
              : (theme.reducedEffects
                    ? theme.borderControl
                    : theme.borderHairline))
        : widget.primary
        ? bg
        : widget.destructive
        ? theme.statusErr
        : widget.dangerHint
        ? (theme.reducedEffects || hovered || pressed
              ? theme.statusErr
              : BistreHsv.blendOver(
                  theme.statusErr.withValues(alpha: theme.isDark ? 0.42 : 0.34),
                  theme.bgElevated,
                ))
        : widget.quiet
        ? (theme.reducedEffects
              ? (hovered || pressed
                    ? theme.borderControl
                    : theme.borderHairline)
              : const Color(0x00000000))
        : !theme.reducedEffects
        ? (hovered || pressed ? theme.borderControl : theme.borderHairline)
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
              (widget.primary || widget.destructive ? fg : theme.inkSecondary),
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
    final labelText = widget.pill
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
          );
    final centerExpanded =
        widget.expand && widget.primary && widget.trailing == null;
    final row = bistreRow([
      if (leadingWidget != null) ...[
        tint(leadingWidget),
        if (widget.label.isNotEmpty) const SizedBox(width: 7),
      ],
      if (widget.label.isNotEmpty)
        (widget.expand && !centerExpanded) ? labelText.exp : labelText.flexible,
      if (widget.trailing != null) ...[
        const SizedBox(width: 6),
        tint(widget.trailing!),
      ],
    ], max: widget.expand && !centerExpanded);
    return padding.pad(
      (widget.expand && !centerExpanded)
          ? row
          : Center(
              widthFactor: widget.expand ? null : 1,
              heightFactor: 1,
              child: row,
            ),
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
          pressScale: 0.978,
          hoverScale: widget.primary ? 1.008 : 1.005,
          stateBuilder: (context, hovered, focused, pressed) {
            final palette = _resolvePalette(
              theme,
              enabled: enabled,
              hovered: hovered,
              pressed: pressed,
            );
            final isSculptedPrimary =
                widget.primary && enabled && !theme.reducedEffects;
            final isSculptedSecondary =
                !widget.primary &&
                !widget.borderless &&
                !widget.quiet &&
                enabled &&
                !theme.reducedEffects;
            final plinthTint = widget.destructive || widget.dangerHint
                ? theme.statusErr
                : null;
            final primaryRim = isSculptedPrimary
                ? Color.lerp(
                    palette.bg,
                    theme.isDark
                        ? const Color(0xFFFFF4E0)
                        : const Color(0xFF3A1C06),
                    0.34,
                  )
                : palette.outline;
            final radius = widget.pill
                ? BistreRadius.full
                : BistreRadius.control;
            final content = ConstrainedBox(
              constraints: BoxConstraints(minHeight: minH, minWidth: 40),
              child: Align(
                alignment: AlignmentDirectional.center,
                widthFactor: widget.expand ? null : 1.0,
                heightFactor: 1.0,
                child: _buildContent(
                  context,
                  theme,
                  enabled: enabled,
                  fg: palette.fg,
                ),
              ),
            );
            final surface = EaseDecoration(
              snap: pressed,
              decoration: BoxDecoration(
                color: (isSculptedPrimary || isSculptedSecondary)
                    ? null
                    : palette.bg,
                gradient: isSculptedPrimary
                    ? satinBronzeGradient(
                        theme,
                        baseColor: palette.bg,
                        hovered: hovered,
                        pressed: pressed,
                      )
                    : isSculptedSecondary
                    ? folioCardSurfaceGradient(theme, base: palette.bg)
                    : null,
                borderRadius: radius,
                border: primaryRim == null || primaryRim.a == 0
                    ? null
                    : Border.all(color: primaryRim),
                boxShadow: enabled && focused
                    ? calibratedFocusRingShadows(theme)
                    : isSculptedPrimary
                    ? (pressed
                          ? satinBronzePressedShadows(
                              theme,
                              baseColor: palette.bg,
                            )
                          : satinBronzeShadows(theme, baseColor: palette.bg))
                    : isSculptedSecondary
                    ? (pressed
                          ? folioCardPressedShadows(
                              theme,
                              plinthTint: plinthTint,
                            )
                          : folioKeycapShadows(theme, plinthTint: plinthTint))
                    : null,
              ),
              child: isSculptedPrimary
                  ? ClipRRect(
                      borderRadius: radius,
                      child: FolioMetallicBevelOverlay(
                        radius: radius,
                        engravedGroove: !widget.compact && !widget.pill,
                        child: content,
                      ),
                    )
                  : isSculptedSecondary
                  ? ClipRRect(
                      borderRadius: radius,
                      child: Folio3DBevelOverlay(
                        radius: radius,
                        child: content,
                      ),
                    )
                  : content,
            );
            return widget.expand
                ? Center(
                    heightFactor: 1.0,
                    child: SizedBox(width: double.infinity, child: surface),
                  )
                : Center(widthFactor: 1.0, heightFactor: 1.0, child: surface);
          },
        ),
      ),
    );
  }
}
