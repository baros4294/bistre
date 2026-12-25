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

/// Shows an explicit confirmation modal backed by [BistreModalDialog] and
/// returns `true` only when the user clicks the confirm button.
Future<bool> showBistreConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  required String cancelLabel,
  bool reduceMotionOverride = false,
}) async {
  final result = await Navigator.of(context).push<bool>(
    PageRouteBuilder<bool>(
      opaque: false,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (routeCtx, _, _) {
        final theme = BistreTheme.of(routeCtx);
        return BistreModalDialog(
          title: title,
          icon: BistreUiIcon.shield,
          closeLabel: cancelLabel,
          maxWidth: 420,
          debugLabel: 'confirm_dialog',
          reduceMotionOverride: reduceMotionOverride,
          onClose: () => Navigator.of(routeCtx).pop(false),
          footer: bistreWrap(
            [
              EngravedButton(
                key: const Key('bistre_confirm_cancel'),
                label: cancelLabel,
                compact: true,
                onPressed: () => Navigator.of(routeCtx).pop(false),
              ),
              EngravedButton(
                key: const Key('bistre_confirm_accept'),
                label: confirmLabel,
                compact: true,
                icon: BistreUiIcon.trash,
                iconColor: theme.statusErr,
                onPressed: () => Navigator.of(routeCtx).pop(true),
              ),
            ],
            spacing: BistreSpacing.s8,
            alignment: WrapAlignment.end,
          ),
          child: InkText.compact(message, color: theme.inkSecondary),
        );
      },
    ),
  );
  return result == true;
}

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
                child: bistreColumn([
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
                ], spacing: BistreSpacing.s12),
              ).constrain(
                maxWidth: maxWidth,
                maxHeight: maxHeight ?? double.infinity,
              ),
        ),
      ),
    );
  }
}
