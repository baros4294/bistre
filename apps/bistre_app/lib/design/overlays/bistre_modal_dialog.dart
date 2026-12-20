import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Reusable modal dialog shell wrapping [FolioModalBackdrop] + elevated [FolioSurface]
/// + canonical header and close button.
class BistreModalDialog extends StatelessWidget {
  const BistreModalDialog({
    super.key,
    required this.title,
    required this.closeLabel,
    required this.onClose,
    required this.child,
    this.maxWidth = 520,
    this.maxHeight,
    this.headerTrailing,
    this.padding = const EdgeInsetsDirectional.all(BistreSpacing.s16),
    this.reduceMotionOverride = false,
  });

  final String title;
  final String closeLabel;
  final VoidCallback onClose;
  final Widget child;
  final double maxWidth;
  final double? maxHeight;
  final Widget? headerTrailing;
  final EdgeInsetsGeometry padding;
  final bool reduceMotionOverride;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return FolioModalBackdrop(
      onDismiss: onClose,
      reduceMotionOverride: reduceMotionOverride,
      child: Padding(
        padding: const EdgeInsetsDirectional.all(BistreSpacing.s16),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {},
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: maxWidth,
              maxHeight: maxHeight ?? double.infinity,
            ),
            child: FolioSurface(
              tone: FolioTone.elevated,
              borderRadius: BistreRadius.r12,
              padding: padding,
              boxShadow: theme.floatingShadow,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          header: true,
                          child: InkText(
                            title,
                            role: InkTextRole.titleMedium,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      if (headerTrailing != null) ...[
                        const SizedBox(width: BistreSpacing.s8),
                        headerTrailing!,
                      ],
                      const SizedBox(width: BistreSpacing.s8),
                      BistreIconButton(
                        icon: BistreUiIcon.close,
                        semanticsLabel: closeLabel,
                        onPressed: onClose,
                        size: 14,
                      ),
                    ],
                  ),
                  const SizedBox(height: BistreSpacing.s12),
                  Flexible(child: child),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
