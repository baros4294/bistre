import 'package:flutter/widgets.dart';

import '../layout/label_control_layout.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';
import 'bistre_motion_widgets.dart';
import 'disclosure_reveal.dart';

/// Slim top notification bar tucked directly under the workspace header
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
    this.reduceMotionOverride = false,
  });

  final bool visible;
  final BistreUiIcon icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool actionEnabled;
  final bool actionPrimary;
  final String? dismissLabel;
  final VoidCallback? onDismiss;
  final Color? accentColor;

  /// Optional bottom progress bar: `0.0..1.0` determinate, `< 0` indeterminate, `null` hidden.
  final double? progress;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final accent = accentColor ?? theme.accentBrass;
    final msg = InkText(
      message,
      role: InkTextRole.bodyCompact,
      color: theme.inkPrimary,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
    final hasAction =
        actionLabel != null && (onAction != null || !actionEnabled);
    return DisclosureReveal(
      open: visible,
      reduceMotionOverride: reduceMotionOverride,
      child: Semantics(
        liveRegion: true,
        child: ColoredBox(
          color: theme.bgSurface,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 6, 12, 6),
                child: Row(
                  children: [
                    BistreIcon(icon, size: 15, color: accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: hasAction
                          ? LabelControlLayout(
                              gap: 10,
                              stackGap: 6,
                              minLabelWidth: 140,
                              label: msg,
                              control: EngravedButton(
                                label: actionLabel!,
                                primary: actionPrimary,
                                compact: true,
                                onPressed: actionEnabled ? onAction : null,
                              ),
                            )
                          : msg,
                    ),
                    if (onDismiss != null) ...[
                      const SizedBox(width: 6),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        size: 13,
                        dimension: 28,
                        semanticsLabel: dismissLabel ?? message,
                        onPressed: onDismiss,
                      ),
                    ],
                  ],
                ),
              ),
              if (progress != null)
                FolioProgressBar(
                  progress: progress,
                  color: accent,
                  reduceMotionOverride: reduceMotionOverride,
                )
              else
                const FolioDivider(),
            ],
          ),
        ),
      ),
    );
  }
}
