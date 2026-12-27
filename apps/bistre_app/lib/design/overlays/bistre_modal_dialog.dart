import 'dart:async';

import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_theme.dart';

export 'bistre_bottom_sheet.dart';

/// Opaque-free modal route driving GPU-composited push and pop transitions in
/// coordination with [FolioModalBackdrop] while honoring [BistreMotion.shouldReduceMotion].
class BistreModalRoute<T> extends PageRoute<T> {
  BistreModalRoute({
    required this.pageBuilder,
    this.reduceMotion = false,
    super.settings,
  });

  final WidgetBuilder pageBuilder;
  final bool reduceMotion;

  @override
  bool get opaque => false;

  @override
  bool get barrierDismissible => false;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration =>
      reduceMotion ? Duration.zero : BistreMotion.arriving;

  @override
  Duration get reverseTransitionDuration =>
      reduceMotion ? Duration.zero : BistreMotion.leaving;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => pageBuilder(context);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

/// Pushes an opaque-free modal route backed by [BistreModalDialog] or
/// [BistreBottomSheet], falling back to the root [Overlay] when no [Navigator]
/// ancestor exists.
Future<void> pushBistreModal(
  BuildContext context,
  Widget Function(VoidCallback onClose) buildModal, {
  bool reduceMotionOverride = false,
}) {
  final nav = Navigator.maybeOf(context);
  if (nav != null) {
    return nav.push<void>(
      BistreModalRoute<void>(
        reduceMotion: BistreMotion.shouldReduceMotion(
          context,
          reduceMotionOverride: reduceMotionOverride,
        ),
        pageBuilder: (routeCtx) =>
            buildModal(() => Navigator.of(routeCtx).pop()),
      ),
    );
  }
  final overlay = Overlay.of(context, rootOverlay: true);
  final done = Completer<void>();
  late final OverlayEntry entry;
  void close() {
    if (entry.mounted) entry.remove();
    if (!done.isCompleted) done.complete();
  }

  entry = OverlayEntry(builder: (_) => buildModal(close));
  overlay.insert(entry);
  return done.future;
}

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
  final reduce = BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: reduceMotionOverride,
  );
  final result = await Navigator.of(context).push<bool>(
    BistreModalRoute<bool>(
      reduceMotion: reduce,
      pageBuilder: (routeCtx) {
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
                destructive: true,
                icon: BistreUiIcon.trash,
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
    final header = BistrePanelHeader(
      title: title,
      role: InkTextRole.titleMedium,
      singleLine: singleLineTitle,
      subtitle: subtitle,
      leading: icon == null ? null : BistreIcon.accent(icon!, size: 16),
      badge: headerTrailing,
      badgeGap: BistreSpacing.s8,
      trailing: bistreCloseButton(
        closeLabel,
        onClose,
        size: closeIconSize,
        dimension: 34,
      ),
      trailingGap: BistreSpacing.s8,
    );
    if (isPhoneWidth(context)) {
      return BistreBottomSheet(
        onDismiss: onClose,
        header: header,
        footer: footer,
        showDivider: showDivider,
        maxHeight: maxHeight,
        reduceMotionOverride: reduceMotionOverride,
        debugLabel: debugLabel,
        registerInPopoverRegistry: registerInPopoverRegistry,
        child: child,
      );
    }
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
                borderRadius: BistreRadius.r14,
                padding: padding,
                boxShadow: theme.floatingShadow,
                child: bistreColumn([
                  header,
                  if (showDivider) const FolioDivider(),
                  child.flexible,
                  if (footer != null) ...[
                    if (showDivider) const FolioDivider(),
                    footer!,
                  ],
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
