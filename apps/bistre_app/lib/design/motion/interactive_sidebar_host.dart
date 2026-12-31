part of 'sidebar_drawer_host.dart';

bool _reduceDrawerMotion(BuildContext context, bool override) =>
    BistreMotion.shouldReduceMotion(context, reduceMotionOverride: override);

/// Shared dismissible scrim layer for desktop overlay and mobile push drawers.
Widget buildDrawerScrim(
  BuildContext context, {
  required Color scrimColor,
  required Animation<double> opacity,
  required bool reduced,
  required VoidCallback onDismiss,
}) => overlayDismissBackdrop(
  context,
  onDismiss: onDismiss,
  child: reduced
      ? ColoredBox(color: scrimColor)
      : RepaintBoundary(
          child: FadeTransition(
            opacity: opacity,
            child: ColoredBox(color: scrimColor),
          ),
        ),
);

/// Controller for interactive mobile push-slide drawers.
class InteractiveSidebarController {
  _InteractiveSidebarHostState? _state;
  final ValueNotifier<bool> openNotifier = ValueNotifier<bool>(false);

  bool get isOpen => _state?.isOpen ?? false;
  bool get isOpenOrOpening => _state?.isOpenOrOpening ?? false;
  double get progress => _state?.progress ?? 0.0;
  InteractiveDrawerPhase get phase =>
      _state?._phase ?? InteractiveDrawerPhase.closed;

  void open() => _state?.openInteractive();
  void close() => _state?.closeInteractive();
  void toggle() => _state?.toggleInteractive();
  void resetImmediate() => _state?.resetImmediate();

  void dispose() {
    _state = null;
    openNotifier.dispose();
  }
}

/// Mobile push-slide drawer with critically damped VSYNC touch-drag detents.
class InteractiveSidebarHost extends StatefulWidget {
  const InteractiveSidebarHost({
    super.key,
    required this.controller,
    required this.sidebarBuilder,
    required this.child,
    this.gestureEnabled = true,
    this.reduceMotionOverride = false,
    this.prewarmWhenClosed = false,
    this.onOpenChanged,
  });

  final InteractiveSidebarController controller;
  final WidgetBuilder sidebarBuilder;
  final Widget child;
  final bool gestureEnabled, reduceMotionOverride, prewarmWhenClosed;
  final ValueChanged<bool>? onOpenChanged;

  static const double maxDrawerWidth = 304.0, drawerWidthFactor = 0.84;
  static const double flingVelocityPxPerSec = 320.0, settleOpenThreshold = 0.42;

  @override
  State<InteractiveSidebarHost> createState() => _InteractiveSidebarHostState();
}

class _InteractiveSidebarHostState extends State<InteractiveSidebarHost>
    with SingleTickerProviderStateMixin {
  static const double _kBezelPx = 36.0;

  late final _spring = DrawerSpringDriver(
    vsync: this,
    initialValue: 0.0,
    unbounded: false,
  );
  late final _parallax = Tween<Offset>(
    begin: const Offset(-0.18, 0.0),
    end: Offset.zero,
  ).animate(_spring.controller);
  final _drawerTrap = DrawerFocusTrap('mobile_sidebar_drawer');

  InteractiveDrawerPhase _phase = InteractiveDrawerPhase.closed;
  bool _openNotified = false, _dragAllowed = false;
  bool _panelMounted = false;
  bool _waitingPrewarmGate = false;
  bool _prewarmFrameScheduled = false;
  Widget? _cachedSidebarChild;

  bool get isOpen => _spring.value >= 0.5;
  bool get isOpenOrOpening => _spring.value > 0.0;
  double get progress => _spring.value;
  bool get _dragging => _phase == InteractiveDrawerPhase.dragging;
  bool get _closed => _spring.value <= 0.0;
  bool get _reduced =>
      _reduceDrawerMotion(context, widget.reduceMotionOverride);

  @override
  void initState() {
    super.initState();
    widget.controller._state = this;
    _spring.controller.addListener(_syncState);
    _schedulePrewarmIfNeeded();
  }

  void _schedulePrewarmIfNeeded() {
    if (_panelMounted || !widget.prewarmWhenClosed) return;
    if (!CodeHighlightGate.isReady) {
      if (_waitingPrewarmGate) return;
      _waitingPrewarmGate = true;
      CodeHighlightGate.ready.addListener(_onPrewarmGateReady);
      return;
    }
    _schedulePrewarmFrame();
  }

  void _detachPrewarmGate() {
    if (!_waitingPrewarmGate) return;
    _waitingPrewarmGate = false;
    CodeHighlightGate.ready.removeListener(_onPrewarmGateReady);
  }

  void _onPrewarmGateReady() {
    if (!CodeHighlightGate.isReady) return;
    _detachPrewarmGate();
    _schedulePrewarmFrame();
  }

  void _schedulePrewarmFrame() {
    if (_panelMounted || _prewarmFrameScheduled) return;
    _prewarmFrameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _prewarmFrameScheduled = false;
      if (!mounted ||
          _panelMounted ||
          !widget.prewarmWhenClosed ||
          !CodeHighlightGate.isReady) {
        return;
      }
      setState(() => _panelMounted = true);
    });
  }

  void _snapIfReduced() {
    if (_spring.snapIfReduced(_reduced, _openNotified ? 1.0 : 0.0)) {
      _phase = _openNotified
          ? InteractiveDrawerPhase.open
          : InteractiveDrawerPhase.closed;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cachedSidebarChild = null;
    _snapIfReduced();
  }

  @override
  void didUpdateWidget(covariant InteractiveSidebarHost old) {
    super.didUpdateWidget(old);
    if (old.sidebarBuilder != widget.sidebarBuilder) {
      _cachedSidebarChild = null;
    }
    if (!old.prewarmWhenClosed && widget.prewarmWhenClosed) {
      _schedulePrewarmIfNeeded();
    } else if (old.prewarmWhenClosed && !widget.prewarmWhenClosed) {
      _detachPrewarmGate();
    }
    if (old.reduceMotionOverride != widget.reduceMotionOverride) {
      _snapIfReduced();
    }
    if (old.controller != widget.controller) {
      if (old.controller._state == this) old.controller._state = null;
      widget.controller._state = this;
      widget.controller.openNotifier.value = !_closed;
    }
  }

  @override
  void dispose() {
    _detachPrewarmGate();
    _drawerTrap.dispose();
    if (widget.controller._state == this) widget.controller._state = null;
    _spring.controller.removeListener(_syncState);
    _spring.dispose();
    super.dispose();
  }

  void _syncState() {
    final closedNow = _spring.value <= 0.0;
    final openNow = _spring.value >= 0.5;
    if (widget.controller.openNotifier.value != !closedNow) {
      widget.controller.openNotifier.value = !closedNow;
    }
    final nextPhase = _dragging
        ? InteractiveDrawerPhase.dragging
        : closedNow
        ? InteractiveDrawerPhase.closed
        : _spring.value >= 1.0
        ? InteractiveDrawerPhase.open
        : InteractiveDrawerPhase.animating;
    if (nextPhase == _phase && openNow == _openNotified) return;
    final prevOpen = _openNotified;
    setState(() {
      _phase = nextPhase;
      _openNotified = openNow;
    });
    if (openNow != prevOpen) {
      _drawerTrap.sync(active: openNow, onDismiss: closeInteractive);
      widget.onOpenChanged?.call(openNow);
    }
  }

  void openInteractive() {
    _drawerTrap.captureReturnFocus();
    FocusManager.instance.primaryFocus?.unfocus();
    _animateTo(1.0);
  }

  void closeInteractive() => _animateTo(0.0);
  void toggleInteractive() => isOpen ? closeInteractive() : openInteractive();

  void resetImmediate() {
    final wasDragging = _dragging;
    _phase = InteractiveDrawerPhase.closed;
    _spring.snapTo(0.0);
    if (wasDragging && mounted) setState(() {});
  }

  void _animateTo(double target, {double velocity = 0.0}) {
    if (!mounted) return;
    if (target > 0.0) {
      _detachPrewarmGate();
      if (!_panelMounted ||
          (!_reduced && _phase == InteractiveDrawerPhase.closed)) {
        setState(() {
          _panelMounted = true;
          if (!_reduced) _phase = InteractiveDrawerPhase.animating;
        });
      } else if (!_reduced) {
        _phase = InteractiveDrawerPhase.animating;
      }
    } else if (!_reduced) {
      _phase = InteractiveDrawerPhase.animating;
    }
    _spring.animateTo(
      target,
      reduceMotion: _reduced,
      velocity: velocity,
      onSettled: () {
        if (mounted && !_dragging) _syncState();
      },
    );
  }

  void _finishDrag({double vx = 0.0, double drawerW = 0.0}) {
    if (!_dragging) return;
    _phase = _closed
        ? InteractiveDrawerPhase.closed
        : InteractiveDrawerPhase.animating;
    if (_closed) setState(() {});
    final open = vx > InteractiveSidebarHost.flingVelocityPxPerSec
        ? true
        : vx < -InteractiveSidebarHost.flingVelocityPxPerSec
        ? false
        : _spring.value >= InteractiveSidebarHost.settleOpenThreshold;
    _animateTo(open ? 1.0 : 0.0, velocity: drawerW > 0 ? vx / drawerW : 0.0);
  }

  Widget? _buildSidebarLayer(
    BuildContext context,
    TextDirection dir,
    Color edgeColor,
    bool reduced,
  ) {
    if (!_panelMounted) return null;
    final isClosed = _phase == InteractiveDrawerPhase.closed;
    final sidebarChild = _cachedSidebarChild ??= widget.sidebarBuilder(context);
    final framed = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: BorderDirectional(end: BorderSide(color: edgeColor)),
      ),
      child: sidebarChild,
    );
    return Offstage(
      offstage: isClosed,
      child: TickerMode(
        enabled: !isClosed,
        child: excludeInertSubtree(
          excluding: isClosed,
          child: _drawerTrap.wrapPanel(
            active: _openNotified,
            onDismiss: closeInteractive,
            child: RepaintBoundary(
              child: reduced
                  ? framed
                  : SlideTransition(
                      position: _parallax,
                      textDirection: dir,
                      child: framed,
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildScrimLayer(
    BuildContext context,
    BistreThemeData theme,
    bool reduced,
  ) => _closed
      ? const SizedBox.shrink()
      : buildDrawerScrim(
          context,
          scrimColor: theme.scrim,
          opacity: _spring.controller,
          reduced: reduced,
          onDismiss: closeInteractive,
        );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final rtl = dir == TextDirection.rtl;
    final reduced = _reduced;
    final edgeColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    final sidebarLayer = _buildSidebarLayer(context, dir, edgeColor, reduced);
    final scrimLayer = _buildScrimLayer(context, theme, reduced);
    final safePad = MediaQuery.paddingOf(context);
    final startBezel = math.max(
      _kBezelPx,
      (rtl ? safePad.right : safePad.left) + 24.0,
    );
    return LayoutBuilder(
      builder: (_, constraints) {
        final drawerW = math.min(
          InteractiveSidebarHost.maxDrawerWidth,
          constraints.maxWidth * InteractiveSidebarHost.drawerWidthFactor,
        );
        final enabled = widget.gestureEnabled;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragDown: !enabled
              ? null
              : (d) => _dragAllowed =
                    _spring.value > 0.0 ||
                    (rtl
                            ? constraints.maxWidth - d.localPosition.dx
                            : d.localPosition.dx) <=
                        startBezel,
          onHorizontalDragUpdate: !enabled
              ? null
              : (d) {
                  if (!_dragAllowed || drawerW <= 0) return;
                  final signed = (rtl ? -1.0 : 1.0) * (d.primaryDelta ?? 0.0);
                  if (!_dragging) {
                    if (_spring.value <= 0.0 && signed <= 0.0) return;
                    _spring.stop();
                    _detachPrewarmGate();
                    setState(() {
                      _panelMounted = true;
                      _phase = InteractiveDrawerPhase.dragging;
                    });
                  }
                  _spring.controller.value = (_spring.value + signed / drawerW)
                      .clamp(0.0, 1.0);
                },
          onHorizontalDragEnd: !enabled
              ? null
              : (d) => _finishDrag(
                  vx: (rtl ? -1.0 : 1.0) * d.velocity.pixelsPerSecond.dx,
                  drawerW: drawerW,
                ),
          onHorizontalDragCancel: enabled ? _finishDrag : null,
          child: ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (sidebarLayer != null)
                  PositionedDirectional(
                    top: 0,
                    bottom: 0,
                    start: 0,
                    width: drawerW,
                    child: sidebarLayer,
                  ),
                AnimatedBuilder(
                  animation: _spring.controller,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      boxShadow: _closed || theme.reducedEffects
                          ? null
                          : theme.floatingShadow,
                    ),
                    child: DecoratedBox(
                      position: DecorationPosition.foreground,
                      decoration: BoxDecoration(
                        border: _closed
                            ? null
                            : BorderDirectional(
                                start: BorderSide(color: edgeColor),
                              ),
                      ),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          excludeInertSubtree(
                            excluding: _openNotified,
                            child: RepaintBoundary(child: widget.child),
                          ),
                          scrimLayer,
                        ],
                      ),
                    ),
                  ),
                  builder: (_, cachedChat) => Transform.translate(
                    offset: Offset(
                      (rtl ? -1.0 : 1.0) * drawerW * _spring.value,
                      0,
                    ),
                    child: cachedChat,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
