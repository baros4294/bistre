import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_focus_ring.dart'
    show calibratedFocusRingShadows;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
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
        ? (theme.reducedEffects ? theme.inkMuted : theme.onAccentWax)
        : theme.inkPrimary;
    return AdaptiveTapTarget(
      compact: true,
      child: HoverHint(
        message: semanticsLabel,
        child: BistreInteractive(
          onTap: onPressed,
          enabled: enabled,
          semanticsLabel: semanticsLabel,
          pressScale: 0.96,
          hoverScale: 1.012,
          showDefaultFocusRing: false,
          stateBuilder: (_, hovered, focused, pressed) {
            final idleBronze = BistreHsv.blendOver(
              theme.accentWax.withValues(alpha: theme.isDark ? 0.78 : 0.88),
              theme.bgElevated,
            );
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
                ? (theme.reducedEffects
                      ? theme.bgSurface
                      : (hovered && enabled ? theme.accentWax : idleBronze))
                : (pressed || hovered
                      ? BistreHsv.blendOver(theme.hoverTint, theme.bgSurface)
                      : theme.bgSurface);
            final isSculptedBronze =
                !theme.reducedEffects && (isPrimary || isMuted);
            final bronzeBase = isPrimary
                ? bg
                : (hovered && enabled ? theme.accentWax : idleBronze);
            final decoration = BoxDecoration(
              color: isSculptedBronze ? null : bg,
              gradient: isSculptedBronze
                  ? satinBronzeGradient(
                      theme,
                      baseColor: bronzeBase,
                      hovered: hovered && enabled,
                      pressed: pressed && enabled,
                    )
                  : null,
              shape: BoxShape.circle,
              border: isDanger
                  ? Border.all(
                      color: theme.statusErr.withValues(
                        alpha: theme.reducedEffects ? 1.0 : 0.65,
                      ),
                      width: 1.25,
                    )
                  : isSculptedBronze
                  ? Border.all(
                      color: Color.lerp(
                        bronzeBase,
                        theme.isDark
                            ? const Color(0xFFFFF4E0)
                            : const Color(0xFF4A270B),
                        0.24,
                      )!,
                    )
                  : (!isPrimary && theme.reducedEffects)
                  ? Border.all(color: theme.borderControl)
                  : null,
              boxShadow: enabled && focused
                  ? calibratedFocusRingShadows(theme)
                  : (isSculptedBronze ? satinBronzeShadows(theme) : null),
            );
            return Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: SizedBox.square(
                dimension: size,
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
              ),
            );
          },
        ),
      ),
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
