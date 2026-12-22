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
    this.debugLabel = 'modal',
    this.registerInPopoverRegistry = false,
  });

  final String title, closeLabel, debugLabel;
  final VoidCallback? onClose;
  final Widget child;
  final double maxWidth;
  final double? maxHeight;
  final Widget? headerTrailing;
  final EdgeInsetsGeometry padding;
  final bool reduceMotionOverride, registerInPopoverRegistry;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return FolioModalBackdrop(
      debugLabel: debugLabel,
      registerInPopoverRegistry: registerInPopoverRegistry,
      onDismiss: onClose,
      reduceMotionOverride: reduceMotionOverride,
      child: (const EdgeInsetsDirectional.all(BistreSpacing.s16)).pad(
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {},
          child:
              FolioSurface(
                tone: FolioTone.elevated,
                borderRadius: BistreRadius.r12,
                padding: padding,
                boxShadow: theme.floatingShadow,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      spacing: BistreSpacing.s8,
                      children: [
                        Semantics(
                          header: true,
                          child: InkText.title(title, singleLine: true),
                        ).exp,
                        if (headerTrailing != null) headerTrailing!,
                        bistreCloseButton(
                          closeLabel,
                          onClose,
                          size: 14,
                          dimension: 34,
                        ),
                      ],
                    ),
                    const SizedBox(height: BistreSpacing.s12),
                    child.flexible,
                  ],
                ),
              ).constrain(
                maxWidth: maxWidth,
                maxHeight: maxHeight ?? double.infinity,
              ),
        ),
      ),
    );
  }
}
