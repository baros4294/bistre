import 'dart:async';

import 'package:flutter/widgets.dart';

import '../motion/bistre_motion_widgets.dart';
import '../primitives/bistre_icons.dart';
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart'
    show folioBrassMedallion, folioFiligreeFrame, paletteElevatedShadows;
import '../theme/bistre_theme.dart';

export 'bistre_bottom_sheet.dart';

abstract class _BistreBaseRoute<T> extends PageRoute<T> {
  _BistreBaseRoute({
    required this.pageBuilder,
    this.reduceMotion = false,
    super.settings,
  });

  final WidgetBuilder pageBuilder;
  final bool reduceMotion;

  /// Evaluates live reduced-motion state from [navigator]'s active context
  /// instead of relying solely on push-time [reduceMotion] capture.
  bool get effectiveReduceMotion {
    if (reduceMotion) return true;
    final ctx = navigator?.context;
    if (ctx == null || !ctx.mounted) return false;
    return (MediaQuery.maybeDisableAnimationsOf(ctx) ?? false) ||
        BistreMotion.shouldReduceMotion(ctx);
  }

  @override
  Color? get barrierColor => null;
  @override
  String? get barrierLabel => null;
  @override
  bool get maintainState => true;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => pageBuilder(context);
}

/// Opaque page route driving critically damped fade + micro-slide transitions
/// (`BistreMotion.open` forward, `BistreMotion.close` reverse) with `0 ms` snap
/// under [BistreMotion.shouldReduceMotion].
class BistrePageRoute<T> extends _BistreBaseRoute<T> {
  BistrePageRoute({
    required super.pageBuilder,
    super.reduceMotion,
    super.settings,
  });

  CurvedAnimation? _curvedAnimation;
  Animation<double>? _curvedParent;

  CurvedAnimation _resolveCurvedAnimation(Animation<double> parent) {
    if (identical(_curvedParent, parent) && _curvedAnimation != null) {
      return _curvedAnimation!;
    }
    _curvedAnimation?.dispose();
    _curvedParent = parent;
    return _curvedAnimation = CurvedAnimation(
      parent: parent,
      curve: CriticallyDampedSpringCurve.open,
      reverseCurve: CriticallyDampedSpringCurve.close,
    );
  }

  @override
  void dispose() {
    _curvedAnimation?.dispose();
    _curvedAnimation = null;
    _curvedParent = null;
    super.dispose();
  }

  @override
  Duration get transitionDuration =>
      effectiveReduceMotion ? Duration.zero : BistreMotion.open;
  @override
  Duration get reverseTransitionDuration =>
      effectiveReduceMotion ? Duration.zero : BistreMotion.close;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (isFirst ||
        effectiveReduceMotion ||
        (MediaQuery.maybeDisableAnimationsOf(context) ?? false) ||
        BistreMotion.shouldReduceMotion(context) ||
        animation.status == AnimationStatus.completed) {
      return child;
    }
    final curved = _resolveCurvedAnimation(animation);
    return FadeTransition(
      opacity: curved,
      alwaysIncludeSemantics: true,
      child: SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(0, 0.015),
          end: Offset.zero,
        ).animate(curved),
        textDirection: Directionality.maybeOf(context),
        child: child,
      ),
    );
  }
}

/// Opaque-free modal route driving GPU-composited push and pop transitions in
/// coordination with [FolioModalBackdrop] while honoring [BistreMotion.shouldReduceMotion].
class BistreModalRoute<T> extends _BistreBaseRoute<T> {
  BistreModalRoute({
    required super.pageBuilder,
    super.reduceMotion,
    super.settings,
  });

  @override
  bool get opaque => false;
  @override
  bool get barrierDismissible => false;
  @override
  Duration get transitionDuration =>
      effectiveReduceMotion ? Duration.zero : BistreMotion.arriving;
  @override
  Duration get reverseTransitionDuration =>
      effectiveReduceMotion ? Duration.zero : BistreMotion.leaving;

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

/// Pushes an opaque-free modal route backed by [BistreModalDialog] or
/// [BistreBottomSheet], falling back to the root [Overlay] when no [Navigator] exists.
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
/// returns `true` only when the user confirms.
Future<bool> showBistreConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  required String cancelLabel,
  bool destructive = true,
  bool reduceMotionOverride = false,
}) async {
  final reduce = BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: reduceMotionOverride,
  );
  final result = await Navigator.of(context).push<bool>(
    BistreModalRoute<bool>(
      reduceMotion: reduce,
      pageBuilder: (routeCtx) => _BistreConfirmDialog(
        title: title,
        message: message,
        confirmLabel: confirmLabel,
        cancelLabel: cancelLabel,
        destructive: destructive,
        reduceMotionOverride: reduceMotionOverride,
        onResult: (confirmed) => Navigator.of(routeCtx).pop(confirmed),
      ),
    ),
  );
  return result == true;
}

class _BistreConfirmDialog extends StatefulWidget {
  const _BistreConfirmDialog({
    required this.title,
    required this.message,
    required this.confirmLabel,
    required this.cancelLabel,
    required this.destructive,
    required this.reduceMotionOverride,
    required this.onResult,
  });

  final String title, message, confirmLabel, cancelLabel;
  final bool destructive, reduceMotionOverride;
  final ValueChanged<bool> onResult;

  @override
  State<_BistreConfirmDialog> createState() => _BistreConfirmDialogState();
}

class _BistreConfirmDialogState extends State<_BistreConfirmDialog> {
  final FocusNode _cancelFocus = FocusNode(debugLabel: 'confirm_cancel');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_cancelFocus.hasFocus) _cancelFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _cancelFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return BistreModalDialog(
      title: widget.title,
      icon: BistreUiIcon.shield,
      iconColor: widget.destructive ? theme.statusErr : theme.accentBrass,
      accentRailColor: widget.destructive ? theme.statusErr : null,
      closeLabel: widget.cancelLabel,
      maxWidth: 420,
      padding: const EdgeInsetsDirectional.fromSTEB(20, 16, 20, 16),
      debugLabel: 'confirm_dialog',
      reduceMotionOverride: widget.reduceMotionOverride,
      onClose: () => widget.onResult(false),
      footer: bistreWrap(
        [
          EngravedButton(
            key: const Key('bistre_confirm_cancel'),
            focusNode: _cancelFocus,
            label: widget.cancelLabel,
            compact: true,
            quiet: true,
            onPressed: () => widget.onResult(false),
          ),
          EngravedButton(
            key: const Key('bistre_confirm_accept'),
            label: widget.confirmLabel,
            compact: true,
            destructive: widget.destructive,
            primary: !widget.destructive,
            icon: widget.destructive ? BistreUiIcon.trash : null,
            onPressed: () => widget.onResult(true),
          ),
        ],
        spacing: BistreSpacing.s8,
        runSpacing: BistreSpacing.s8,
        alignment: WrapAlignment.end,
        center: true,
      ),
      child: SingleChildScrollView(
        child: InkText.compact(widget.message, color: theme.inkSecondary),
      ),
    );
  }
}

/// Reusable modal dialog shell wrapping [FolioModalBackdrop] + elevated [FolioSurface]
/// + canonical header, hairline footer separation, and close button.
class BistreModalDialog extends StatelessWidget {
  const BistreModalDialog({
    super.key,
    required this.title,
    this.subtitle,
    this.singleLineTitle = true,
    this.icon,
    this.iconColor,
    this.accentRailColor,
    required this.closeLabel,
    required this.onClose,
    required this.child,
    this.footer,
    this.showDivider = false,
    this.showFooterDivider = true,
    this.recessedHeader = false,
    this.maxWidth = 520,
    this.maxHeight,
    this.headerTrailing,
    this.padding = const EdgeInsetsDirectional.all(BistreSpacing.s16),
    this.reduceMotionOverride = false,
    this.closeIconSize = 14,
    this.debugLabel = 'modal',
    this.registerInPopoverRegistry = false,
    this.visible = true,
    this.onExitComplete,
  });

  final String title, closeLabel, debugLabel;
  final String? subtitle;
  final Widget? headerTrailing, footer;
  final BistreUiIcon? icon;
  final Color? iconColor, accentRailColor;
  final VoidCallback? onClose, onExitComplete;
  final Widget child;
  final double maxWidth, closeIconSize;
  final double? maxHeight;
  final EdgeInsetsGeometry padding;
  final bool singleLineTitle,
      reduceMotionOverride,
      showDivider,
      showFooterDivider,
      recessedHeader,
      registerInPopoverRegistry,
      visible;

  List<Widget> _footerSlots(BistreThemeData theme, {required bool padFooter}) =>
      [
        if (footer != null) ...[
          if (showDivider || showFooterDivider) const FolioDivider(),
          if (padFooter)
            ColoredBox(
              color: theme.recessedSurfaceOn(
                theme.bgElevated,
                lightDepth: 0.022,
                darkDepth: 0.10,
              ),
              child: BistreSpacing.xy(20, 12).pad(footer!),
            )
          else
            footer!,
        ],
      ];

  Widget _buildDesktopSurface(BistreThemeData theme, Widget header) {
    final borderColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final Widget body = recessedHeader
        ? ClipRRect(
            borderRadius: BorderRadius.circular(BistreRadius.r14),
            child: bistreColumn([
              ColoredBox(
                key: const Key('bistre_modal_recessed_header'),
                color: theme.recessedSurfaceOn(
                  theme.bgElevated,
                  lightDepth: 0.032,
                  darkDepth: 0.15,
                ),
                child: BistreSpacing.steb(20, 14, 12, 14).pad(header),
              ),
              const FolioDivider(),
              padding.pad(child).flexible,
              ..._footerSlots(theme, padFooter: true),
            ]),
          )
        : bistreColumn([
            header,
            if (showDivider) const FolioDivider(),
            child.flexible,
            ..._footerSlots(theme, padFooter: false),
          ], spacing: BistreSpacing.s12);
    final surface = FolioSurface(
      tone: FolioTone.elevated,
      borderColor: recessedHeader ? const Color(0x00000000) : borderColor,
      borderRadius: BistreRadius.r14,
      padding: recessedHeader ? EdgeInsetsDirectional.zero : padding,
      boxShadow: recessedHeader ? null : theme.floatingShadow,
      child: body,
    );
    return recessedHeader
        ? folioFiligreeFrame(
            theme,
            shadows: paletteElevatedShadows(theme),
            child: surface,
          )
        : surface;
  }

  Widget? _buildHeaderIcon(BistreThemeData theme) {
    if (icon == null) return null;
    if (recessedHeader && iconColor == null) {
      final fg = theme.reducedEffects
          ? theme.inkPrimary
          : (theme.isDark ? const Color(0xFFFFF5E2) : const Color(0xFF3A1E0A));
      return folioBrassMedallion(
        theme,
        size: 32,
        child: BistreIcon(icon!, size: 16, color: fg),
      );
    }
    final tint = iconColor ?? theme.accentBrass;
    return BistreIcon(icon!, size: 18, color: tint);
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final header = BistrePanelHeader(
      title: title,
      role: InkTextRole.titleMedium,
      singleLine: singleLineTitle,
      subtitle: subtitle,
      leading: _buildHeaderIcon(theme),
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
        visible: visible,
        onExitComplete: onExitComplete,
        header: header,
        footer: footer,
        showDivider: showDivider,
        showFooterDivider: showFooterDivider,
        recessedHeader: recessedHeader,
        maxHeight: maxHeight,
        padding: padding,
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
      visible: visible,
      onExitComplete: onExitComplete,
      reduceMotionOverride: reduceMotionOverride,
      child: const EdgeInsetsDirectional.all(BistreSpacing.s16).pad(
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {},
          child: _buildDesktopSurface(theme, header).constrain(
            maxWidth: maxWidth,
            maxHeight: maxHeight ?? double.infinity,
          ),
        ),
      ),
    );
  }
}
