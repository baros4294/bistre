import 'package:flutter/widgets.dart';

import '../../../design/controls/bistre_focus_ring.dart'
    show calibratedFocusRingShadows;
import '../../../design/controls/bistre_interactive.dart';
import '../../../design/controls/press_feedback.dart';
import '../../../design/motion/folio_activity_indicators.dart';
import '../../../design/motion/folio_presence.dart';
import '../../../design/overlays/hover_hint.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

/// GPU-composited VSYNC entrance/exit slot for [ScrollToLatestPill].
class ScrollToLatestSlot extends StatelessWidget {
  const ScrollToLatestSlot({
    super.key,
    required this.visible,
    required this.isStreaming,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool visible, isStreaming, reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => FolioPresence(
    visible: visible,
    beginOffset: const Offset(0, 0.28),
    beginScale: 0.88,
    reduceMotionOverride: reduceMotionOverride,
    child: ScrollToLatestPill(
      isStreaming: isStreaming,
      reduceMotionOverride: reduceMotionOverride,
      onPressed: onPressed,
    ),
  );
}

/// Hairline-framed control that returns the reading stream to the latest
/// message, pairing warm `bgElevated` + crisp `1 px` hairline framing with a subtle
/// `accentWax` live streaming pulse dot while the assistant is actively generating.
class ScrollToLatestPill extends StatelessWidget {
  const ScrollToLatestPill({
    super.key,
    required this.isStreaming,
    required this.reduceMotionOverride,
    required this.onPressed,
  });

  final bool isStreaming, reduceMotionOverride;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final label = l10n.t(L10nKey.chatActionJumpLatest);
    final scale = iconScaleOf(context);
    final height = (36.0 * scale).clamp(36.0, 46.0);
    final restingBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;

    return AdaptiveTapTarget(
      child: HoverHint(
        message: label,
        child: BistreInteractive(
          onTap: onPressed,
          semanticsLabel: label,
          showDefaultFocusRing: false,
          pressScale: 0.95,
          hoverScale: 1.02,
          stateBuilder: (_, hovered, focused, pressed) {
            final bg = hovered || pressed
                ? BistreHsv.blendOver(
                    theme.hoverTint.withValues(
                      alpha: theme.hoverTint.a * (pressed ? 1.5 : 1.0),
                    ),
                    theme.bgElevated,
                  )
                : theme.bgElevated;
            final borderColor = focused
                ? theme.accentBrass
                : hovered
                ? (theme.reducedEffects
                      ? theme.accentBrass
                      : theme.borderControl)
                : restingBorder;
            final isSculpted = !theme.reducedEffects;
            final inner = ConstrainedBox(
              constraints: BoxConstraints(minWidth: height, minHeight: height),
              child: Padding(
                padding: isStreaming
                    ? EdgeInsetsDirectional.fromSTEB(
                        10 * scale,
                        0,
                        9 * scale,
                        0,
                      )
                    : EdgeInsetsDirectional.zero,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 7,
                  children: [
                    if (isStreaming) ...[
                      StreamingPulseDot(
                        key: const Key('scroll_to_latest_streaming_dot'),
                        color: theme.accentWax,
                        size: (6.5 * scale).clamp(6.5, 9.0),
                        reduceMotionOverride: reduceMotionOverride,
                      ),
                      SizedBox(
                        width: 1,
                        height: (14 * scale).clamp(14.0, 18.0),
                        child: ColoredBox(color: restingBorder),
                      ),
                    ],
                    BistreIcon(
                      BistreUiIcon.chevronDown,
                      size: 16,
                      color: hovered || focused
                          ? theme.inkPrimary
                          : theme.inkSecondary,
                    ),
                  ],
                ),
              ),
            );
            return EaseDecoration(
              snap: pressed,
              decoration: BoxDecoration(
                color: isSculpted ? null : bg,
                gradient: isSculpted
                    ? folioCardSurfaceGradient(theme, base: bg)
                    : null,
                borderRadius: BistreRadius.chip,
                border: Border.all(color: borderColor),
                boxShadow: focused
                    ? calibratedFocusRingShadows(theme)
                    : isSculpted
                    ? (pressed
                          ? folioCardPressedShadows(theme)
                          : folioKeycapShadows(theme))
                    : null,
              ),
              child: isSculpted
                  ? ClipRRect(
                      borderRadius: BistreRadius.chip,
                      child: Folio3DBevelOverlay(
                        radius: BistreRadius.chip,
                        child: inner,
                      ),
                    )
                  : inner,
            );
          },
        ),
      ),
    );
  }
}
