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
    required this.title,
    this.subtitle,
    this.singleLineTitle = true,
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
  final String? subtitle;
  final Widget? headerTrailing, footer;
  final BistreUiIcon? icon;
  final VoidCallback? onClose;
  final Widget child;
  final double maxWidth, closeIconSize;
  final double? maxHeight;
  final EdgeInsetsGeometry padding;
  final bool singleLineTitle,
      reduceMotionOverride,
      showDivider,
      registerInPopoverRegistry;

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
                  spacing: BistreSpacing.s12,
                  children: [
                    BistrePanelHeader(
                      title: title,
                      role: InkTextRole.titleMedium,
                      singleLine: singleLineTitle,
                      subtitle: subtitle,
                      leading: icon == null ? null : BistreIcon.accent(icon!),
                      badge: headerTrailing,
                      badgeGap: BistreSpacing.s8,
                      trailing: bistreCloseButton(
                        closeLabel,
                        onClose,
                        size: closeIconSize,
                        dimension: 34,
                      ),
                      trailingGap: BistreSpacing.s8,
                    ),
                    if (showDivider) const FolioDivider(),
                    child.flexible,
                    if (footer != null) footer!,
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
