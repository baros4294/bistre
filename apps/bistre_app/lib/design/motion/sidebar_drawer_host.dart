import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../overlays/popover_placement.dart';
import '../theme/bistre_theme.dart';
import 'drawer_motion_core.dart';

export 'drawer_motion_core.dart'
    show
        InteractiveDrawerPhase,
        SidebarDockMode,
        SidebarDockPhase,
        resolveSidebarDockMode;

/// Adaptive desktop docked / narrow overlay sidebar host driven by critically
/// damped spring physics.
class SidebarDock extends StatefulWidget {
  const SidebarDock({
    super.key,
    required this.open,
    required this.child,
    this.sidebar,
    this.sidebarBuilder,
    this.trailing = false,
    this.minDockedContentWidth = 420.0,
    this.onDismissOverlay,
    this.reduceMotionOverride = false,
  }) : assert(sidebar != null || sidebarBuilder != null);

  final bool open, trailing, reduceMotionOverride;
  final Widget child;
  final Widget? sidebar;
  final WidgetBuilder? sidebarBuilder;
  final double minDockedContentWidth;
  final VoidCallback? onDismissOverlay;

  @override
  State<SidebarDock> createState() => _SidebarDockState();
}

class _SidebarDockState extends State<SidebarDock>
    with SingleTickerProviderStateMixin {
  final _childKey = GlobalKey(debugLabel: 'sidebar_dock_child');
  final _panelKey = GlobalKey(debugLabel: 'sidebar_dock_panel');
  final _overlayTrap = DrawerFocusTrap('sidebar_dock_overlay');
  late final _spring = DrawerSpringDriver(
    vsync: this,
    initialValue: widget.open ? 1.0 : 0.0,
  );
  late final _slideRight = Tween<Offset>(
    begin: const Offset(1.0, 0.0),
    end: Offset.zero,
  ).animate(_spring.unit);
  late final _slideLeft = Tween<Offset>(
    begin: const Offset(-1.0, 0.0),
    end: Offset.zero,
  ).animate(_spring.unit);

  late SidebarDockPhase _phase = widget.open
      ? SidebarDockPhase.open
      : SidebarDockPhase.closed;
  SidebarDockMode _mode = SidebarDockMode.docked;
  bool _modeSyncScheduled = false;
  double? _lastWidth;
  double _lastPanelW = 240.0;

  bool get _reduce => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );
  bool get _visible => _phase != SidebarDockPhase.closed;
  bool get _closing => _phase == SidebarDockPhase.closing;
  bool get _overlayActive => _mode == SidebarDockMode.overlay && _visible;

  void _syncMode(SidebarDockMode next) {
    final prev = _overlayActive;
    _mode = next;
    if (prev != _overlayActive) {
      _overlayTrap.sync(
        active: _overlayActive,
        onDismiss: widget.onDismissOverlay,
      );
    }
  }

  void _onModeResolved(SidebarDockMode resolved, double w, double panelW) {
    _lastWidth = w;
    _lastPanelW = panelW;
    if (resolved == _mode || _modeSyncScheduled) return;
    _modeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _modeSyncScheduled = false;
      if (!mounted || _lastWidth == null) return;
      final next = resolveSidebarDockMode(
        viewportWidth: _lastWidth!,
        panelWidth: _lastPanelW,
        minDockedContentWidth: widget.minDockedContentWidth,
        visible: _visible,
      );
      if (next != _mode) setState(() => _syncMode(next));
    });
  }

  void _snapIfReduced() {
    if (_spring.snapIfReduced(_reduce, widget.open ? 1.0 : 0.0)) {
      _phase = widget.open ? SidebarDockPhase.open : SidebarDockPhase.closed;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _snapIfReduced();
  }

  @override
  void didUpdateWidget(covariant SidebarDock old) {
    super.didUpdateWidget(old);
    if (old.reduceMotionOverride != widget.reduceMotionOverride) {
      _snapIfReduced();
    }
    if (!old.open && widget.open) {
      _phase = _reduce ? SidebarDockPhase.open : SidebarDockPhase.opening;
      _spring.animateTo(
        1.0,
        reduceMotion: _reduce,
        from: _closing ? _spring.value : 0.0,
        onSettled: () {
          if (mounted && widget.open) _phase = SidebarDockPhase.open;
        },
      );
    } else if (old.open && !widget.open) {
      if (_reduce) {
        _phase = SidebarDockPhase.closed;
        _spring.snapTo(0.0);
      } else {
        _phase = SidebarDockPhase.closing;
        _spring.animateTo(
          0.0,
          reduceMotion: false,
          onSettled: () {
            if (mounted && !widget.open) {
              setState(() => _phase = SidebarDockPhase.closed);
            }
          },
        );
      }
    }
    _syncMode(
      !widget.open || _lastWidth == null
          ? SidebarDockMode.docked
          : resolveSidebarDockMode(
              viewportWidth: _lastWidth!,
              panelWidth: _lastPanelW,
              minDockedContentWidth: widget.minDockedContentWidth,
              visible: _visible,
            ),
    );
  }

  @override
  void dispose() {
    _spring.dispose();
    _overlayTrap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final initW =
        _lastWidth ??
        context.getInheritedWidgetOfExactType<MediaQuery>()?.data.size.width;
    if (initW != null) {
      _syncMode(
        resolveSidebarDockMode(
          viewportWidth: initW,
          panelWidth: _lastPanelW,
          minDockedContentWidth: widget.minDockedContentWidth,
          visible: _visible,
        ),
      );
    }
    final theme = BistreTheme.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final panelOnRight = widget.trailing != isRtl;
    final edge = BorderSide(
      color: theme.reducedEffects ? theme.borderControl : theme.borderHairline,
    );
    final overlayInteractive = _overlayActive && widget.open;
    SidebarDockSlotWidget? panelSlot;
    if (_visible) {
      final framed = RepaintBoundary(
        key: _panelKey,
        child: DecoratedBox(
          decoration: _overlayActive
              ? BoxDecoration(
                  border: BorderDirectional(
                    start: widget.trailing ? edge : BorderSide.none,
                    end: widget.trailing ? BorderSide.none : edge,
                  ),
                  boxShadow: theme.reducedEffects ? null : theme.floatingShadow,
                )
              : const BoxDecoration(),
          child: widget.sidebar ?? widget.sidebarBuilder!(context),
        ),
      );
      final slidePos = panelOnRight ? _slideRight : _slideLeft;
      final animated = _reduce
          ? framed
          : _closing
          ? SlideTransition(position: slidePos, child: framed)
          : FadeTransition(
              opacity: _spring.unit,
              alwaysIncludeSemantics: true,
              child: SlideTransition(position: slidePos, child: framed),
            );
      panelSlot = SidebarDockSlotWidget(
        slot: SidebarDockSlot.panel,
        child: FocusTraversalGroup(
          child: _overlayTrap.wrapPanel(
            active: overlayInteractive,
            onDismiss: widget.onDismissOverlay,
            child: animated,
          ),
        ),
      );
    }
    final contentSlot = SidebarDockSlotWidget(
      slot: SidebarDockSlot.content,
      child: FocusTraversalGroup(
        child: excludeInertSubtree(
          excluding: overlayInteractive,
          child: RepaintBoundary(key: _childKey, child: widget.child),
        ),
      ),
    );
    final dismiss = widget.onDismissOverlay;
    final scrimSlot = _overlayActive && dismiss != null
        ? SidebarDockSlotWidget(
            slot: SidebarDockSlot.scrim,
            child: overlayDismissBackdrop(
              context,
              onDismiss: dismiss,
              child: _reduce
                  ? ColoredBox(color: theme.scrim)
                  : RepaintBoundary(
                      child: FadeTransition(
                        opacity: _spring.unit,
                        child: ColoredBox(color: theme.scrim),
                      ),
                    ),
            ),
          )
        : null;

    return SidebarDockHost(
      config: (
        open: widget.open,
        closing: _closing,
        trailing: widget.trailing,
        isRtl: isRtl,
        minDockedContentWidth: widget.minDockedContentWidth,
      ),
      progress: _spring.unit,
      onModeResolved: _onModeResolved,
      children: [
        if (!widget.trailing && panelSlot != null) panelSlot,
        contentSlot,
        if (widget.trailing && panelSlot != null) panelSlot,
        ?scrimSlot,
      ],
    );
  }
}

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
    this.onOpenChanged,
  });

  final InteractiveSidebarController controller;
  final WidgetBuilder sidebarBuilder;
  final Widget child;
  final bool gestureEnabled, reduceMotionOverride;
  final ValueChanged<bool>? onOpenChanged;

  static const double maxDrawerWidth = 308.0, drawerWidthFactor = 0.84;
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

  bool get isOpen => _spring.value >= 0.5;
  bool get isOpenOrOpening => _spring.value > 0.0;
  double get progress => _spring.value;
  bool get _dragging => _phase == InteractiveDrawerPhase.dragging;
  bool get _closed => _spring.value <= 0.0;
  bool get _reduced => BistreMotion.shouldReduceMotion(
    context,
    reduceMotionOverride: widget.reduceMotionOverride,
  );

  @override
  void initState() {
    super.initState();
    widget.controller._state = this;
    _spring.controller.addListener(_syncState);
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
    _snapIfReduced();
  }

  @override
  void didUpdateWidget(covariant InteractiveSidebarHost old) {
    super.didUpdateWidget(old);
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
    if (nextPhase != _phase || openNow != _openNotified) {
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
    if (!_reduced) _phase = InteractiveDrawerPhase.animating;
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

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final rtl = dir == TextDirection.rtl;
    final reduced = _reduced;
    final edgeColor = theme.reducedEffects
        ? theme.borderControl
        : theme.borderHairline;
    Widget? sidebarLayer;
    if (_phase != InteractiveDrawerPhase.closed) {
      final framed = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: BorderDirectional(end: BorderSide(color: edgeColor)),
        ),
        child: widget.sidebarBuilder(context),
      );
      sidebarLayer = _drawerTrap.wrapPanel(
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
      );
    }
    final scrimLayer = _closed
        ? const SizedBox.shrink()
        : RepaintBoundary(
            child: overlayDismissBackdrop(
              context,
              onDismiss: closeInteractive,
              child: reduced
                  ? ColoredBox(color: theme.scrim)
                  : FadeTransition(
                      opacity: _spring.controller,
                      child: ColoredBox(color: theme.scrim),
                    ),
            ),
          );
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
          onHorizontalDragDown: enabled
              ? (d) {
                  final fromStart = rtl
                      ? constraints.maxWidth - d.localPosition.dx
                      : d.localPosition.dx;
                  _dragAllowed = _spring.value > 0.0 || fromStart <= startBezel;
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (d) {
                  if (!_dragAllowed || drawerW <= 0) return;
                  final signed = rtl
                      ? -(d.primaryDelta ?? 0.0)
                      : (d.primaryDelta ?? 0.0);
                  if (!_dragging) {
                    if (_spring.value <= 0.0 && signed <= 0.0) return;
                    _spring.stop();
                    setState(() => _phase = InteractiveDrawerPhase.dragging);
                  }
                  _spring.controller.value = (_spring.value + signed / drawerW)
                      .clamp(0.0, 1.0);
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (d) => _finishDrag(
                  vx: (rtl ? -1.0 : 1.0) * d.velocity.pixelsPerSecond.dx,
                  drawerW: drawerW,
                )
              : null,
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
