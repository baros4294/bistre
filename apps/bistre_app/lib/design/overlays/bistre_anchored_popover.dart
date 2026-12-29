part of 'popover_placement.dart';

/// Reusable anchored popover shell with placement math, focus trap, and scrim.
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

  void _checkAnchorMovedPostFrame() =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Offset? originOf(BuildContext? ctx) =>
            PopoverPlacement.mountedBoxOf(ctx)?.localToGlobal(Offset.zero);
        if ((_lastAnchorOrigin != null &&
                originOf(widget.anchorContext) != _lastAnchorOrigin) ||
            (_lastVerticalOrigin != null &&
                originOf(widget.verticalAnchorContext) !=
                    _lastVerticalOrigin)) {
          setState(() {});
        }
      });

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

  AlignmentDirectional _anchorEdge(bool below, bool target) =>
      switch ((widget.alignStart, target ? below : !below)) {
        (true, true) => AlignmentDirectional.bottomStart,
        (true, false) => AlignmentDirectional.topStart,
        (false, true) => AlignmentDirectional.bottomEnd,
        (false, false) => AlignmentDirectional.topEnd,
      };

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
    _lastVerticalOrigin = PopoverPlacement.mountedBoxOf(
      widget.verticalAnchorContext,
    )?.localToGlobal(Offset.zero);
    _lastAnchorOrigin = PopoverPlacement.mountedBoxOf(widget.anchorContext)
        ?.localToGlobal(Offset.zero);
    final verticalOffset = v.openBelow
        ? widget.verticalGap
        : (_lastVerticalOrigin != null && _lastAnchorOrigin != null
              ? _lastVerticalOrigin!.dy -
                    _lastAnchorOrigin!.dy -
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

  Widget _wrapAnimatedSurface(
    BuildContext context, {
    required Widget surface,
    required Alignment followerAnchor,
    required double dyBegin,
    required bool reduce,
  }) {
    if (reduce) return surface;
    final parentAnim = FolioOverlayFade.maybeAnimationOf(context);
    if (parentAnim != null) {
      return RepaintBoundary(
        child: bistreScaleSlideTransition(
          progress: parentAnim,
          child: surface,
          scaleAlignment: followerAnchor,
          beginScale: 0.95,
          dyBegin: dyBegin,
        ),
      );
    }
    return RepaintBoundary(
      child: FolioFadeSlide(
        beginOffset: Offset(0, dyBegin),
        beginScale: 0.95,
        scaleAlignment: followerAnchor,
        fade: true,
        reduceMotionOverride: widget.reduceMotionOverride,
        child: surface,
      ),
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
    final follower = CompositedTransformFollower(
      link: widget.link,
      showWhenUnlinked: false,
      targetAnchor: _anchorEdge(p.openBelow, true).resolve(dir),
      followerAnchor: followerAnchor,
      offset: Offset(p.shift, p.verticalOffset),
      child: _wrapAnimatedSurface(
        context,
        surface: surface,
        followerAnchor: followerAnchor,
        dyBegin: p.openBelow ? -0.025 : 0.025,
        reduce: reduce,
      ),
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
