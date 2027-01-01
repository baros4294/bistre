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
  final bool scaleWidthWithText,
      alignStart,
      preferAbove,
      preferBelow,
      reduceMotionOverride,
      scrollable,
      autofocus,
      restoreFocusOnlyIfUnclaimed;
  final EdgeInsetsGeometry padding;
  final Key? surfaceKey;
  final ValueChanged<bool>? onSurfaceHoverChanged;
  final Widget child;

  @override
  State<BistreAnchoredPopover> createState() => _BistreAnchoredPopoverState();
}

typedef _Placement = ({
  BoxConstraints box,
  double shift,
  double dy,
  bool below,
});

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
  bool _restored = false,
      _reclampScheduled = false,
      _wasClosing = false,
      _dismissed = false;
  Offset? _lastAnchorOrigin, _lastVerticalOrigin;
  _Placement? _lastPlacement;

  void _syncScrollListener() {
    final next = widget.anchorContext.mounted
        ? Scrollable.maybeOf(widget.anchorContext)?.position
        : null;
    if (_scrollPosition == next) return;
    _scrollPosition?.removeListener(_onAnchorScroll);
    (_scrollPosition = next)?.addListener(_onAnchorScroll);
  }

  void _onAnchorScroll() {
    if (!mounted || _reclampScheduled) return;
    _reclampScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reclampScheduled = false;
      if (mounted) setState(() {});
    });
  }

  static Offset? _originOf(BuildContext? ctx) =>
      PopoverPlacement.mountedBoxOf(ctx)?.localToGlobal(Offset.zero);

  void _checkAnchorMovedPostFrame() =>
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final moved =
            (_lastAnchorOrigin != null &&
                _originOf(widget.anchorContext) != _lastAnchorOrigin) ||
            (_lastVerticalOrigin != null &&
                _originOf(widget.verticalAnchorContext) != _lastVerticalOrigin);
        if (moved) setState(() {});
      });

  void _arm({bool requestFocus = false}) {
    _dismissed = _restored = false;
    AnchoredPopoverRegistry.register(_dismiss);
    if (!widget.autofocus) return _escapeGuard.setActive(true);
    _returnFocus ??= FocusManager.instance.primaryFocus;
    if (!requestFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_wasClosing && !_scope.hasFocus) _scope.requestFocus();
    });
  }

  @override
  void initState() {
    super.initState();
    _syncScrollListener();
    _arm();
    _checkAnchorMovedPostFrame();
  }

  @override
  void didUpdateWidget(BistreAnchoredPopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncScrollListener();
    if (oldWidget.autofocus == widget.autofocus) return;
    _escapeGuard.setActive(!widget.autofocus);
    if (widget.autofocus) {
      _returnFocus ??= FocusManager.instance.primaryFocus;
      _scope.requestFocus();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final closing = FolioOverlayFade.isClosingOf(context);
    if (_wasClosing && !closing) _arm(requestFocus: true);
    _wasClosing = closing;
  }

  void _disarm() {
    _escapeGuard.setActive(false);
    AnchoredPopoverRegistry.unregister(_dismiss);
  }

  void _restoreFocus({bool onlyIfUnclaimed = false}) {
    if (_restored) return;
    _restored = true;
    restoreFocusNextFrame(_returnFocus, onlyIfUnclaimed: onlyIfUnclaimed);
    _returnFocus = null;
  }

  void _dismiss() {
    if (_dismissed) return;
    _dismissed = true;
    _disarm();
    _restoreFocus();
    widget.onDismiss();
  }

  @override
  void dispose() {
    _scrollPosition?.removeListener(_onAnchorScroll);
    _scrollPosition = null;
    _disarm();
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

  _Placement _resolvePlacement(BuildContext context) {
    final anchorBox = PopoverPlacement.mountedBoxOf(widget.anchorContext);
    if (anchorBox == null && _lastPlacement != null) return _lastPlacement!;
    final scale = widget.scaleWidthWithText;
    final maxW = PopoverPlacement.popoverWidthFor(
      context,
      widget.preferredWidth,
      scaleWithText: scale,
    );
    final rawMin = widget.minWidth;
    final minW = rawMin == null
        ? maxW
        : math.min(maxW, scale ? textScaledWidth(context, rawMin) : rawMin);
    final v = PopoverPlacement.verticalPlacementFor(
      widget.anchorContext.mounted ? widget.anchorContext : context,
      verticalAnchor: widget.verticalAnchorContext,
      preferredMaxHeight: widget.preferredMaxHeight,
      minAboveBeforeFlip: widget.minAboveBeforeFlip,
      preferAbove: widget.preferAbove,
      preferBelow: widget.preferBelow,
      verticalGap: widget.verticalGap,
    );
    final vO = _lastVerticalOrigin = _originOf(widget.verticalAnchorContext);
    final aO = _lastAnchorOrigin = anchorBox?.localToGlobal(Offset.zero);
    final gap = widget.verticalGap;
    final dy = v.openBelow
        ? gap
        : (vO != null && aO != null ? vO.dy - aO.dy - gap : -gap);
    final shift = anchorBox == null
        ? 0.0
        : PopoverPlacement.popoverShiftFor(
            widget.anchorContext,
            width: maxW,
            alignStart: widget.alignStart,
          );
    return _lastPlacement = (
      box: BoxConstraints(
        minWidth: minW,
        maxWidth: maxW,
        maxHeight: v.maxHeight,
      ),
      shift: shift,
      dy: dy,
      below: v.openBelow,
    );
  }

  Widget _wrapAnimatedSurface(
    BuildContext context,
    Widget surface,
    Alignment followerAnchor,
    double dyBegin,
  ) {
    if (BistreMotion.shouldReduceMotion(
      context,
      reduceMotionOverride: widget.reduceMotionOverride,
    )) {
      return surface;
    }
    final tilt = dyBegin < 0 ? -0.068 : 0.068;
    final parentAnim = FolioOverlayFade.maybeAnimationOf(context);
    return RepaintBoundary(
      child: parentAnim != null
          ? bistreScaleSlideTransition(
              progress: parentAnim,
              child: surface,
              scaleAlignment: followerAnchor,
              beginScale: 0.915,
              dyBegin: dyBegin,
              perspectiveTilt: tilt,
            )
          : FolioFadeSlide(
              beginOffset: Offset(0, dyBegin),
              beginScale: 0.915,
              beginPerspectiveTilt: tilt,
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
    final followerAnchor = _anchorEdge(p.below, false).resolve(dir);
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
    final follower = CompositedTransformFollower(
      link: widget.link,
      showWhenUnlinked: false,
      targetAnchor: _anchorEdge(p.below, true).resolve(dir),
      followerAnchor: followerAnchor,
      offset: Offset(p.shift, p.dy),
      child: _wrapAnimatedSurface(
        context,
        BistreOverlayFocusTrap(
          focusScopeNode: _scope,
          debugLabel: 'bistre_anchored_popover',
          autofocus: widget.autofocus,
          restoreFocus: false,
          onDismiss: _dismiss,
          child: inner,
        ),
        followerAnchor,
        p.below ? -0.025 : 0.025,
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
                  ? (theme.reducedEffects
                        ? theme.scrim
                        : theme.scrim.withValues(alpha: 0.45))
                  : null,
            ),
          ),
          follower,
        ],
      ),
    );
  }
}
