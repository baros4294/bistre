import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../l10n/bistre_localizations.dart';
import '../../l10n/l10n_keys.g.dart';
import '../motion/bistre_motion_widgets.dart';
import '../motion/scroll_edge_fade.dart';
import '../primitives/folio_surfaces.dart' show BistreScaffoldBody;
import '../primitives/ink_primitives.dart';
import '../theme/bistre_decorations.dart';
import '../theme/bistre_theme.dart';
import 'hover_hint.dart';
import 'overlay_focus_trap.dart';
import 'popover_geometry.dart';

export 'overlay_focus_trap.dart';
export 'popover_geometry.dart';

/// Safely resolves the localized dismiss label (`shell.dismiss`) even in bare widget tests.
String? overlayDismissLabel(BuildContext context) => context
    .dependOnInheritedWidgetOfExactType<BistreLocalizations>()
    ?.notifier
    ?.t(L10nKey.shellDismiss);

/// Accessible full-bleed dismiss scrim paired with `BlockSemantics` across overlays.
Widget overlayDismissBackdrop(
  BuildContext context, {
  required VoidCallback? onDismiss,
  HitTestBehavior behavior = HitTestBehavior.opaque,
  bool dismissOnSecondaryTap = false,
  Color? color,
  Widget? child,
}) => Semantics(
  button: true,
  label: overlayDismissLabel(context),
  onTap: onDismiss,
  child: GestureDetector(
    behavior: behavior,
    onTap: onDismiss,
    onSecondaryTap: dismissOnSecondaryTap ? onDismiss : null,
    child:
        child ??
        (color == null ? const SizedBox.expand() : ColoredBox(color: color)),
  ),
);

/// Restores keyboard focus to [node] on the next frame if it is still mounted and focusable.
void restoreFocusNextFrame(FocusNode? node, {bool onlyIfUnclaimed = false}) {
  if (node == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (onlyIfUnclaimed) {
      final current = FocusManager.instance.primaryFocus;
      if (current != null && current != FocusManager.instance.rootScope) return;
    }
    final ctx = node.context;
    if (ctx != null && ctx.mounted && node.canRequestFocus) {
      node.requestFocus();
    }
  });
}

/// Effectful shell over [PopoverGeometry] that reads `MediaQuery` and `RenderBox` bounds.
abstract final class PopoverPlacement {
  /// Space kept between a popover and the window edge.
  static const double margin = 12;

  /// Top clearance reserved for the app header bar below `padding.top` at 1x scale.
  static const double headerClearance = 48;

  static RenderBox? _mountedBox(BuildContext? ctx) {
    if (ctx == null || !ctx.mounted) return null;
    final box = ctx.findRenderObject();
    return box is RenderBox && box.hasSize && box.attached ? box : null;
  }

  static double popoverWidthFor(
    BuildContext context,
    double preferred, {
    bool scaleWithText = true,
  }) => PopoverGeometry.popoverWidth(
    preferredWidth: scaleWithText
        ? textScaledWidth(context, preferred)
        : preferred,
    viewportWidth: MediaQuery.sizeOf(context).width,
    margin: margin,
  );

  static double popoverShiftFor(
    BuildContext anchor, {
    required double width,
    required bool alignStart,
  }) {
    final box = _mountedBox(anchor);
    if (box == null) return 0;
    return PopoverGeometry.horizontalShift(
      anchorLeft: box.localToGlobal(Offset.zero).dx,
      anchorWidth: box.size.width,
      popoverWidth: width,
      viewportWidth: MediaQuery.sizeOf(anchor).width,
      margin: margin,
      alignStart: alignStart,
      rtl: Directionality.of(anchor) == TextDirection.rtl,
    );
  }

  static ({bool openBelow, double maxHeight}) verticalPlacementFor(
    BuildContext anchor, {
    BuildContext? verticalAnchor,
    double preferredMaxHeight = 460,
    double minAboveBeforeFlip = 360,
    bool preferAbove = false,
    bool preferBelow = false,
    double verticalGap = 8,
  }) {
    if (!anchor.mounted) {
      return (openBelow: preferBelow, maxHeight: preferredMaxHeight);
    }
    final screenH = MediaQuery.sizeOf(anchor).height;
    final padding = MediaQuery.paddingOf(anchor);
    final usableBottom =
        screenH - MediaQuery.viewInsetsOf(anchor).bottom - padding.bottom;
    final scale = math.max(1.0, textScaleOf(anchor));
    final headerReserve = scale >= kHeaderStackTextScale
        ? math.max(headerClearance * scale, 108.0)
        : headerClearance * scale;
    final bodyTop = BistreScaffoldBody.topOf(anchor);
    final usableTop = bodyTop != null
        ? math.max(padding.top + margin, bodyTop + margin)
        : padding.top + headerReserve + margin;
    final box = _mountedBox(anchor);
    final topY = box?.localToGlobal(Offset.zero).dy;
    return PopoverGeometry.verticalPlacement(
      usableTop: usableTop,
      usableBottom: usableBottom,
      anchorTop: topY,
      anchorBottom: topY != null ? topY + box!.size.height : null,
      verticalAnchorTop: _mountedBox(verticalAnchor)
          ?.localToGlobal(Offset.zero)
          .dy,
      preferredMaxHeight: preferredMaxHeight,
      minAboveBeforeFlip: minAboveBeforeFlip,
      preferAbove: preferAbove,
      preferBelow: preferBelow,
      verticalGap: verticalGap,
      margin: margin,
    );
  }

  static ({double width, double maxHeight, Offset offset}) sidePlacementFor(
    BuildContext context, {
    required BuildContext? anchorContext,
    required TextDirection dir,
    required double preferredWidth,
    required double minBesideWidth,
    required double preferredMaxHeight,
    required double gap,
  }) {
    final box = _mountedBox(anchorContext);
    return PopoverGeometry.sidePlacement(
      viewportSize: MediaQuery.sizeOf(context),
      viewportPadding: MediaQuery.paddingOf(context),
      keyboardInset: MediaQuery.viewInsetsOf(context).bottom,
      direction: dir,
      anchorRect: box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size,
      preferredWidth: preferredWidth,
      minBesideWidth: minBesideWidth,
      preferredMaxHeight: preferredMaxHeight,
      gap: gap,
      margin: margin,
    );
  }
}

/// Reusable anchored popover shell owning `LayerLink`, dismiss scrim, placement math,
/// `AnchoredPopoverRegistry`, `FocusScope` trap + focus restore, `BlockSemantics`, and chrome.
class BistreAnchoredPopover extends StatefulWidget {
  const BistreAnchoredPopover({
    super.key,
    required this.anchorContext,
    required this.link,
    required this.onDismiss,
    required this.preferredWidth,
    required this.child,
    this.verticalAnchorContext,
    this.minWidth,
    this.scaleWidthWithText = true,
    this.preferredMaxHeight = 460,
    this.minAboveBeforeFlip = 360,
    this.alignStart = true,
    this.preferAbove = false,
    this.preferBelow = false,
    this.reduceMotionOverride = false,
    this.padding = defaultPadding,
    this.scrollable = false,
    this.surfaceKey,
    this.borderRadius = BistreRadius.r12,
    this.verticalGap = 8,
    this.autofocus = true,
    this.restoreFocusOnlyIfUnclaimed = false,
    this.onSurfaceHoverChanged,
  });

  static const EdgeInsetsDirectional defaultPadding =
      EdgeInsetsDirectional.fromSTEB(14, 12, 14, 12);

  final BuildContext anchorContext;
  final BuildContext? verticalAnchorContext;
  final LayerLink link;
  final VoidCallback onDismiss;
  final double preferredWidth, preferredMaxHeight, minAboveBeforeFlip;
  final double borderRadius, verticalGap;
  final double? minWidth;
  final bool scaleWidthWithText, alignStart, preferAbove, preferBelow;
  final bool reduceMotionOverride, scrollable, autofocus;
  final bool restoreFocusOnlyIfUnclaimed;
  final EdgeInsetsGeometry padding;
  final Key? surfaceKey;
  final ValueChanged<bool>? onSurfaceHoverChanged;
  final Widget child;

  @override
  State<BistreAnchoredPopover> createState() => _BistreAnchoredPopoverState();
}

class _BistreAnchoredPopoverState extends State<BistreAnchoredPopover> {
  final FocusScopeNode _scope = FocusScopeNode(
    debugLabel: 'bistre_anchored_popover',
  );
  late final EscapeKeyGuard _escapeGuard = EscapeKeyGuard((_) {
    if (HoverHint.dismissActive()) return true;
    _dismiss();
    return true;
  });
  FocusNode? _returnFocus;
  ScrollPosition? _scrollPosition;
  bool _restored = false, _reclampScheduled = false;
  Offset? _lastAnchorOrigin, _lastVerticalOrigin;

  void _syncScrollListener() {
    final next = widget.anchorContext.mounted
        ? Scrollable.maybeOf(widget.anchorContext)?.position
        : null;
    if (_scrollPosition == next) return;
    _scrollPosition?.removeListener(_onAnchorScroll);
    _scrollPosition = next;
    _scrollPosition?.addListener(_onAnchorScroll);
  }

  void _onAnchorScroll() {
    if (!mounted || _reclampScheduled) return;
    _reclampScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reclampScheduled = false;
      if (mounted) setState(() {});
    });
  }

  void _checkAnchorMovedPostFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final tOrigin = PopoverPlacement._mountedBox(widget.anchorContext)
          ?.localToGlobal(Offset.zero);
      final vOrigin = PopoverPlacement._mountedBox(widget.verticalAnchorContext)
          ?.localToGlobal(Offset.zero);
      if ((_lastAnchorOrigin != null && tOrigin != _lastAnchorOrigin) ||
          (_lastVerticalOrigin != null && vOrigin != _lastVerticalOrigin)) {
        setState(() {});
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _syncScrollListener();
    if (widget.autofocus) {
      _returnFocus = FocusManager.instance.primaryFocus;
    } else {
      _escapeGuard.setActive(true);
    }
    AnchoredPopoverRegistry.register(_dismiss);
    _checkAnchorMovedPostFrame();
  }

  @override
  void didUpdateWidget(BistreAnchoredPopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncScrollListener();
    if (!oldWidget.autofocus && widget.autofocus) {
      _escapeGuard.setActive(false);
      _returnFocus ??= FocusManager.instance.primaryFocus;
      _scope.requestFocus();
    } else if (oldWidget.autofocus && !widget.autofocus) {
      _escapeGuard.setActive(true);
    }
  }

  void _restoreFocus({bool onlyIfUnclaimed = false}) {
    if (_restored) return;
    _restored = true;
    final back = _returnFocus;
    _returnFocus = null;
    if (back != null) {
      restoreFocusNextFrame(back, onlyIfUnclaimed: onlyIfUnclaimed);
    }
  }

  void _dismiss() {
    _escapeGuard.setActive(false);
    AnchoredPopoverRegistry.unregister(_dismiss);
    _restoreFocus();
    widget.onDismiss();
  }

  @override
  void dispose() {
    _scrollPosition?.removeListener(_onAnchorScroll);
    _scrollPosition = null;
    _escapeGuard.setActive(false);
    AnchoredPopoverRegistry.unregister(_dismiss);
    _restoreFocus(onlyIfUnclaimed: widget.restoreFocusOnlyIfUnclaimed);
    _scope.dispose();
    super.dispose();
  }

  AlignmentDirectional _anchorEdge(bool below, bool target) {
    final bottom = target ? below : !below;
    if (widget.alignStart) {
      return bottom
          ? AlignmentDirectional.bottomStart
          : AlignmentDirectional.topStart;
    }
    return bottom
        ? AlignmentDirectional.bottomEnd
        : AlignmentDirectional.topEnd;
  }

  ({BoxConstraints box, double shift, double verticalOffset, bool openBelow})
  _resolvePlacement(BuildContext context) {
    final maxW = PopoverPlacement.popoverWidthFor(
      context,
      widget.preferredWidth,
      scaleWithText: widget.scaleWidthWithText,
    );
    final minW = widget.minWidth == null
        ? maxW
        : math.min(
            maxW,
            widget.scaleWidthWithText
                ? textScaledWidth(context, widget.minWidth!)
                : widget.minWidth!,
          );
    final anchor = widget.anchorContext.mounted
        ? widget.anchorContext
        : context;
    final v = PopoverPlacement.verticalPlacementFor(
      anchor,
      verticalAnchor: widget.verticalAnchorContext,
      preferredMaxHeight: widget.preferredMaxHeight,
      minAboveBeforeFlip: widget.minAboveBeforeFlip,
      preferAbove: widget.preferAbove,
      preferBelow: widget.preferBelow,
      verticalGap: widget.verticalGap,
    );
    final vBox = PopoverPlacement._mountedBox(widget.verticalAnchorContext);
    final tBox = PopoverPlacement._mountedBox(widget.anchorContext);
    _lastVerticalOrigin = vBox?.localToGlobal(Offset.zero);
    _lastAnchorOrigin = tBox?.localToGlobal(Offset.zero);
    final verticalOffset = v.openBelow
        ? widget.verticalGap
        : (vBox != null && tBox != null
              ? vBox.localToGlobal(Offset.zero).dy -
                    tBox.localToGlobal(Offset.zero).dy -
                    widget.verticalGap
              : -widget.verticalGap);
    return (
      box: BoxConstraints(
        minWidth: minW,
        maxWidth: maxW,
        maxHeight: v.maxHeight,
      ),
      shift: widget.anchorContext.mounted
          ? PopoverPlacement.popoverShiftFor(
              widget.anchorContext,
              width: maxW,
              alignStart: widget.alignStart,
            )
          : 0,
      verticalOffset: verticalOffset,
      openBelow: v.openBelow,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final p = _resolvePlacement(context);
    final followerAnchor = _anchorEdge(p.openBelow, false).resolve(dir);
    final reduce = BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    final parentAnim = FolioOverlayFade.maybeAnimationOf(context);
    Widget inner = ConstrainedBox(
      constraints: p.box,
      child: FolioSurface(
        key: widget.surfaceKey,
        tone: FolioTone.elevated,
        borderRadius: widget.borderRadius,
        padding: widget.scrollable
            ? EdgeInsetsDirectional.zero
            : widget.padding,
        boxShadow: folioFloatingShadows(theme),
        child: widget.scrollable
            ? ScrollEdgeFade.singleChild(
                fadeColor: theme.bgElevated,
                padding: widget.padding,
                child: widget.child,
              )
            : widget.child,
      ),
    );
    if (widget.onSurfaceHoverChanged case final onHover?) {
      inner = MouseRegion(
        opaque: false,
        onEnter: (_) => onHover(true),
        onExit: (_) => onHover(false),
        child: inner,
      );
    }
    final surface = BistreOverlayFocusTrap(
      focusScopeNode: _scope,
      debugLabel: 'bistre_anchored_popover',
      autofocus: widget.autofocus,
      restoreFocus: false,
      onDismiss: _dismiss,
      child: inner,
    );
    final dyBegin = p.openBelow ? -0.025 : 0.025;
    final animatedSurface = reduce
        ? surface
        : parentAnim != null
        ? RepaintBoundary(
            child: AnimatedBuilder(
              animation: parentAnim,
              child: surface,
              builder: (_, child) {
                final t = parentAnim.value;
                final s = 0.95 + 0.05 * t;
                return FractionalTranslation(
                  translation: Offset(0, dyBegin * (1.0 - t)),
                  child: Transform(
                    alignment: followerAnchor,
                    transform: s == 1.0
                        ? Matrix4.identity()
                        : (Matrix4.identity()..scaleByDouble(s, s, 1, 1)),
                    child: child,
                  ),
                );
              },
            ),
          )
        : RepaintBoundary(
            child: FolioFadeSlide(
              beginOffset: Offset(0, dyBegin),
              beginScale: 0.95,
              scaleAlignment: followerAnchor,
              fade: true,
              reduceMotionOverride: widget.reduceMotionOverride,
              child: surface,
            ),
          );
    final follower = CompositedTransformFollower(
      link: widget.link,
      showWhenUnlinked: false,
      targetAnchor: _anchorEdge(p.openBelow, true).resolve(dir),
      followerAnchor: followerAnchor,
      offset: Offset(p.shift, p.verticalOffset),
      child: animatedSurface,
    );
    if (!widget.autofocus) return Stack(children: [follower]);
    return modalRouteSemantics(
      child: Stack(
        children: [
          Positioned.fill(
            child: overlayDismissBackdrop(
              context,
              onDismiss: _dismiss,
              dismissOnSecondaryTap: true,
              color: isPhoneWidth(context)
                  ? theme.scrim.withValues(alpha: 0.45)
                  : null,
            ),
          ),
          follower,
        ],
      ),
    );
  }
}

/// Anchors a [FolioOverlay] trigger with [CompositedTransformTarget] and exposes live open state.
Widget anchoredPopoverTrigger({
  Key? key,
  Key? targetKey,
  required FolioOverlayController controller,
  required LayerLink link,
  required WidgetBuilder overlayBuilder,
  required Widget Function(BuildContext context, bool isOpen) builder,
  bool reduceMotionOverride = false,
}) => FolioOverlay(
  key: key,
  controller: controller,
  overlayBuilder: overlayBuilder,
  reduceMotionOverride: reduceMotionOverride,
  scaleChild: false,
  child: CompositedTransformTarget(
    key: targetKey,
    link: link,
    child: ValueListenableBuilder(
      valueListenable: controller.openListenable,
      builder: (context, isOpen, _) => builder(context, isOpen),
    ),
  ),
);
