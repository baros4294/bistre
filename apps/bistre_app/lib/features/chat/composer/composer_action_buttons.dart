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
    final stopBase = theme.isDark
        ? Color.lerp(theme.statusErr, const Color(0xFF8C1D18), 0.42)!
        : theme.statusErr;
    final fg = isPrimary
        ? theme.onAccentWax
        : isDanger
        ? (theme.reducedEffects
              ? theme.statusErr
              : BistreAccentOption.readableInk(const Color(0xFFFFFAF4), <Color>[
                  stopBase,
                ], theme.inkPrimary))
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
                ? (theme.reducedEffects
                      ? theme.statusErr.withValues(
                          alpha: pressed ? 0.34 : (hovered ? 0.26 : 0.18),
                        )
                      : (pressed || hovered
                            ? opaqueStateFill(
                                stopBase,
                                onFill: fg,
                                amount: pressed ? 0.14 : 0.07,
                              )
                            : stopBase))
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
            final neutralFill = oklchSurfaceState(
              theme.bgElevated,
              theme,
              hovered: hovered,
              pressed: pressed,
            );
            final orbBase = isSculptedDanger
                ? bg
                : (isPrimary
                      ? bg
                      : (hovered && enabled ? theme.accentWax : idleBronze));
            final isSculptedOrb = isSculptedBronze || isSculptedDanger;
            final decoration = BoxDecoration(
              color: (isSculptedOrb || isSculptedNeutral) ? null : bg,
              gradient: isSculptedOrb
                  ? satinBronzeOrbGradient(
                      theme,
                      baseColor: orbBase,
                      hovered: hovered && enabled,
                      pressed: pressed && enabled,
                    )
                  : isSculptedNeutral
                  ? folioCardSurfaceGradient(theme, base: neutralFill)
                  : null,
              shape: BoxShape.circle,
              border: isSculptedOrb
                  ? Border.all(
                      color: Color.lerp(
                        orbBase,
                        theme.isDark
                            ? const Color(0xFFFFF4E0)
                            : const Color(0xFF4A1912),
                        0.32,
                      )!,
                    )
                  : isDanger
                  ? Border.all(color: theme.statusErr, width: 1.15)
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
                  : (isSculptedOrb
                        ? (pressed
                              ? satinBronzePressedShadows(
                                  theme,
                                  baseColor: orbBase,
                                )
                              : satinBronzeShadows(theme, baseColor: orbBase))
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
            final orb = SizedBox.square(
              dimension: size,
              child: _composerSurface(
                context,
                decoration,
                isSculptedOrb
                    ? FolioMetallicBevelOverlay(circular: true, child: glyph)
                    : glyph,
                reduceMotionOverride: reduceMotionOverride,
              ),
            );
            // Precision concentric socket collar derived in OKLCH from the active palette.
            final widgetBody = isSculptedOrb
                ? DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: BistreHsv.shiftOklchLightness(
                        theme.bgSurface,
                        theme.isDark ? -0.015 : -0.045,
                      ),
                      border: Border.all(
                        color:
                            (theme.isDark
                                    ? Color.lerp(
                                        theme.accentBrass,
                                        const Color(0xFFFFF4E0),
                                        0.45,
                                      )!
                                    : const Color(0xFFFFFFFF))
                                .withValues(alpha: theme.isDark ? 0.22 : 0.85),
                        width: 0.9,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.all(1.5),
                      child: orb,
                    ),
                  )
                : orb;
            return Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: widgetBody,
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
