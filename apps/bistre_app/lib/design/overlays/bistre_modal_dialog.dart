import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

/// Pushes an opaque-free modal route backed by [BistreModalDialog].
Future<void> pushBistreModal(
  BuildContext context,
  Widget Function(VoidCallback onClose) buildModal,
) => Navigator.of(context).push<void>(
  PageRouteBuilder<void>(
    opaque: false,
    transitionDuration: Duration.zero,
    reverseTransitionDuration: Duration.zero,
    pageBuilder: (routeCtx, _, _) =>
        buildModal(() => Navigator.of(routeCtx).pop()),
  ),
);

/// Reusable modal dialog shell wrapping [FolioModalBackdrop] + elevated [FolioSurface]
/// + canonical header and close button.
class BistreModalDialog extends StatelessWidget {
  const BistreModalDialog({
    super.key,
    this.title = '',
    this.titleWidget,
    this.icon,
    required this.closeLabel,
    required this.onClose,
    required this.child,
    this.footer,
    this.showDivider = false,
    this.maxWidth = 520,
    this.maxHeight,
    this.headerTrailing,
    this.padding = const EdgeInsetsDirectional.all(BistreSpacing.s16),
    this.reduceMotionOverride = false,
    this.closeIconSize = 14,
    this.debugLabel = 'modal',
    this.registerInPopoverRegistry = false,
  });

  final String title, closeLabel, debugLabel;
  final Widget? titleWidget, headerTrailing, footer;
  final BistreUiIcon? icon;
  final VoidCallback onClose;
  final Widget child;
  final double maxWidth, closeIconSize;
  final double? maxHeight;
  final EdgeInsetsGeometry padding;
  final bool reduceMotionOverride, showDivider, registerInPopoverRegistry;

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
                        if (icon != null) BistreIcon.accent(icon!),
                        (titleWidget ??
                                Semantics(
                                  header: true,
                                  child: InkText.title(title, singleLine: true),
                                ))
                            .exp,
                        if (headerTrailing != null) headerTrailing!,
                        bistreCloseButton(
                          closeLabel,
                          onClose,
                          size: closeIconSize,
                          dimension: 34,
                        ),
                      ],
                    ),
                    const SizedBox(height: BistreSpacing.s12),
                    if (showDivider) ...[
                      const FolioDivider(),
                      const SizedBox(height: BistreSpacing.s12),
                    ],
                    child.flexible,
                    if (footer != null) ...[
                      const SizedBox(height: BistreSpacing.s12),
                      footer!,
                    ],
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
