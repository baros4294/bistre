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
            final isSculptedDanger = !theme.reducedEffects && isDanger;
            final isSculptedNeutral =
                !theme.reducedEffects &&
                !isPrimary &&
                !isMuted &&
                !isDanger &&
                enabled;
            final dangerFill = BistreHsv.blendOver(
              theme.statusErr.withValues(
                alpha: pressed
                    ? (theme.isDark ? 0.28 : 0.18)
                    : (hovered
                          ? (theme.isDark ? 0.22 : 0.14)
                          : (theme.isDark ? 0.16 : 0.09)),
              ),
              theme.bgElevated,
            );
            final neutralFill = oklchSurfaceState(
              theme.bgElevated,
              theme,
              hovered: hovered,
              pressed: pressed,
            );
            final bronzeBase = isPrimary
                ? bg
                : (hovered && enabled ? theme.accentWax : idleBronze);
            final decoration = BoxDecoration(
              color: (isSculptedBronze || isSculptedDanger || isSculptedNeutral)
                  ? null
                  : bg,
              gradient: isSculptedBronze
                  ? satinBronzeOrbGradient(
                      theme,
                      baseColor: bronzeBase,
                      hovered: hovered && enabled,
                      pressed: pressed && enabled,
                    )
                  : isSculptedDanger
                  ? folioCardSurfaceGradient(theme, base: dangerFill)
                  : isSculptedNeutral
                  ? folioCardSurfaceGradient(theme, base: neutralFill)
                  : null,
              shape: BoxShape.circle,
              border: isDanger
                  ? Border.all(
                      color: theme.statusErr.withValues(
                        alpha: theme.reducedEffects ? 1.0 : 0.65,
                      ),
                      width: 1.15,
                    )
                  : isSculptedBronze
                  ? Border.all(
                      color: Color.lerp(
                        bronzeBase,
                        theme.isDark
                            ? const Color(0xFFFFF4E0)
                            : const Color(0xFF4A270B),
                        0.32,
                      )!,
                    )
                  : isSculptedNeutral
                  ? Border.all(
                      color: hovered || pressed
                          ? theme.borderControl
                          : theme.borderHairline,
                    )
                  : (!isPrimary && theme.reducedEffects)
                  ? Border.all(color: theme.borderControl)
                  : null,
              boxShadow: enabled && focused
                  ? calibratedFocusRingShadows(theme)
                  : (isSculptedBronze
                        ? (pressed
                              ? satinBronzePressedShadows(
                                  theme,
                                  baseColor: bronzeBase,
                                )
                              : satinBronzeShadows(
                                  theme,
                                  baseColor: bronzeBase,
                                ))
                        : isSculptedDanger
                        ? (pressed
                              ? folioCardPressedShadows(
                                  theme,
                                  plinthTint: theme.statusErr,
                                )
                              : folioKeycapShadows(
                                  theme,
                                  plinthTint: theme.statusErr,
                                ))
                        : isSculptedNeutral
                        ? (pressed
                              ? folioCardPressedShadows(theme)
                              : folioKeycapShadows(theme))
                        : null),
            );
            final glyph = BistreMorphIcon(
              icon,
              size: iconSize,
              color: fg,
              reduceMotionOverride: reduceMotionOverride,
            ).centered;
            return Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: SizedBox.square(
                dimension: size,
                child: _composerSurface(
                  context,
                  decoration,
                  isSculptedBronze
                      ? FolioMetallicBevelOverlay(circular: true, child: glyph)
                      : glyph,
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
