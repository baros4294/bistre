import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart';
import 'disclosure_reveal.dart';

/// Architectural hairline notification strip tucked directly under the workspace header
/// (for connectivity recovery, safe mode, crash notice, and OTA update banners).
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
    this.topGap = 0.0,
    this.bottomGap = 0.0,
    this.reduceMotionOverride = false,
    this.livePulse = false,
    this.timestamp,
  });

  final bool visible,
      actionEnabled,
      actionPrimary,
      reduceMotionOverride,
      livePulse;
  final BistreUiIcon icon;
  final String message;
  final String? actionLabel, dismissLabel, timestamp;
  final VoidCallback? onAction, onDismiss;
  final Color? accentColor;

  /// Optional bottom progress bar: `0.0..1.0` determinate, `< 0` indeterminate, `null` hidden.
  final double? progress;

  /// Extra top and bottom breathing room reserved inside the disclosure reveal.
  final double topGap, bottomGap;

  Widget _buildAction() => EngravedButton(
    label: actionLabel!,
    primary: actionPrimary,
    tonal: !actionPrimary,
    compact: true,
    pill: true,
    onPressed: actionEnabled ? onAction : null,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = accentColor ?? theme.accentBrass;
    final stripFill = theme.reducedEffects
        ? theme.bgElevated
        : BistreHsv.blendOver(
            accent.withValues(alpha: theme.isDark ? 0.04 : 0.035),
            theme.isDark ? theme.bgSurface : theme.bgElevated,
          );
    final readableAccent = BistreAccentOption.readableInk(
      accent,
      <Color>[stripFill],
      theme.inkPrimary,
      minRatio: theme.reducedEffects ? 7.0 : 4.5,
    );
    final stripBorder = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final hasAction =
        actionLabel != null && (onAction != null || !actionEnabled);
    final hasStamp = timestamp != null && timestamp!.trim().isNotEmpty;
    final isCompact = isCompactViewport(context);
    final headline = InkText.caption(
      message,
      color: theme.inkPrimary,
      fontWeight: FontWeight.w500,
      tabularFigures: true,
      maxLines: isCompact ? 1 : 2,
      overflow: TextOverflow.ellipsis,
    );
    final msg = hasStamp
        ? bistreColumn([
            headline,
            Directionality(
              textDirection: TextDirection.ltr,
              child: InkText.caption(
                timestamp!,
                key: const Key('folio_top_banner_timestamp'),
                color: theme.inkMuted,
                tabularFigures: true,
                singleLine: true,
              ),
            ),
          ], start: true)
        : headline;
    return DisclosureReveal(
      open: visible,
      reduceMotionOverride: reduceMotionOverride,
      child: Semantics(
        liveRegion: visible,
        child:
            BistreSpacing.steb(
              isCompact ? 10 : 16,
              isCompact && topGap > 0 ? topGap : 2 + topGap,
              isCompact ? 10 : 16,
              2 + bottomGap,
            ).pad(
              Center(
                heightFactor: 1.0,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(BistreRadius.r6),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: stripFill,
                        borderRadius: BorderRadius.circular(BistreRadius.r6),
                        border: Border.all(color: stripBorder),
                      ),
                      child: Stack(
                        children: [
                          PositionedDirectional(
                            start: 0,
                            top: 0,
                            bottom: 0,
                            width: 2.5,
                            child: ColoredBox(
                              key: const Key('folio_top_banner_rail'),
                              color: theme.reducedEffects
                                  ? theme.borderControl
                                  : readableAccent,
                            ),
                          ),
                          bistreColumn([
                            BistreSpacing.steb(
                              12,
                              isCompact ? 2 : 3,
                              onDismiss != null ? 6 : 12,
                              isCompact ? 2 : 3,
                            ).pad(
                              bistreRow([
                                if (livePulse) ...[
                                  StreamingPulseDot(
                                    color: readableAccent,
                                    size: 5,
                                    reduceMotionOverride: reduceMotionOverride,
                                  ),
                                  const SizedBox(width: 5),
                                ],
                                BistreIcon(
                                  icon,
                                  size: 14,
                                  color: readableAccent,
                                ),
                                const SizedBox(width: 7),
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
                                height: 2.0,
                                borderless: true,
                                reduceMotionOverride: reduceMotionOverride,
                              ),
                          ]),
                        ],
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
