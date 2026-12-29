import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

Widget _composerSurface(
  BuildContext context,
  BoxDecoration decoration,
  Widget child, {
  bool reduceMotionOverride = false,
}) =>
    BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: reduceMotionOverride,
    )
    ? DecoratedBox(decoration: decoration, child: child)
    : EaseDecoration(decoration: decoration, child: child);

class _ComposerPressButton extends StatefulWidget {
  const _ComposerPressButton({
    required this.tip,
    required this.semanticsLabel,
    required this.onPressed,
    required this.builder,
    this.enabled = true,
    this.expanded,
    this.showDefaultFocusRing = true,
  });

  final String tip, semanticsLabel;
  final VoidCallback? onPressed;
  final Widget Function(bool hovered, bool focused, bool pressed) builder;
  final bool enabled, showDefaultFocusRing;
  final bool? expanded;

  @override
  State<_ComposerPressButton> createState() => _ComposerPressButtonState();
}

class _ComposerPressButtonState extends State<_ComposerPressButton> {
  bool _pressed = false;
  void _set(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) => AdaptiveTapTarget(
    child: HoverHint(
      message: widget.tip,
      child: BistreInteractive(
        onTap: widget.onPressed,
        enabled: widget.enabled,
        semanticsLabel: widget.semanticsLabel,
        expanded: widget.expanded,
        pressScale: 0.96,
        hoverScale: 1.012,
        showDefaultFocusRing: widget.showDefaultFocusRing,
        focusBorderRadius: BistreRadius.r6,
        builder: (_, hovered, focused) => Listener(
          onPointerDown: widget.enabled ? (_) => _set(true) : null,
          onPointerUp: (_) => _set(false),
          onPointerCancel: (_) => _set(false),
          child: widget.builder(hovered, focused, _pressed),
        ),
      ),
    ),
  );
}

/// Circular icon-only action button (Send, Queue, Stop) inside a full
/// `minTapTarget` hit area with hover/long-press tooltip and keyboard focus ring.
class ComposerCircleAction extends StatelessWidget {
  const ComposerCircleAction({
    super.key,
    required this.icon,
    required this.semanticsLabel,
    required this.onPressed,
    this.primary = false,
    this.muted = false,
    this.danger = false,
    this.reduceMotionOverride = false,
    this.size = 36,
    this.iconSize = 16,
  });

  final BistreUiIcon icon;
  final String semanticsLabel;
  final VoidCallback? onPressed;
  final bool primary, muted, danger, reduceMotionOverride;
  final double size, iconSize;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final enabled = onPressed != null;
    final isPrimary = primary && enabled;
    final isDanger = danger && enabled;
    final isMuted = muted || !enabled;
    final fg = isPrimary
        ? theme.onAccentWax
        : isDanger
        ? theme.statusErr
        : isMuted
        ? theme.inkMuted
        : theme.inkPrimary;
    return _ComposerPressButton(
      tip: semanticsLabel,
      semanticsLabel: semanticsLabel,
      onPressed: onPressed,
      enabled: enabled,
      showDefaultFocusRing: false,
      builder: (hovered, focused, pressed) {
        final bg = isPrimary
            ? (pressed || hovered
                  ? opaqueStateFill(
                      theme.accentWax,
                      onFill: theme.onAccentWax,
                      amount: pressed ? 0.14 : 0.07,
                    )
                  : theme.accentWax)
            : isDanger
            ? theme.statusErr.withValues(
                alpha: pressed ? 0.34 : (hovered ? 0.26 : 0.18),
              )
            : isMuted
            ? (hovered && enabled
                  ? theme.hoverTint
                  : theme.reducedEffects
                  ? theme.bgSurface
                  : theme.bgSurface.withValues(
                      alpha: theme.isDark ? 0.72 : 0.85,
                    ))
            : (pressed || hovered
                  ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
                  : theme.bgSurface);
        final decoration = BoxDecoration(
          color: bg,
          borderRadius: BistreRadius.control,
          border: isDanger
              ? Border.all(
                  color: theme.statusErr.withValues(
                    alpha: theme.reducedEffects ? 1.0 : 0.65,
                  ),
                  width: 1.25,
                )
              : !isPrimary
              ? Border.all(
                  color: theme.reducedEffects
                      ? theme.borderControl
                      : (hovered && enabled
                            ? theme.borderControl
                            : theme.borderHairline),
                )
              : null,
          boxShadow: enabled && focused
              ? dualFocusRingShadows(
                  theme,
                  baseShadows: isPrimary ? theme.cardShadow : const [],
                )
              : (isPrimary ? theme.cardShadow : null),
        );
        return SizedBox.square(
          dimension: size * iconScaleOf(context),
          child: _composerSurface(
            context,
            decoration,
            BistreMorphIcon(
              icon,
              size: iconSize,
              color: fg,
              reduceMotionOverride: reduceMotionOverride,
            ).centered,
            reduceMotionOverride: reduceMotionOverride,
          ),
        );
      },
    );
  }
}

/// Borderless ghost trigger for secondary composer controls (`Tools`, `Thinking`, `Format`).
class ComposerGhostChip extends StatelessWidget {
  const ComposerGhostChip({
    super.key,
    required this.leading,
    required this.label,
    required this.semanticsLabel,
    required this.onPressed,
    this.tooltip,
    this.active = false,
    this.expanded,
  });

  final Widget leading;
  final String label, semanticsLabel;
  final String? tooltip;
  final VoidCallback onPressed;
  final bool active;
  final bool? expanded;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasText = label.isNotEmpty, isOpen = expanded == true;
    return _ComposerPressButton(
      tip: tooltip ?? semanticsLabel,
      semanticsLabel: semanticsLabel,
      onPressed: onPressed,
      expanded: expanded,
      builder: (hovered, _, pressed) {
        final openFill = theme.reducedEffects
            ? theme.hoverTint
            : BistreHsv.blendOver(
                theme.accentBrass.withValues(alpha: theme.isDark ? 0.16 : 0.10),
                theme.bgElevated,
              );
        final pressedFill = theme.reducedEffects
            ? theme.hoverTint
            : BistreHsv.blendOver(
                theme.hoverTint,
                theme.bgSurface.withValues(alpha: theme.isDark ? 0.55 : 0.65),
              );
        final decoration = BoxDecoration(
          color: isOpen
              ? openFill
              : pressed
              ? pressedFill
              : hovered
              ? theme.hoverTint
              : null,
          borderRadius: BistreRadius.chip,
          border: isOpen
              ? Border.all(color: theme.accentBrass)
              : (hovered || pressed) && theme.reducedEffects
              ? Border.all(color: theme.borderControl)
              : null,
        );
        return _composerSurface(
          context,
          decoration,
          BistreSpacing.xy(hasText ? 7 : 6, 4).pad(
            bistreRow([
              leading,
              if (hasText)
                InkText.label(
                  label,
                  softWrap: false,
                  color: active || isOpen
                      ? theme.inkPrimary
                      : theme.inkSecondary,
                  singleLine: true,
                ).flexible,
            ], spacing: 5),
          ),
        ).constrain(minHeight: 30);
      },
    );
  }
}

/// Phone composer toggle that opens and closes the tray of occasional controls.
class ComposerTrayToggle extends StatelessWidget {
  const ComposerTrayToggle({
    super.key,
    required this.open,
    required this.marked,
    required this.onToggle,
  });

  final bool open, marked;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context),
        l10n = BistreLocalizations.of(context);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        BistreIconButton(
          icon: open ? BistreUiIcon.close : BistreUiIcon.plus,
          size: 16,
          dimension: 36,
          active: open,
          expanded: open,
          semanticsLabel: l10n.t(
            open ? L10nKey.composerToolsHide : L10nKey.composerToolsShow,
          ),
          onPressed: onToggle,
        ),
        if (marked && !open)
          PositionedDirectional(
            top: 6,
            end: 6,
            child: IgnorePointer(child: bistreDot(theme.accentBrass, 6)),
          ),
      ],
    );
  }
}

/// Icon button for composer voice controls (mic / live voice).
Widget composerVoiceIconButton(
  BuildContext context,
  BistreUiIcon icon,
  bool active,
  L10nKey labelKey,
  VoidCallback onPressed, {
  bool compact = false,
}) => BistreIconButton(
  icon: icon,
  size: 15,
  dimension: compact ? 28 : 32,
  borderRadius: BistreRadius.chip,
  active: active,
  color: active
      ? BistreTheme.of(context).accentWax
      : BistreTheme.of(context).inkSecondary,
  semanticsLabel: BistreLocalizations.of(context).t(labelKey),
  onPressed: onPressed,
);
