import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart';
import 'disclosure_reveal.dart';

/// Compact tonal notification strip tucked directly under the workspace header
/// (for OTA update notices and non-blocking workspace recovery banners).
class FolioTopBanner extends StatelessWidget {
  const FolioTopBanner({
    super.key,
    required this.visible,
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.actionEnabled = true,
    this.actionPrimary = false,
    this.dismissLabel,
    this.onDismiss,
    this.accentColor,
    this.progress,
    this.bottomGap = 0.0,
    this.reduceMotionOverride = false,
  });

  final bool visible, actionEnabled, actionPrimary, reduceMotionOverride;
  final BistreUiIcon icon;
  final String message;
  final String? actionLabel, dismissLabel;
  final VoidCallback? onAction, onDismiss;
  final Color? accentColor;

  /// Optional bottom progress bar: `0.0..1.0` determinate, `< 0` indeterminate, `null` hidden.
  final double? progress;

  /// Extra bottom breathing room reserved beneath the pill inside the disclosure reveal.
  final double bottomGap;

  Widget _buildAction() => EngravedButton(
    label: actionLabel!,
    primary: actionPrimary,
    compact: true,
    pill: true,
    onPressed: actionEnabled ? onAction : null,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = accentColor ?? theme.accentBrass;
    final stripFill = theme.reducedEffects
        ? theme.bgSurface
        : BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? 0.10 : 0.055),
            theme.bgElevated,
          );
    final stripBorder = theme.reducedEffects
        ? theme.borderControl
        : accent.withValues(alpha: theme.isDark ? 0.34 : 0.24);
    final hasAction =
        actionLabel != null && (onAction != null || !actionEnabled);
    final isCompact = isCompactViewport(context);
    final msg = InkText.caption(
      message,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
      maxLines: isCompact ? 1 : 2,
      overflow: TextOverflow.ellipsis,
    );
    return DisclosureReveal(
      open: visible,
      reduceMotionOverride: reduceMotionOverride,
      child: FolioBannerMotion(
        visible: visible,
        beginOffset: const Offset(0, -0.22),
        reduceMotionOverride: reduceMotionOverride,
        child: Semantics(
          liveRegion: true,
          child:
              BistreSpacing.steb(
                isCompact ? 10 : 16,
                2,
                isCompact ? 10 : 16,
                2 + bottomGap,
              ).pad(
                Center(
                  heightFactor: 1.0,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 500),
                    child: bistrePanel(
                      stripFill,
                      radius: BistreRadius.full,
                      border: stripBorder,
                      boxShadow: folioCardShadows(theme),
                      child: ClipRRect(
                        borderRadius: BistreRadius.full,
                        child: bistreColumn([
                          BistreSpacing.steb(8, 2, 6, 2).pad(
                            bistreRow([
                              bistrePanel(
                                accent.withValues(
                                  alpha: theme.isDark ? 0.22 : 0.12,
                                ),
                                radius: BistreRadius.full,
                                padding: const EdgeInsetsDirectional.all(4),
                                child: BistreIcon(
                                  icon,
                                  size: 11,
                                  color: accent,
                                ),
                              ),
                              const SizedBox(width: 8),
                              (hasAction
                                      ? LabelControlLayout(
                                          gap: isCompact ? 6 : 10,
                                          stackGap: 4,
                                          minLabelWidth: isCompact ? 64 : 80,
                                          scaleMinLabelWidth: false,
                                          label: msg,
                                          control: _buildAction(),
                                        )
                                      : msg)
                                  .exp,
                              if (onDismiss != null) ...[
                                const SizedBox(width: 4),
                                bistreCloseButton(
                                  dismissLabel ?? message,
                                  onDismiss,
                                  size: 11,
                                  dimension: 24,
                                ),
                              ],
                            ], max: true),
                          ),
                          if (progress != null)
                            FolioProgressBar(
                              progress: progress,
                              color: accent,
                              reduceMotionOverride: reduceMotionOverride,
                            ),
                        ]),
                      ),
                    ),
                  ),
                ),
              ),
        ),
      ),
    );
  }
}
